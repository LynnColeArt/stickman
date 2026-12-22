const std = @import("std");
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const geometry = b.createModule(.{ .root_source_file = b.path("vendor/scoundrill-geometry/src/root.zig"), .target = target, .optimize = optimize });
    const gtk = b.createModule(.{ .root_source_file = b.path("src/gtk.zig"), .target = target, .optimize = optimize });
    const core = b.createModule(.{ .root_source_file = b.path("src/core.zig"), .target = target, .optimize = optimize, .imports = &.{ .{ .name = "geometry", .module = geometry }, .{ .name = "gtk", .module = gtk } } });
    core.link_libc = true;
    core.linkSystemLibrary("zstd", .{});
    const app = b.addExecutable(.{ .name = "stick-man", .root_module = b.createModule(.{ .root_source_file = b.path("src/main.zig"), .target = target, .optimize = optimize, .link_libc = true, .imports = &.{ .{ .name = "core", .module = core }, .{ .name = "gtk", .module = gtk } } }) });
    const mcp_codec = b.createModule(.{ .root_source_file = b.path("vendor/mcp-codec/jsonrpc.zig"), .target = target, .optimize = optimize });
    app.root_module.addImport("mcp_codec", mcp_codec);
    app.root_module.linkSystemLibrary("gtk+-3.0", .{});
    b.installArtifact(app);
    const run = b.addRunArtifact(app);
    if (b.args) |args| run.addArgs(args);
    b.step("run", "Launch Stick Man").dependOn(&run.step);
    const tests = b.addTest(.{ .root_module = core });
    const edit_tests = b.addTest(.{ .root_module = app.root_module });
    const test_step = b.step("test", "Check document, history, animation, geometry and GLB contracts");
    test_step.dependOn(&b.addRunArtifact(tests).step);
    test_step.dependOn(&b.addRunArtifact(edit_tests).step);
}
