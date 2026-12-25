const std = @import("std");
const core = @import("core");
const ui = @import("ui.zig");
const view = @import("viewport.zig");

pub fn main(init: std.process.Init) !void {
    const a = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len == 1) return ui.run(a, init.io, false);
    if (args.len == 2 and std.mem.eql(u8, args[1], "--share-live")) return ui.run(a, init.io, true);
    if (args.len == 3 and std.mem.eql(u8, args[1], "--ui-smoke")) return ui.smoke(a, init.io, args[2]);
    if (std.mem.eql(u8, args[1], "--mcp")) return @import("mcp.zig").run(init, args[2..]);
    return runCommand(init, a, args);
}
noinline fn runCommand(init: std.process.Init, a: std.mem.Allocator, args: []const [:0]const u8) !void {
    if (std.mem.eql(u8, args[1], "--help")) {
        std.debug.print("Stick Man\n  stick-man                 Open the native editor\n  stick-man --mcp --workspace DIR  Run the local MCP server\n  stick-man --share-live    Open the editor with live MCP sharing enabled\n  stick-man --demo DIR      Write a demo project, GLB and preview\n  stick-man --carved-demo DIR  Write an elliptical form with a subtractive branch\n  stick-man --colored-demo DIR  Write two colored objects and a cutter\n  stick-man --anim-demo DIR Write walk, swim and sway demos with previews\n  stick-man --export PROJECT GLB\n  stick-man --render PROJECT PNG\n  stick-man --mesh PROJECT JSON\n  stick-man --ui-smoke DIR  Exercise native editor and capture its window\n", .{});
        return;
    }
    if (args.len == 3 and std.mem.eql(u8, args[1], "--anim-demo")) {
        try writeAnimDemos(a, init.io, args[2]);
        return;
    }

    if (args.len == 3 and (std.mem.eql(u8, args[1], "--demo") or std.mem.eql(u8, args[1], "--carved-demo") or std.mem.eql(u8, args[1], "--colored-demo"))) {
        const doc = if (std.mem.eql(u8, args[1], "--colored-demo")) core.document.Document.coloredDemo() else if (std.mem.eql(u8, args[1], "--carved-demo")) core.document.Document.carvedDemo() else core.document.Document.figure();
        defer doc.deinit();
        try std.Io.Dir.cwd().createDirPath(init.io, args[2]);
        const project = try std.fs.path.join(a, &.{ args[2], "figure.stick.json" });
        defer a.free(project);
        const glb = try std.fs.path.join(a, &.{ args[2], "figure.glb" });
        defer a.free(glb);
        const png = try std.fs.path.join(a, &.{ args[2], "figure.png" });
        defer a.free(png);
        const bytes = try doc.encode(a);
        defer a.free(bytes);
        try ui.atomicWrite(a, init.io, project, bytes);
        try exportFile(a, init.io, doc, glb);
        var mesh = try core.generation.generate(a, .{ .document = doc });
        defer mesh.deinit(a);
        const path = try a.dupeZ(u8, png);
        defer a.free(path);
        try view.png(a, path, doc, mesh);
        return;
    }
    if (args.len == 5 and std.mem.eql(u8, args[1], "--apply-edits")) {
        return @import("project_cli.zig").applyEdits(a, init.io, args[2], args[3], args[4]);
    }
    const custom_view = args.len == 5 and std.mem.eql(u8, args[1], "--render-view");
    if (args.len != 4 and !custom_view) return error.InvalidArguments;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, args[2], a, .limited(core.document.file_limit));
    defer a.free(bytes);
    var doc = try core.document.Document.decode(a, bytes);
    defer doc.deinit();
    const reference_mesh = std.mem.eql(u8, args[1], "--reference-mesh");
    if (reference_mesh) doc.generation.mode = .ordinary;
    if (std.mem.eql(u8, args[1], "--export")) return exportFile(a, init.io, doc, args[3]);
    var mesh = if (reference_mesh) try core.generation.referenceMesh(a, doc) else try core.generation.generate(a, .{ .document = doc });
    defer mesh.deinit(a);
    if (custom_view) {
        const options = try std.json.parseFromSliceLeaky(view.Preview, init.arena.allocator(), args[4], .{});
        return view.preview(a, .{ .file = args[3] }, &doc, mesh, options);
    }
    if (std.mem.eql(u8, args[1], "--render") or std.mem.eql(u8, args[1], "--render-raw")) {
        const path = try a.dupeZ(u8, args[3]);
        defer a.free(path);
        return view.pngWithSamples(a, path, doc, mesh, if (std.mem.eql(u8, args[1], "--render-raw")) 1 else 2);
    }
    if (reference_mesh or std.mem.eql(u8, args[1], "--mesh")) {
        const encoded = try std.json.Stringify.valueAlloc(a, .{ .positions = mesh.positions, .normals = mesh.normals, .indices = mesh.indices, .colors = mesh.colors }, .{});
        defer a.free(encoded);
        return ui.atomicWrite(a, init.io, args[3], encoded);
    }
    return error.InvalidArguments;
}
/// Write the walk/swim/sway demos: one editable project, an animated GLB
/// and a posed PNG preview per model.
fn writeAnimDemos(a: std.mem.Allocator, io: std.Io, dir: []const u8) !void {
    try std.Io.Dir.cwd().createDirPath(io, dir);
    const entries = [_]struct { name: []const u8, build: *const fn (std.mem.Allocator) anyerror!core.document.Document }{
        .{ .name = "stickman-walking", .build = @constCast(&core.demos.walking) },
        .{ .name = "fish-swimming", .build = @constCast(&core.demos.swimming) },
        .{ .name = "tree-swaying", .build = @constCast(&core.demos.swaying) },
    };
    for (entries) |entry| {
        var doc = try entry.build(a);
        defer doc.deinit();
        const project = try std.fs.path.join(a, &.{ dir, entry.name });
        const project_file = try std.fmt.allocPrint(a, "{s}.stick.json", .{project});
        defer a.free(project);
        defer a.free(project_file);
        const bytes = try doc.encode(a);
        defer a.free(bytes);
        try ui.atomicWrite(a, io, project_file, bytes);
        const glb = try std.fmt.allocPrint(a, "{s}.glb", .{project});
        defer a.free(glb);
        try exportFile(a, io, doc, glb);
        // Pose the model at the mid-cycle instant for the preview frame.
        var mesh = try core.generation.generate(a, .{ .document = doc });
        defer mesh.deinit(a);
        var rig = try core.rig.derive(a, &doc);
        defer rig.deinit();
        const weights = try core.rig_weights.auto(a, &mesh, &rig, &doc);
        defer a.free(weights);
        const rate: f64 = @floatFromInt(@max(1, doc.anim.data.clock.fps));
        const mid_seconds = @as(f64, @floatFromInt(doc.anim.data.clock.end)) / rate / 2.0;
        var pose = try core.playback.pose(a, &doc, &mesh, &rig, weights, mid_seconds);
        defer pose.deinit();
        const posed = core.surface.Mesh{
            .positions = pose.positions,
            .normals = pose.normals,
            .indices = mesh.indices,
            .colors = mesh.colors,
            .sources = mesh.sources,
            .mode = mesh.mode,
        };
        const png = try std.fmt.allocPrint(a, "{s}.png", .{project});
        defer a.free(png);
        const png_path = try a.dupeZ(u8, png);
        defer a.free(png_path);
        try view.png(a, png_path, doc, posed);
    }
}
fn exportFile(a: std.mem.Allocator, io: std.Io, doc: core.document.Document, path: []const u8) !void {
    const bytes = try core.exportGlb(a, doc);
    defer a.free(bytes);
    try ui.atomicWrite(a, io, path, bytes);
}

test {
    _ = @import("viewport.zig");
    _ = @import("edits.zig");
    _ = @import("animation_ui.zig");
}
