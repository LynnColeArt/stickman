const std = @import("std");
const geo = @import("scoundrill_geometry");
const Request = struct { schema_version: u32, mesh: geo.Mesh, operation: geo.Operation };

pub fn main(init: std.process.Init) !void {
    const a = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len == 5 and std.mem.eql(u8, args[1], "--target")) {
        const count = try std.fmt.parseInt(usize, args[2], 10);
        const source = try std.Io.Dir.cwd().readFileAlloc(init.io, args[3], a, .limited(128 * 1024 * 1024));
        defer a.free(source);
        const deltas = try geo.morph.parseTarget(a, count, source);
        defer a.free(deltas);
        const bytes = try std.json.Stringify.valueAlloc(a, .{ .schema_version = @as(u32, 1), .deltas = deltas }, .{});
        defer a.free(bytes);
        return std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = args[4], .data = bytes });
    }
    if (args.len == 4 and std.mem.eql(u8, args[1], "--inspect-obj")) {
        const source = try std.Io.Dir.cwd().readFileAlloc(init.io, args[2], a, .limited(128 * 1024 * 1024));
        defer a.free(source);
        var owned = try geo.mesh_io.parseObj(a, source);
        defer owned.deinit();
        const bytes = try std.json.Stringify.valueAlloc(a, .{ .schema_version = @as(u32, 1), .mesh = owned.mesh, .bounds = try geo.bounds(owned.mesh.positions) }, .{});
        defer a.free(bytes);
        return std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = args[3], .data = bytes });
    }
    if (args.len == 7 and std.mem.eql(u8, args[1], "--obj")) {
        const source = try std.Io.Dir.cwd().readFileAlloc(init.io, args[2], a, .limited(128 * 1024 * 1024));
        defer a.free(source);
        var owned = try geo.mesh_io.parseObj(a, source);
        defer owned.deinit();
        const weights = try std.Io.Dir.cwd().readFileAlloc(init.io, args[3], a, .limited(128 * 1024 * 1024));
        defer a.free(weights);
        try geo.mesh_io.attachMakeHumanWeights(&owned, weights);
        const settings = try std.Io.Dir.cwd().readFileAlloc(init.io, args[4], a, .limited(1024 * 1024));
        defer a.free(settings);
        const parsed = try std.json.parseFromSlice(geo.Operation, a, settings, .{});
        defer parsed.deinit();
        return writeResult(init, owned.mesh, parsed.value, args[5], args[6]);
    }
    if (args.len != 4) {
        std.debug.print("usage: scoundrill-mesh INPUT.json OUTPUT.json OUTPUT.obj\n       scoundrill-mesh --obj INPUT.obj WEIGHTS.mhw OPERATION.json OUTPUT.json OUTPUT.obj\n", .{});
        return error.InvalidArguments;
    }
    const input = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], a, .limited(128 * 1024 * 1024));
    defer a.free(input);
    const parsed = try std.json.parseFromSlice(Request, a, input, .{});
    defer parsed.deinit();
    const request = parsed.value;
    if (request.schema_version != 1) return error.UnsupportedSchema;
    return writeResult(init, request.mesh, request.operation, args[2], args[3]);
}

fn writeResult(init: std.process.Init, source: geo.Mesh, operation: geo.Operation, json_path: []const u8, obj_path: []const u8) !void {
    const a = init.gpa;
    try source.validate();
    const positions = try geo.proportionalTranslate(a, source.positions, operation);
    defer a.free(positions);
    var mesh = source;
    mesh.positions = positions;
    // Position edits explicitly invalidate imported custom/split normals.
    mesh.normal_coordinates = &.{};
    mesh.corner_normals = &.{};
    const normals = try geo.recalculateNormals(a, mesh);
    defer normals.deinit(a);
    const result = .{ .schema_version = @as(u32, 1), .status = "ok", .mesh = mesh, .normals = normals, .bounds = try geo.bounds(mesh.positions) };
    const json = try std.json.Stringify.valueAlloc(a, result, .{});
    defer a.free(json);
    const obj = try geo.exportObj(a, mesh, normals);
    defer a.free(obj);
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = json_path, .data = json });
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = obj_path, .data = obj });
}
