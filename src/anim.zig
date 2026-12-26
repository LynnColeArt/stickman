//! Pure animation model: clock, tracks, keys, sampling and validation.
//! Borrowed time-base conventions: frames are one-based; owners translate
//! their own seconds to and from frames.
const std = @import("std");
const geometry = @import("geometry");

const storage = @import("storage.zig");
// Track descriptors grow with actual targets. Only key storage is shared.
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

    pub fn jsonStringify(self: *const LayerName, writer: anytype) !void {
        try writer.write(self.text());
    }
    pub fn jsonParse(a: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !LayerName {
        const str = try std.json.innerParse([]const u8, a, source, options);
        return init(str) catch return error.InvalidCharacter;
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
    first: usize = 0,

    pub fn keys(self: *const Track, data: *const Data) []const Key {
        return data.pool[self.first..][0..self.key_count];
    }

    pub fn bendTrack(edge: [2]u32) Track {
        return .{ .kind = .bend, .edge = edge };
    }

    pub fn weightTrack(shape: usize) Track {
        return .{ .kind = .weight, .shape = shape };
    }

    pub fn sameEdge(a: [2]u32, b: [2]u32) bool {
        return (a[0] == b[0] and a[1] == b[1]) or (a[0] == b[1] and a[1] == b[0]);
    }

    pub fn findKey(self: *const Track, data: *const Data, frame: u32) ?usize {
        var lo: usize = 0;
        var hi: usize = self.key_count;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.keys(data)[mid].frame < frame) lo = mid + 1 else hi = mid;
        }
        if (lo < self.key_count and self.keys(data)[lo].frame == frame) return lo;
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
    pub fn setKey(self: *Track, data: *Data, key: Key) !void {
        if (key.frame == 0) return error.InvalidKey;
        try self.checkValue(key.value);
        if (self.findKey(data, key.frame)) |i| {
            data.pool[self.first + i] = key;
            return;
        }
        try storage.reserve(Key, &data.pool, data.used + 1);
        if (self.key_count == 0) {
            self.first = data.used;
            var found = false;
            for (data.tracks[0..data.track_count]) |*other| {
                if (found and other.key_count > 0) {
                    self.first = other.first;
                    break;
                }
                if (other == self) found = true;
            }
        }
        var at = self.first + self.key_count;
        while (at > self.first and data.pool[at - 1].frame > key.frame) at -= 1;
        std.mem.copyBackwards(Key, data.pool[at + 1 .. data.used + 1], data.pool[at..data.used]);
        for (data.tracks[0..data.track_count]) |*other| {
            if (other != self and other.key_count != 0 and other.first >= at) other.first += 1;
        }
        data.pool[at] = key;
        data.used += 1;
        self.key_count += 1;
    }

    pub fn removeKey(self: *Track, data: *Data, frame: u32) bool {
        const at = self.first + (self.findKey(data, frame) orelse return false);
        data.used -= 1;
        std.mem.copyForwards(Key, data.pool[at..data.used], data.pool[at + 1 .. data.used + 1]);
        for (data.tracks[0..data.track_count]) |*other| if (other.first > at) {
            other.first -= 1;
        };
        data.pool[data.used] = empty_key;
        self.key_count -= 1;
        if (self.key_count == 0) self.first = 0;
        return true;
    }

    /// Move a key within this track without replacing an occupied frame.
    pub fn moveKey(self: *Track, data: *Data, from: u32, to: u32) !void {
        const start = self.findKey(data, from) orelse return error.MissingKey;
        if (from == to) return;
        if (to == 0) return error.InvalidKey;
        if (self.findKey(data, to) != null) return error.KeyFrameOccupied;

        const items = data.pool[self.first..][0..self.key_count];
        const value = items[start].value;
        var at = start;
        if (to < from) {
            while (at > 0 and items[at - 1].frame > to) : (at -= 1) {
                items[at] = items[at - 1];
            }
        } else {
            while (at + 1 < self.key_count and items[at + 1].frame < to) : (at += 1) {
                items[at] = items[at + 1];
            }
        }
        items[at] = .{ .frame = to, .value = value };
    }

    fn scalarComponent(self: *const Track, data: *const Data, axis: usize, time: f64) !f64 {
        const count = self.key_count;
        if (count == 0) return 0;
        const first = self.keys(data)[0];
        const last = self.keys(data)[count - 1];
        if (time <= @as(f64, @floatFromInt(first.frame))) return componentOf(first.value, axis);
        if (time >= @as(f64, @floatFromInt(last.frame))) return componentOf(last.value, axis);
        // Bracket: keys[i].frame <= time < keys[i + 1].frame.
        var lo: usize = 0;
        var hi: usize = count;
        while (hi - lo > 1) {
            const mid = lo + (hi - lo) / 2;
            if (@as(f64, @floatFromInt(self.keys(data)[mid].frame)) <= time) lo = mid else hi = mid;
        }
        const lower = self.keys(data)[lo];
        if (@as(f64, @floatFromInt(lower.frame)) == time) return componentOf(lower.value, axis);
        const upper = self.keys(data)[hi];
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
    pub fn sampleBend(self: *const Track, data: *const Data, time: f64) ![3]f32 {
        if (self.kind != .bend) return error.InvalidTrack;
        if (self.key_count == 0) return .{ 0, 0, 0 };
        return .{
            @floatCast(try self.scalarComponent(data, 0, time)),
            @floatCast(try self.scalarComponent(data, 1, time)),
            @floatCast(try self.scalarComponent(data, 2, time)),
        };
    }

    pub fn samplePosition(self: *const Track, data: *const Data, time: f64) ![3]f32 {
        if (self.kind != .position) return error.InvalidTrack;
        return .{
            @floatCast(try self.scalarComponent(data, 0, time)),
            @floatCast(try self.scalarComponent(data, 1, time)),
            @floatCast(try self.scalarComponent(data, 2, time)),
        };
    }

    pub fn sampleWeight(self: *const Track, data: *const Data, time: f64) !f32 {
        if (self.kind != .weight) return error.InvalidTrack;
        if (self.key_count == 0) return 0;
        return @floatCast(try self.scalarComponent(data, 0, time));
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

pub const groups = @import("groups.zig");
const empty_key: Key = .{ .frame = 0, .value = .{ .weight = 0 } };
pub const Data = struct {
    surface_end: u32 = 0,
    pool: []Key = &.{},
    used: usize = 0,

    scene: groups.Scene = .{},
    clock: Clock = .{},
    root: ?u32 = null,
    export_range: ?Loop = null,
    export_full: bool = false,
    track_count: usize = 0,
    tracks: []Track = &.{},

    pub fn reserveTracks(self: *Data, count: usize) !void {
        try storage.reserve(Track, &self.tracks, count);
    }

    pub fn deinit(self: *const Data) void {
        storage.allocator.free(self.pool);
        storage.allocator.free(self.tracks);
        storage.allocator.free(self.scene.keys);
        storage.allocator.free(self.scene.items);
        storage.allocator.free(self.scene.links);
    }

    pub fn eql(self: *const Data, other: *const Data, points: usize) bool {
        return self.used == other.used and self.track_count == other.track_count and
            self.root == other.root and self.export_full == other.export_full and
            std.meta.eql(self.export_range, other.export_range) and std.meta.eql(self.clock, other.clock) and
            storage.equal(Key, self.pool[0..self.used], other.pool[0..other.used]) and
            storage.equal(Track, self.tracks[0..self.track_count], other.tracks[0..other.track_count]) and
            self.scene.eql(&other.scene, points);
    }

    pub fn setWeightKey(self: *Data, shape: usize, frame: u32, weight: f32) !void {
        if (self.weightTrack(shape)) |t| {
            try t.setKey(self, .{ .frame = frame, .value = .{ .weight = weight } });
        } else {
            try self.reserveTracks(self.track_count + 1);
            var t = Track.weightTrack(shape);
            if (frame > 1) try storage.reserve(Key, &self.pool, self.used + 2);
            try t.setKey(self, .{ .frame = frame, .value = .{ .weight = weight } });
            if (frame > 1) try t.setKey(self, .{ .frame = 1, .value = .{ .weight = 0 } });
            self.tracks[self.track_count] = t;
            self.track_count += 1;
        }
        self.fixup();
    }

    pub fn exportRange(self: *const Data) Loop {
        return self.export_range orelse .{
            .first = 1,
            .last = if (self.export_full or self.surface_end != 0) self.clock.end else default_export_end,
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
            try self.tracks[i].setKey(self, .{ .frame = frame, .value = .{ .position = position } });
        } else {
            try self.reserveTracks(self.track_count + 1);
            if (frame > 1) try storage.reserve(Key, &self.pool, self.used + 2);
            var position_track: Track = .{ .kind = .position, .point = point };
            try position_track.setKey(self, .{ .frame = frame, .value = .{ .position = position } });
            if (frame > 1) try position_track.setKey(self, .{ .frame = 1, .value = .{ .position = .{ 0, 0, 0 } } });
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
        const key = Key{ .frame = frame, .value = .{ .bend = radians } };
        if (self.bendTrack(doc_edge)) |existing| {
            try existing.setKey(self, key);
            self.fixup();
            return existing;
        }
        try self.reserveTracks(self.track_count + 1);
        var fresh = Track.bendTrack(doc_edge);
        try fresh.setKey(self, key);
        self.tracks[self.track_count] = fresh;
        self.track_count += 1;
        self.fixup();
        return &self.tracks[self.track_count - 1];
    }

    /// Removing the last key of a bend track removes the track itself.
    pub fn removeBendKey(self: *Data, edge: [2]u32, frame: u32) bool {
        const index = self.bendTrackIndex(edge) orelse return false;
        return self.removeTrackKey(index, frame);
    }

    pub fn removeTrackKey(self: *Data, index: usize, frame: u32) bool {
        if (index >= self.track_count) return false;
        if (!self.tracks[index].removeKey(self, frame)) return false;
        if (self.tracks[index].key_count == 0) {
            std.mem.copyForwards(Track, self.tracks[index .. self.track_count - 1], self.tracks[index + 1 .. self.track_count]);
            self.tracks[self.track_count - 1] = .{ .kind = .bend };
            self.track_count -= 1;
        }
        self.fixup();
        return true;
    }

    pub fn deepestFrame(self: *const Data) u32 {
        var deepest: u32 = @max(1, self.surface_end);
        for (self.scene.keys[0..self.scene.key_count]) |k| deepest = @max(k.frame, deepest);
        for (self.tracks[0..self.track_count]) |*t| {
            if (t.key_count != 0) deepest = @max(deepest, t.keys(self)[t.key_count - 1].frame);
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
    if (data.track_count > data.tracks.len or data.used > data.pool.len) return error.InvalidTrack;
    if (data.export_full and data.export_range != null) return error.InvalidClock;
    for ([_]?Loop{ data.clock.loop, data.export_range }) |range| {
        if (range) |r| if (r.first == 0 or r.last < r.first) return error.InvalidClock;
    }
    var cursor: usize = 0;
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
        if (t.first > data.used or t.key_count > data.used - t.first) return error.InvalidTrack;
        if (t.key_count > 0 and t.first != cursor) return error.InvalidTrack;
        cursor += t.key_count;
        var prior: u32 = 0;
        for (t.keys(data), 0..) |key, k| {
            if (key.frame == 0 or (k != 0 and key.frame <= prior)) return error.InvalidTrack;
            prior = key.frame;
            t.checkValue(key.value) catch return error.InvalidTrack;
        }
    }
    if (cursor != data.used) return error.InvalidTrack;
}

test "bend keys stay sorted, replace in place and grow beyond 8192 keys" {
    var pool: Data = .{};
    defer pool.deinit();
    var track = Track.bendTrack(.{ 1, 2 });
    try track.setKey(&pool, .{ .frame = 30, .value = .{ .bend = .{ 0, 0.4, 0 } } });
    try track.setKey(&pool, .{ .frame = 1, .value = .{ .bend = .{ 0, 0, 0 } } });
    try track.setKey(&pool, .{ .frame = 7, .value = .{ .bend = .{ 0, 0.1, 0 } } });
    try std.testing.expectEqual(@as(usize, 3), track.key_count);
    try std.testing.expectEqual(@as(u32, 1), track.keys(&pool)[0].frame);
    try std.testing.expectEqual(@as(u32, 30), track.keys(&pool)[2].frame);
    try track.setKey(&pool, .{ .frame = 7, .value = .{ .bend = .{ 0, 0.2, 0 } } });
    try std.testing.expectEqual(@as(usize, 3), track.key_count);
    try std.testing.expectEqual(@as(f32, 0.2), track.keys(&pool)[1].value.bend[1]);
    pool.deinit();
    pool = .{};
    var full = Track.bendTrack(.{ 3, 4 });
    for (0..9000) |f| try full.setKey(&pool, .{ .frame = @intCast(f + 1), .value = .{ .bend = .{ 0, 0, 0 } } });
    try std.testing.expectEqual(9000, full.keys(&pool).len);
}

test "key moves reject collisions and preserve order, values and track settings" {
    var pool: Data = .{};
    defer pool.deinit();
    var track = Track.weightTrack(3);
    track.interp = .cubic;
    try track.setKey(&pool, .{ .frame = 1, .value = .{ .weight = 0 } });
    try track.setKey(&pool, .{ .frame = 6, .value = .{ .weight = 0.25 } });
    try track.setKey(&pool, .{ .frame = 12, .value = .{ .weight = 0.75 } });
    const original = track;
    try std.testing.expectError(error.KeyFrameOccupied, track.moveKey(&pool, 1, 12));
    try std.testing.expectError(error.InvalidKey, track.moveKey(&pool, 6, 0));
    try std.testing.expectError(error.MissingKey, track.moveKey(&pool, 3, 4));
    try track.moveKey(&pool, 6, 6);
    try std.testing.expectEqualDeep(original, track);
    try track.moveKey(&pool, 1, 10);
    try track.moveKey(&pool, 12, 2);
    try std.testing.expectEqualSlices(Key, &.{
        .{ .frame = 2, .value = .{ .weight = 0.75 } },
        .{ .frame = 6, .value = .{ .weight = 0.25 } },
        .{ .frame = 10, .value = .{ .weight = 0 } },
    }, track.keys(&pool));
    try std.testing.expectEqual(.cubic, track.interp);
    try std.testing.expectEqual(@as(usize, 3), track.shape);
}

test "removing the last key drops the whole bend track" {
    var data: Data = .{};
    defer data.deinit();
    _ = try data.setBendKey(.{ 5, 6 }, 4, .{ 0, 0, 0 });
    try std.testing.expectEqual(@as(usize, 1), data.track_count);
    try std.testing.expect(data.removeBendKey(.{ 6, 5 }, 4));
    try std.testing.expectEqual(@as(usize, 0), data.track_count);
    try std.testing.expect(!data.removeBendKey(.{ 5, 6 }, 4));
    try std.testing.expectEqual(@as(u32, 1), data.clock.end);
}

test "samples match full-track interpolation and clamped ends" {
    var pool: Data = .{};
    defer pool.deinit();
    var track = Track.bendTrack(.{ 1, 2 });
    try track.setKey(&pool, .{ .frame = 1, .value = .{ .bend = .{ 0, 0, 0 } } });
    try track.setKey(&pool, .{ .frame = 9, .value = .{ .bend = .{ 0, 2, 0 } } });
    const middle = try track.sampleBend(&pool, 5);
    try std.testing.expectApproxEqAbs(@as(f32, 1), middle[1], 1e-4);
    const before = try track.sampleBend(&pool, 0.5);
    try std.testing.expectEqual(@as(f32, 0), before[1]);
    const beyond = try track.sampleBend(&pool, 99);
    try std.testing.expectEqual(@as(f32, 2), beyond[1]);
    track.interp = .step;
    const stepped = try track.sampleBend(&pool, 8.999);
    try std.testing.expectEqual(@as(f32, 0), stepped[1]);
    const empty = Track.bendTrack(.{ 2, 3 });
    try std.testing.expectEqual([3]f32{ 0, 0, 0 }, try empty.sampleBend(&pool, 5));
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
    var pool: Data = .{};
    defer pool.deinit();
    var track = Track.bendTrack(.{ 1, 2 });
    try track.setKey(&pool, .{ .frame = 5, .value = .{ .bend = .{ 0, 1, 0 } } });
    try track.setKey(&pool, .{ .frame = 8, .value = .{ .bend = .{ 0, 2, 0 } } });
    try std.testing.expectEqual(@as(f32, 2), (try track.sampleBend(&pool, try looping.trackTime(3.0 / 30.0)))[1]);
    try std.testing.expectEqual(@as(f32, 1), (try track.sampleBend(&pool, try looping.trackTime(4.0 / 30.0)))[1]);
    try std.testing.expectEqual(@as(u32, 5), try looping.displayFrame((4.0 / 30.0) + 1e-9));
}

test "loop display and key bounds preserve valid frame numbers" {
    const clock: Clock = .{ .fps = 30, .end = 1, .loop = .{ .first = 5, .last = 12 } };
    try std.testing.expectEqual(@as(u32, 5), try clock.displayFrame(0));
    try std.testing.expectEqual(@as(u32, 11), try clock.displayFrame(0.2));
    var pool: Data = .{};
    defer pool.deinit();
    var track = Track.bendTrack(.{ 1, 2 });
    try std.testing.expectError(error.InvalidKey, track.setKey(&pool, .{ .frame = 0, .value = .{ .bend = .{ 0, 0, 0 } } }));
    try track.setKey(&pool, .{ .frame = max_clip, .value = .{ .bend = .{ 0, 0, 0 } } });
}
