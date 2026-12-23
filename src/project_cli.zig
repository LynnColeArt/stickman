const std = @import("std");
const document = @import("core").document;
const Document = document.Document;
const edits = @import("edits.zig");
const atomicWrite = @import("ui.zig").atomicWrite;

pub fn applyEdits(a: std.mem.Allocator, io: std.Io, source: []const u8, request_path: []const u8, output: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    var doc: Document = .{ .symmetry = false };
    defer doc.deinit();
    if (!std.mem.eql(u8, source, "-")) {
        const bytes = try cwd.readFileAlloc(io, source, a, .limited(document.file_limit));
        defer a.free(bytes);
        doc = try Document.decode(a, bytes);
    }

    const request = try cwd.readFileAlloc(io, request_path, a, .limited(document.file_limit));
    defer a.free(request);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    const operations = try std.json.parseFromSliceLeaky([]std.json.Value, scratch, request, .{});
    if (edits.applyNamed(scratch, &doc, operations, .{ .io = io, .root = try cwd.realPathFileAlloc(io, ".", scratch) })) |failure| {
        std.debug.print("Edit {d} ({s}): {s}\n", .{ failure.index, failure.name, @errorName(failure.cause) });
        return error.InvalidEdit;
    }

    const bytes = try doc.encode(a);
    defer a.free(bytes);
    const compressed = if (document.format.compressedPath(output)) try document.format.pack(a, bytes) else null;
    defer if (compressed) |buf| a.free(buf);
    try atomicWrite(a, io, output, compressed orelse bytes);
}
