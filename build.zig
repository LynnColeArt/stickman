const std = @import("std");
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const geometry = b.createModule(.{ .root_source_file = b.path("vendor/scoundrill-geometry/src/root.zig"), .target = target, .optimize = optimize });
    const gtk = b.createModule(.{ .root_source_file = b.path("src/gtk.zig"), .target = target, .optimize = optimize });
    const core = b.createModule(.{ .root_source_file = b.path("src/core.zig"), .target = target, .optimize = optimize, .imports = &.{ .{ .name = "geometry", .module = geometry }, .{ .name = "gtk", .module = gtk } } });
    const app = b.addExecutable(.{ .name = "stick-man", .root_module = b.createModule(.{ .root_source_file = b.path("src/main.zig"), .target = target, .optimize = optimize, .link_libc = true, .imports = &.{ .{ .name = "core", .module = core }, .{ .name = "gtk", .module = gtk } } }) });
    app.root_module.linkSystemLibrary("gtk+-3.0", .{});
    b.installArtifact(app);
    const run = b.addRunArtifact(app);
    if (b.args) |args| run.addArgs(args);
    b.step("run", "Launch Stick Man").dependOn(&run.step);
    const tests = b.addTest(.{ .root_module = core });
    b.step("test", "Check document, history, geometry and GLB contracts").dependOn(&b.addRunArtifact(tests).step);
}
