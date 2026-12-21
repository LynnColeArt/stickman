//! Pure animation model: clock, tracks, keys, sampling and validation.
//! Everything here is value-copyable: fixed capacities, no heap pointers,
//! so `Document` snapshots (history) and `.stick.json` roundtrips stay exact.
//! Borrowed time-base conventions: frames are one-based; owners translate
//! their own seconds to and from frames.
const std = @import("std");
const geometry = @import("geometry");

pub const max_tracks = 64;
pub const max_shapes = 8;
pub const max_keys = 128;
pub const max_fps = 240;
pub const default_export_end = 40;
pub const max_clip = std.math.maxInt(u32);

pub const Interp = enum { step, linear, cubic };
pub const Loop = struct { first: u32, last: u32 };
pub const TrackKind = enum { bend, weight, position };

/// Sampling error of a track with no keys.
pub const EmptyTrack = error{EmptyTrack};

pub const Value = union(enum) {
    bend: [3]f32,
    weight: f32,
    position: [3]f32,
};

pub const Key = struct { frame: u32, value: Value };

pub const LayerName = struct {
    bytes: [64:0]u8 = @splat(0),

    pub fn init(raw: []const u8) !LayerName {
        const name = std.mem.trim(u8, raw, " ");
        var result: LayerName = .{};
        if (name.len > result.bytes.len or !std.unicode.utf8ValidateSlice(name)) return error.InvalidLayerName;
        for (name) |ch| if (std.ascii.isControl(ch)) return error.InvalidLayerName;
        @memcpy(result.bytes[0..name.len], name);
        return result;
    }

    pub fn text(self: *const LayerName) [:0]const u8 {
        return std.mem.sliceTo(&self.bytes, 0);
    }
};

pub const Track = struct {
    kind: TrackKind,
    label: LayerName = .{},
    edge: [2]u32 = .{ 0, 0 },
    shape: usize = 0,
    point: u32 = 0,
    interp: Interp = .linear,
    key_count: usize = 0,
    keys: [max_keys]Key = @splat(.{ .frame = 0, .value = .{ .weight = 0 } }),

    pub fn bendTrack(edge: [2]u32) Track {
        return .{ .kind = .bend, .edge = edge };
    }

    pub fn weightTrack(shape: usize) Track {
        return .{ .kind = .weight, .shape = shape };
    }

    pub fn sameEdge(a: [2]u32, b: [2]u32) bool {
        return (a[0] == b[0] and a[1] == b[1]) or (a[0] == b[1] and a[1] == b[0]);
    }

    pub fn findKey(self: *const Track, frame: u32) ?usize {
        var lo: usize = 0;
        var hi: usize = self.key_count;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.keys[mid].frame < frame) lo = mid + 1 else hi = mid;
        }
        if (lo < self.key_count and self.keys[lo].frame == frame) return lo;
        return null;
    }

    fn checkValue(self: *const Track, value: Value) !void {
        switch (value) {
            .bend => |radians| {
                if (self.kind != .bend) return error.InvalidTrack;
                for (radians) |r| if (!std.math.isFinite(r) or @abs(r) > 16) return error.InvalidKey;
            },
            .position => |position| {
                if (self.kind != .position) return error.InvalidTrack;
                for (position) |coordinate| if (!std.math.isFinite(coordinate)) return error.InvalidKey;
            },
            .weight => |weight| {
                if (self.kind != .weight) return error.InvalidTrack;
                if (!std.math.isFinite(weight) or weight < 0 or weight > 1) return error.InvalidKey;
            },
        }
    }

    /// Insert or replace. Keys stay sorted with strictly increasing frames.
    pub fn setKey(self: *Track, key: Key) !void {
        if (key.frame == 0) return error.InvalidKey;
        try self.checkValue(key.value);
        if (self.findKey(key.frame)) |at| {
            self.keys[at] = key;
            return;
        }
        if (self.key_count == max_keys) return error.TrackFull;
        var at: usize = self.key_count;
        while (at > 0 and self.keys[at - 1].frame > key.frame) : (at -= 1) {
            self.keys[at] = self.keys[at - 1];
        }
        self.keys[at] = key;
        self.key_count += 1;
    }

    pub fn removeKey(self: *Track, frame: u32) bool {
        const at = self.findKey(frame) orelse return false;
        std.mem.copyForwards(Key, self.keys[at .. self.key_count - 1], self.keys[at + 1 .. self.key_count]);
        self.keys[self.key_count - 1] = .{ .frame = 0, .value = .{ .weight = 0 } };
        self.key_count -= 1;
        return true;
    }

    /// Move a key within this track without replacing an occupied frame.
    pub fn moveKey(self: *Track, from: u32, to: u32) !void {
        const start = self.findKey(from) orelse return error.MissingKey;
        if (from == to) return;
        if (to == 0) return error.InvalidKey;
        if (self.findKey(to) != null) return error.KeyFrameOccupied;

        const value = self.keys[start].value;
        var at = start;
        if (to < from) {
            while (at > 0 and self.keys[at - 1].frame > to) : (at -= 1) {
                self.keys[at] = self.keys[at - 1];
            }
        } else {
            while (at + 1 < self.key_count and self.keys[at + 1].frame < to) : (at += 1) {
                self.keys[at] = self.keys[at + 1];
            }
        }
        self.keys[at] = .{ .frame = to, .value = value };
    }

    fn scalarComponent(self: *const Track, axis: usize, time: f64) !f64 {
        const count = self.key_count;
        if (count == 0) return 0;
        const first = self.keys[0];
        const last = self.keys[count - 1];
        if (time <= @as(f64, @floatFromInt(first.frame))) return componentOf(first.value, axis);
        if (time >= @as(f64, @floatFromInt(last.frame))) return componentOf(last.value, axis);
        // Bracket: keys[i].frame <= time < keys[i + 1].frame.
        var lo: usize = 0;
        var hi: usize = count;
        while (hi - lo > 1) {
            const mid = lo + (hi - lo) / 2;
            if (@as(f64, @floatFromInt(self.keys[mid].frame)) <= time) lo = mid else hi = mid;
        }
        const lower = self.keys[lo];
        if (@as(f64, @floatFromInt(lower.frame)) == time) return componentOf(lower.value, axis);
        const upper = self.keys[hi];
        var pair: [2]geometry.animation.Key = .{
            .{ .time = @floatFromInt(lower.frame), .value = componentOf(lower.value, axis) },
            .{ .time = @floatFromInt(upper.frame), .value = componentOf(upper.value, axis) },
        };
        return geometry.animation.scalar(&pair, time, switch (self.interp) {
            .step => .step,
            .linear => .linear,
            .cubic => .cubic,
        });
    }

    /// Continuous-time sample. Frame keys participate as exact times, so the
    /// result inside a segment matches a full conversion of the whole track.
    pub fn sampleBend(self: *const Track, time: f64) ![3]f32 {
        if (self.kind != .bend) return error.InvalidTrack;
        if (self.key_count == 0) return .{ 0, 0, 0 };
        return .{
            @floatCast(try self.scalarComponent(0, time)),
            @floatCast(try self.scalarComponent(1, time)),
            @floatCast(try self.scalarComponent(2, time)),
        };
    }

    pub fn samplePosition(self: *const Track, time: f64) ![3]f32 {
        if (self.kind != .position) return error.InvalidTrack;
        return .{
            @floatCast(try self.scalarComponent(0, time)),
            @floatCast(try self.scalarComponent(1, time)),
            @floatCast(try self.scalarComponent(2, time)),
        };
    }

    pub fn sampleWeight(self: *const Track, time: f64) !f32 {
        if (self.kind != .weight) return error.InvalidTrack;
        if (self.key_count == 0) return 0;
        return @floatCast(try self.scalarComponent(0, time));
    }
};

fn componentOf(value: Value, axis: usize) f64 {
    return switch (value) {
        .bend, .position => |vector| vector[axis],
        .weight => |weight| weight,
    };
}

pub const Clock = struct {
    fps: u32 = 30,
    /// Derived from the deepest key; not serialized.
    end: u32 = 1,
    loop: ?Loop = null,

    /// Continuous frame time for sampling. Playback starts at seconds = 0 on
    /// the first frame. Looping wraps floor-style across the inclusive range
    /// `[loop.first, loop.last]` — the seam instant wraps to `loop.first`,
    /// so `loop.last` is reachable as the instant before it. One-shot clamps
    /// to `[1, end]`.
    pub fn trackTime(self: Clock, seconds: f64) !f64 {
        if (!std.math.isFinite(seconds)) return error.InvalidTime;
        const fps: f64 = @floatFromInt(self.fps);
        if (self.loop) |l| {
            const period: f64 = @floatFromInt(l.last - l.first + 1);
            const offset = std.math.mod(f64, seconds * fps, period) catch return error.InvalidTime;
            return @as(f64, @floatFromInt(l.first)) + offset;
        }
        const base = seconds * fps + 1;
        return std.math.clamp(base, 1, @as(f64, @floatFromInt(self.end)));
    }

    /// Ruler position matching `trackTime`.
    pub fn displayFrame(self: Clock, seconds: f64) !u32 {
        const time = try self.trackTime(seconds);
        const frame: u32 = @intFromFloat(@floor(@min(time, @as(f64, @floatFromInt(max_clip)))));
        return @min(if (self.loop) |l| l.last else self.end, @max(1, frame));
    }
};

pub const Data = struct {
    clock: Clock = .{},
    root: ?u32 = null,
    export_range: ?Loop = null,
    export_full: bool = false,
    track_count: usize = 0,
    tracks: [max_tracks]Track = @splat(Track{ .kind = .bend }),

    pub fn exportRange(self: *const Data) Loop {
        return self.export_range orelse .{
            .first = 1,
            .last = if (self.export_full) self.clock.end else default_export_end,
        };
    }

    pub fn track(self: *const Data, index: usize) ?*const Track {
        if (index >= self.track_count) return null;
        return &self.tracks[index];
    }

    pub fn bendTrack(self: *Data, edge: [2]u32) ?*Track {
        const index = self.bendTrackIndex(edge) orelse return null;
        return &self.tracks[index];
    }

    pub fn bendTrackIndex(self: *Data, edge: [2]u32) ?usize {
        for (self.tracks[0..self.track_count], 0..) |*t, i| {
            if (t.kind == .bend and Track.sameEdge(t.edge, edge)) return i;
        }
        return null;
    }

    pub fn bendTrackConst(self: *const Data, edge: [2]u32) ?*const Track {
        for (self.tracks[0..self.track_count]) |*t| {
            if (t.kind == .bend and Track.sameEdge(t.edge, edge)) return t;
        }
        return null;
    }

    pub fn positionTrackIndex(self: *const Data, point: u32) ?usize {
        for (self.tracks[0..self.track_count], 0..) |*t, i| {
            if (t.kind == .position and t.point == point) return i;
        }
        return null;
    }

    pub fn setPositionKey(self: *Data, point: u32, frame: u32, position: [3]f32) !void {
        if (self.positionTrackIndex(point)) |i| {
            try self.tracks[i].setKey(.{ .frame = frame, .value = .{ .position = position } });
        } else {
            if (self.track_count == max_tracks) return error.TrackLimit;
            var position_track: Track = .{ .kind = .position, .point = point };
            if (frame > 1) try position_track.setKey(.{ .frame = 1, .value = .{ .position = .{ 0, 0, 0 } } });
            try position_track.setKey(.{ .frame = frame, .value = .{ .position = position } });
            self.tracks[self.track_count] = position_track;
            self.track_count += 1;
        }
        self.fixup();
    }

    pub fn weightTrackIndex(self: *const Data, shape: usize) ?usize {
        for (self.tracks[0..self.track_count], 0..) |*t, i| {
            if (t.kind == .weight and t.shape == shape) return i;
        }
        return null;
    }

    pub fn weightTrack(self: *Data, shape: usize) ?*Track {
        const index = self.weightTrackIndex(shape) orelse return null;
        return &self.tracks[index];
    }

    /// Insert-or-vivify is the edit surface: setting a bend key on a branch
    /// that has no track creates one. Returns the track holding the key.
    pub fn setBendKey(self: *Data, doc_edge: [2]u32, frame: u32, radians: [3]f32) !*Track {
        const existing = self.bendTrack(doc_edge) orelse blk: {
            if (self.track_count == max_tracks) return error.TrackLimit;
            self.tracks[self.track_count] = Track.bendTrack(doc_edge);
            self.track_count += 1;
            break :blk &self.tracks[self.track_count - 1];
        };
        try existing.setKey(.{ .frame = frame, .value = .{ .bend = radians } });
        self.fixup();
        return existing;
    }

    /// Removing the last key of a bend track removes the track itself.
    pub fn removeBendKey(self: *Data, edge: [2]u32, frame: u32) bool {
        const index = self.bendTrackIndex(edge) orelse return false;
        return self.removeTrackKey(index, frame);
    }

    pub fn removeTrackKey(self: *Data, index: usize, frame: u32) bool {
        if (index >= self.track_count) return false;
        if (!self.tracks[index].removeKey(frame)) return false;
        if (self.tracks[index].key_count == 0) {
            std.mem.copyForwards(Track, self.tracks[index .. self.track_count - 1], self.tracks[index + 1 .. self.track_count]);
            self.tracks[self.track_count - 1] = .{ .kind = .bend };
            self.track_count -= 1;
        }
        self.fixup();
        return true;
    }

    pub fn deepestFrame(self: *const Data) u32 {
        var deepest: u32 = 1;
        for (self.tracks[0..self.track_count]) |*t| {
            if (t.key_count != 0) deepest = @max(deepest, t.keys[t.key_count - 1].frame);
        }
        return deepest;
    }

    /// Recompute the serialized-nothing derived clock bound after any edit.
    pub fn fixup(self: *Data) void {
        self.clock.end = self.deepestFrame();
    }
};

pub const ValidateError = error{
    InvalidClock,
    InvalidTrack,
    DuplicateTrack,
};

/// All structural guarantees the file format promises (section 12).
pub fn validate(data: *const Data, shape_count: usize) !void {
    if (data.clock.fps == 0 or data.clock.fps > max_fps) return error.InvalidClock;
    if (data.clock.end < 1) return error.InvalidClock;
    if (data.track_count > max_tracks or shape_count > max_shapes) return error.InvalidTrack;
    if (data.export_full and data.export_range != null) return error.InvalidClock;
    for ([_]?Loop{ data.clock.loop, data.export_range }) |range| {
        if (range) |r| if (r.first == 0 or r.last < r.first) return error.InvalidClock;
    }
    for (data.tracks[0..data.track_count], 0..) |*t, i| {
        switch (t.kind) {
            .bend => if (t.edge[0] == 0 or t.edge[1] == 0 or t.edge[0] == t.edge[1]) return error.InvalidTrack,
            .weight => if (t.shape >= shape_count) return error.InvalidTrack,
            .position => if (t.point == 0) return error.InvalidTrack,
        }
        for (data.tracks[0..i]) |*other| {
            if (other.kind != t.kind) continue;
            const same = switch (t.kind) {
                .bend => Track.sameEdge(other.edge, t.edge),
                .weight => other.shape == t.shape,
                .position => other.point == t.point,
            };
            if (same) return error.DuplicateTrack;
        }
        if (t.key_count > max_keys) return error.InvalidTrack;
        var prior: u32 = 0;
        for (t.keys[0..t.key_count], 0..) |key, k| {
            if (key.frame == 0 or (k != 0 and key.frame <= prior)) return error.InvalidTrack;
            prior = key.frame;
            t.checkValue(key.value) catch return error.InvalidTrack;
        }
    }
}

test "bend keys stay sorted, replace in place and count against the cap" {
    var track = Track.bendTrack(.{ 1, 2 });
    try track.setKey(.{ .frame = 30, .value = .{ .bend = .{ 0, 0.4, 0 } } });
    try track.setKey(.{ .frame = 1, .value = .{ .bend = .{ 0, 0, 0 } } });
    try track.setKey(.{ .frame = 7, .value = .{ .bend = .{ 0, 0.1, 0 } } });
    try std.testing.expectEqual(@as(usize, 3), track.key_count);
    try std.testing.expectEqual(@as(u32, 1), track.keys[0].frame);
    try std.testing.expectEqual(@as(u32, 30), track.keys[2].frame);
    try track.setKey(.{ .frame = 7, .value = .{ .bend = .{ 0, 0.2, 0 } } });
    try std.testing.expectEqual(@as(usize, 3), track.key_count);
    try std.testing.expectEqual(@as(f32, 0.2), track.keys[1].value.bend[1]);
    var full = Track.bendTrack(.{ 3, 4 });
    for (0..max_keys) |f| try full.setKey(.{ .frame = @intCast(f + 1), .value = .{ .bend = .{ 0, 0, 0 } } });
    try std.testing.expectError(error.TrackFull, full.setKey(.{ .frame = max_keys + 1, .value = .{ .bend = .{ 0, 0, 0 } } }));
}

test "key moves reject collisions and preserve order, values and track settings" {
    var track = Track.weightTrack(3);
    track.interp = .cubic;
    try track.setKey(.{ .frame = 1, .value = .{ .weight = 0 } });
    try track.setKey(.{ .frame = 6, .value = .{ .weight = 0.25 } });
    try track.setKey(.{ .frame = 12, .value = .{ .weight = 0.75 } });
    const original = track;
    try std.testing.expectError(error.KeyFrameOccupied, track.moveKey(1, 12));
    try std.testing.expectError(error.InvalidKey, track.moveKey(6, 0));
    try std.testing.expectError(error.MissingKey, track.moveKey(3, 4));
    try track.moveKey(6, 6);
    try std.testing.expectEqualDeep(original, track);
    try track.moveKey(1, 10);
    try track.moveKey(12, 2);
    try std.testing.expectEqualSlices(Key, &.{
        .{ .frame = 2, .value = .{ .weight = 0.75 } },
        .{ .frame = 6, .value = .{ .weight = 0.25 } },
        .{ .frame = 10, .value = .{ .weight = 0 } },
    }, track.keys[0..track.key_count]);
    try std.testing.expectEqual(.cubic, track.interp);
    try std.testing.expectEqual(@as(usize, 3), track.shape);
}

test "removing the last key drops the whole bend track" {
    var data: Data = .{};
    _ = try data.setBendKey(.{ 5, 6 }, 4, .{ 0, 0, 0 });
    try std.testing.expectEqual(@as(usize, 1), data.track_count);
    try std.testing.expect(data.removeBendKey(.{ 6, 5 }, 4));
    try std.testing.expectEqual(@as(usize, 0), data.track_count);
    try std.testing.expect(!data.removeBendKey(.{ 5, 6 }, 4));
    try std.testing.expectEqual(@as(u32, 1), data.clock.end);
}

test "samples match full-track interpolation and clamped ends" {
    var track = Track.bendTrack(.{ 1, 2 });
    try track.setKey(.{ .frame = 1, .value = .{ .bend = .{ 0, 0, 0 } } });
    try track.setKey(.{ .frame = 9, .value = .{ .bend = .{ 0, 2, 0 } } });
    const middle = try track.sampleBend(5);
    try std.testing.expectApproxEqAbs(@as(f32, 1), middle[1], 1e-4);
    const before = try track.sampleBend(0.5);
    try std.testing.expectEqual(@as(f32, 0), before[1]);
    const beyond = try track.sampleBend(99);
    try std.testing.expectEqual(@as(f32, 2), beyond[1]);
    track.interp = .step;
    const stepped = try track.sampleBend(8.999);
    try std.testing.expectEqual(@as(f32, 0), stepped[1]);
    const empty = Track.bendTrack(.{ 2, 3 });
    try std.testing.expectEqual([3]f32{ 0, 0, 0 }, try empty.sampleBend(5));
}

test "the clock wraps floor-style into the loop and clamps one-shot" {
    const looping: Clock = .{ .fps = 30, .loop = .{ .first = 10, .last = 40 } };
    try std.testing.expectEqual(@as(f64, 10), try looping.trackTime(0));
    try std.testing.expectEqual(@as(f64, 13), try looping.trackTime(0.1));
    try std.testing.expectEqual(@as(f64, 40), try looping.trackTime(30.0 / 30.0));
    try std.testing.expectEqual(@as(f64, 10.5), try looping.trackTime(31.5 / 30.0));
    try std.testing.expectEqual(@as(f64, 26), try looping.trackTime(-0.5));
    const finite: Clock = .{ .fps = 30, .end = 30 };
    try std.testing.expectEqual(@as(f64, 15), try finite.trackTime(14.0 / 30.0));
    try std.testing.expectEqual(@as(f64, 30), try finite.trackTime(100));
    try std.testing.expectEqual(@as(f64, 1), try finite.trackTime(-100));
    try std.testing.expectError(error.InvalidTime, finite.trackTime(std.math.nan(f64)));
    try std.testing.expectEqual(@as(u32, 30), try finite.displayFrame(100));
}

test "seam behavior: loop.last is the instant before the wrap to loop.first" {
    const looping: Clock = .{ .fps = 30, .end = 8, .loop = .{ .first = 5, .last = 8 } };
    try std.testing.expectEqual(@as(f64, 8), try looping.trackTime(3.0 / 30.0));
    try std.testing.expectEqual(@as(f64, 5), try looping.trackTime(4.0 / 30.0));
    var track = Track.bendTrack(.{ 1, 2 });
    try track.setKey(.{ .frame = 5, .value = .{ .bend = .{ 0, 1, 0 } } });
    try track.setKey(.{ .frame = 8, .value = .{ .bend = .{ 0, 2, 0 } } });
    try std.testing.expectEqual(@as(f32, 2), (try track.sampleBend(try looping.trackTime(3.0 / 30.0)))[1]);
    try std.testing.expectEqual(@as(f32, 1), (try track.sampleBend(try looping.trackTime(4.0 / 30.0)))[1]);
    try std.testing.expectEqual(@as(u32, 5), try looping.displayFrame((4.0 / 30.0) + 1e-9));
}

test "loop display and key bounds preserve valid frame numbers" {
    const clock: Clock = .{ .fps = 30, .end = 1, .loop = .{ .first = 5, .last = 12 } };
    try std.testing.expectEqual(@as(u32, 5), try clock.displayFrame(0));
    try std.testing.expectEqual(@as(u32, 11), try clock.displayFrame(0.2));
    var track = Track.bendTrack(.{ 1, 2 });
    try std.testing.expectError(error.InvalidKey, track.setKey(.{ .frame = 0, .value = .{ .bend = .{ 0, 0, 0 } } }));
    try track.setKey(.{ .frame = max_clip, .value = .{ .bend = .{ 0, 0, 0 } } });
}
