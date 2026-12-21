//! The .stick envelope is independent of the JSON schema version. Readers
//! sniff the magic so recovery and staged MCP input need no filename hints.
const std = @import("std");
const zstd = @cImport(@cInclude("zstd.h"));

pub const decoded_limit = 64 * 1024 * 1024;
pub const stored_limit = 32 * 1024 * 1024;
const magic = "STICK";
const version: u8 = 1;
const codec_zstd: u8 = 1;
const header_len = 20;

pub fn isProject(path: []const u8) bool {
    return compressedPath(path) or std.mem.endsWith(u8, path, ".stick.json");
}

pub fn compressedPath(path: []const u8) bool {
    return std.mem.endsWith(u8, path, ".stick");
}

pub fn isCompressed(bytes: []const u8) bool {
    return std.mem.startsWith(u8, bytes, magic);
}

/// Small projects are guaranteed to fit without doing compression on
/// every editor validation. Check actual size near the envelope budget.
pub fn checkFits(a: std.mem.Allocator, json: []const u8) !void {
    if (zstd.ZSTD_compressBound(json.len) <= stored_limit - header_len) return;
    const compressed = try pack(a, json);
    a.free(compressed);
}

pub fn pack(a: std.mem.Allocator, json: []const u8) ![]u8 {
    if (json.len > decoded_limit) return error.ProjectTooLarge;
    const size = @min(stored_limit, header_len + zstd.ZSTD_compressBound(json.len));
    const out = try a.alloc(u8, size);
    errdefer a.free(out);
    @memcpy(out[0..5], magic);
    out[5] = version;
    out[6] = codec_zstd;
    out[7] = 0;
    std.mem.writeInt(u64, out[8..16], json.len, .little);
    std.mem.writeInt(u32, out[16..20], std.hash.Crc32.hash(json), .little);
    const n = zstd.ZSTD_compress(out.ptr + header_len, size - header_len, json.ptr, json.len, 3);
    if (zstd.ZSTD_isError(n) != 0) {
        if (size == stored_limit) return error.ProjectTooLarge;
        return error.CompressionFailed;
    }
    return try a.realloc(out, header_len + n);
}

pub fn unpack(a: std.mem.Allocator, bytes: []const u8) ![]u8 {
    if (bytes.len > stored_limit) return error.ProjectTooLarge;
    if (bytes.len <= header_len or !isCompressed(bytes)) return error.InvalidStickFile;
    if (bytes[5] != version or bytes[6] != codec_zstd or bytes[7] != 0) return error.UnsupportedStickFormat;
    const size = std.mem.readInt(u64, bytes[8..16], .little);
    if (size > decoded_limit) return error.ProjectTooLarge;
    const frame = bytes[header_len..];
    // Require one complete frame and agree on its length before allocating.
    if (size == 0 or zstd.ZSTD_getFrameContentSize(frame.ptr, frame.len) != size or
        zstd.ZSTD_findFrameCompressedSize(frame.ptr, frame.len) != frame.len) return error.InvalidStickFile;
    const json = try a.alloc(u8, @intCast(size));
    errdefer a.free(json);
    if (zstd.ZSTD_decompress(json.ptr, json.len, frame.ptr, frame.len) != size or
        std.hash.Crc32.hash(json) != std.mem.readInt(u32, bytes[16..20], .little)) return error.InvalidStickFile;
    return json;
}

test "envelope rejects corruption, truncation, oversized declarations and extra frames" {
    const a = std.testing.allocator;
    const source = "{\"version\":7}";
    const bytes = try pack(a, source);
    defer a.free(bytes);
    const decoded = try unpack(a, bytes);
    defer a.free(decoded);
    try std.testing.expectEqualStrings(source, decoded);
    const extra = try std.mem.concat(a, u8, &.{ bytes, bytes[header_len..] });
    defer a.free(extra);
    try std.testing.expectError(error.InvalidStickFile, unpack(a, extra));
    try std.testing.expectError(error.InvalidStickFile, unpack(a, bytes[0 .. bytes.len - 1]));
    bytes[5] += 1;
    try std.testing.expectError(error.UnsupportedStickFormat, unpack(a, bytes));
    bytes[5] = version;
    bytes[16] ^= 1;
    try std.testing.expectError(error.InvalidStickFile, unpack(a, bytes));
    std.mem.writeInt(u64, bytes[8..16], decoded_limit + 1, .little);
    try std.testing.expectError(error.ProjectTooLarge, unpack(a, bytes));
}
