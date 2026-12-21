//! The walk / swim / sway demo gallery. Each demo authors a small document
//! from scratch, keys its animation on the derived tracks, and ships with a
//! posed PNG preview and an animated GLB — all reproducible headlessly via
//! `stick-man --anim-demo DIR`.
const std = @import("std");
const d = @import("document.zig");
const anim_mod = @import("anim.zig");

const Vec3 = d.Vec3;

fn loopKeys(doc: *d.Document, a: std.mem.Allocator, edge: [2]u32, frames: u32, amplitude: [3]f32, phase: f32) !void {
    for (0..frames + 1) |step| {
        const frame: u32 = @intCast(step + 1);
        const t = @as(f32, @floatFromInt(step)) * 2.0 * std.math.pi / @as(f32, @floatFromInt(frames));
        const angle = amplitude[1] * @sin(t + phase);
        _ = doc.anim.data.setBendKey(.{ edge[0], edge[1] }, frame, .{ 0, @floatCast(angle), 0 }) catch |err| {
            return err;
        };
    }
    _ = a;
}

fn clock(doc: *d.Document, frames: u32) void {
    doc.anim.data.clock.fps = 24;
    doc.anim.data.clock.loop = .{ .first = 1, .last = frames };
    doc.anim.data.export_full = true;
    doc.anim.data.fixup();
}

/// A stick figure swinging its legs and arms in a loop.
pub fn walking(a: std.mem.Allocator) !d.Document {
    var doc: d.Document = .{ .symmetry = false, .segments = 12, .rings = 8 };
    errdefer doc.deinit();
    const frames = 12;

    const pelvis = try doc.add(.{ 0, 0, 0 }, 0.09);
    const chest = try doc.add(.{ 0, 0.30, 0 }, 0.08);
    const neck = try doc.add(.{ 0, 0.55, 0 }, 0.07);
    try doc.connect(pelvis, chest);
    try doc.connect(chest, neck);
    try loopKeys(&doc, a, .{ pelvis, chest }, frames, .{ 0, 0.10, 0 }, 0);

    // Arms hang from the chest and swing in counter-phase.
    const shoulder_l = chest;
    const arm_l = try doc.add(.{ -0.16, 0.28, 0 }, 0.06);
    const hand_l = try doc.add(.{ -0.28, 0.05, 0 }, 0.05);
    const arm_r = try doc.add(.{ 0.16, 0.28, 0 }, 0.06);
    const hand_r = try doc.add(.{ 0.28, 0.05, 0 }, 0.05);
    try doc.connect(shoulder_l, arm_l);
    try doc.connect(shoulder_l, arm_r);
    try doc.connect(arm_l, hand_l);
    try doc.connect(arm_r, hand_r);
    try loopKeys(&doc, a, .{ arm_l, hand_l }, frames, .{ 0, 0.55, 0 }, 0);
    try loopKeys(&doc, a, .{ arm_r, hand_r }, frames, .{ 0, 0.55, 0 }, std.math.pi);

    // Legs swing from the pelvis.
    const leg_l = try doc.add(.{ -0.10, 0, 0 }, 0.07);
    const foot_l = try doc.add(.{ -0.16, -0.45, 0 }, 0.06);
    const leg_r = try doc.add(.{ 0.10, 0, 0 }, 0.07);
    const foot_r = try doc.add(.{ 0.16, -0.45, 0 }, 0.06);
    try doc.connect(pelvis, leg_l);
    try doc.connect(pelvis, leg_r);
    try doc.connect(leg_l, foot_l);
    try doc.connect(leg_r, foot_r);
    try loopKeys(&doc, a, .{ pelvis, leg_l }, frames, .{ 0, 0.65, 0 }, 0);
    try loopKeys(&doc, a, .{ pelvis, leg_r }, frames, .{ 0, 0.65, 0 }, std.math.pi);

    clock(&doc, frames);
    return doc;
}

/// A fish whose spine chain sways in a traveling wave.
pub fn swimming(a: std.mem.Allocator) !d.Document {
    var doc: d.Document = .{ .symmetry = false, .segments = 12, .rings = 8 };
    errdefer doc.deinit();
    const frames = 10;

    const nose = try doc.add(.{ -0.35, 0, 0 }, 0.12);
    const mid = try doc.add(.{ 0, 0, 0 }, 0.10);
    const tail_a = try doc.add(.{ 0.30, 0, 0 }, 0.08);
    const tail_b = try doc.add(.{ 0.55, 0, 0 }, 0.05);
    try doc.connect(nose, mid);
    try doc.connect(mid, tail_a);
    try doc.connect(tail_a, tail_b);
    // A fin keeps the model interesting while the spine sways.
    const fin = try doc.add(.{ 0, 0.16, 0 }, 0.05);
    try doc.connect(mid, fin);

    try loopKeys(&doc, a, .{ mid, tail_a }, frames, .{ 0, 0.30, 0 }, -1.6);
    try loopKeys(&doc, a, .{ tail_a, tail_b }, frames, .{ 0, 0.45, 0 }, 1.6);

    clock(&doc, frames);
    return doc;
}

/// A tree with a trunk and two branches bending in the wind.
pub fn swaying(a: std.mem.Allocator) !d.Document {
    var doc: d.Document = .{ .symmetry = false, .segments = 12, .rings = 8 };
    errdefer doc.deinit();
    const frames = 20;

    const root = try doc.add(.{ 0, -1.0, 0 }, 0.14);
    const trunk = try doc.add(.{ 0, -0.4, 0 }, 0.10);
    const crown = try doc.add(.{ 0, 0.3, 0 }, 0.08);
    const branch_l = try doc.add(.{ -0.35, 0.75, 0 }, 0.06);
    const branch_r = try doc.add(.{ 0.34, 0.8, 0 }, 0.06);
    try doc.connect(root, trunk);
    try doc.connect(trunk, crown);
    try doc.connect(crown, branch_l);
    try doc.connect(crown, branch_r);

    try loopKeys(&doc, a, .{ root, trunk }, frames, .{ 0, 0.09, 0 }, 0);
    try loopKeys(&doc, a, .{ trunk, crown }, frames, .{ 0, 0.16, 0 }, 0.7);
    try loopKeys(&doc, a, .{ crown, branch_l }, frames, .{ 0, 0.30, 0 }, 1.8);
    try loopKeys(&doc, a, .{ crown, branch_r }, frames, .{ 0, 0.30, 0 }, -1.8);

    clock(&doc, frames);
    return doc;
}
