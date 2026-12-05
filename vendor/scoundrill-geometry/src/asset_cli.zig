//! Native self-contained asset CLI. File output is written only after complete
//! parsing, admission and encoding. No external buffer URI/file traversal.
const std = @import("std");
const g = @import("scoundrill_geometry");
pub fn main(init: std.process.Init) !void {
    const a = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 4) return error.InvalidArguments;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, args[2], a, .limited(128 * 1024 * 1024));
    defer a.free(bytes);
    if (std.mem.eql(u8, args[1], "import")) {
        var owned = try g.gltf.decode(a, bytes);
        defer owned.deinit();
        const output = try std.json.Stringify.valueAlloc(a, owned.asset, .{});
        defer a.free(output);
        try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = args[3], .data = output });
    } else if (std.mem.eql(u8, args[1], "export") or std.mem.eql(u8, args[1], "export-glb")) {
        const input = try std.json.parseFromSlice(g.gltf.Asset, a, bytes, .{});
        defer input.deinit();
        const output = if (std.mem.eql(u8, args[1], "export-glb")) try g.gltf.encodeGlb(a, input.value) else try g.gltf.encode(a, input.value);
        defer a.free(output);
        try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = args[3], .data = output });
    } else return error.InvalidArguments;
}
