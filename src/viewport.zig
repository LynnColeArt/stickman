const std = @import("std");
const core = @import("core");
const c = @import("c.zig").api;
const s = core.surface;
const V = s.V;
const color = core.color;
pub const Camera = struct {
    yaw: f32 = 0.28,
    pitch: f32 = 0.12,
    zoom: f32 = 1,
    target: V = .{ 0, 0.12, 0 },
    pub fn right(self: Camera) V {
        return .{ @cos(self.yaw), 0, -@sin(self.yaw) };
    }
    pub fn up(self: Camera) V {
        return .{ -@sin(self.yaw) * @sin(self.pitch), @cos(self.pitch), -@cos(self.yaw) * @sin(self.pitch) };
    }
    pub fn toward(self: Camera) V {
        return s.cross(self.right(), self.up());
    }
    pub fn factor(self: Camera, w: f32, h: f32) f32 {
        return @min(w, h) * 0.235 / self.zoom;
    }
    pub fn project(self: Camera, p: V, w: f32, h: f32) V {
        const q = s.sub(p, self.target);
        const f = self.factor(w, h);
        return .{ w * 0.5 + s.dot(q, self.right()) * f, h * 0.5 - s.dot(q, self.up()) * f, s.dot(q, self.toward()) };
    }
    pub fn fit(self: *Camera, doc: *const core.document.Document, width: f32, height: f32) void {
        self.zoom = 1;
        if (doc.point_count > 0) {
            var low: [3]f32 = .{ 1000, 1000, 1000 };
            var high: [3]f32 = .{ -1000, -1000, -1000 };
            for (doc.pointSlice()) |p| for (0..3) |k| {
                low[k] = @min(low[k], p.position[k] - p.size()[k] / 2);
                high[k] = @max(high[k], p.position[k] + p.size()[k] / 2);
            };
            for (doc.patches) |patch| {
                const origin = doc.points[doc.index(patch.point).?].position;
                for (patch.controls) |p| for (0..3) |k| {
                    low[k] = @min(low[k], origin[k] + p[k]);
                    high[k] = @max(high[k], origin[k] + p[k]);
                };
            }
            self.target = core.surface.scale(core.surface.add(low, high), 0.5);
            var extent_x: f32 = 0;
            var extent_y: f32 = 0;
            for (doc.pointSlice()) |p| {
                const q = core.surface.sub(p.position, self.target);
                const r = @max(p.radius, @max(p.size()[0], p.size()[2]) / 2);
                extent_x = @max(extent_x, @abs(core.surface.dot(q, self.right())) + r);
                extent_y = @max(extent_y, @abs(core.surface.dot(q, self.up())) + r);
            }
            for (doc.patches) |patch| {
                const origin = doc.points[doc.index(patch.point).?].position;
                for (patch.controls) |p| {
                    const q = s.sub(s.add(origin, p), self.target);
                    extent_x = @max(extent_x, @abs(s.dot(q, self.right())));
                    extent_y = @max(extent_y, @abs(s.dot(q, self.up())));
                }
            }
            const scale = self.factor(width, height);
            self.zoom = @max(0.3, @max(extent_x * scale / (width * 0.43), extent_y * scale / (height * 0.43)));
        }
    }
};

const CompassFace = struct {
    normal: V,
    up: V,
    tint: [3]f64,
};

const compass_faces = [6]CompassFace{
    .{ .normal = .{ 1, 0, 0 }, .up = .{ 0, 1, 0 }, .tint = .{ 0.91, 0.42, 0.45 } },
    .{ .normal = .{ -1, 0, 0 }, .up = .{ 0, 1, 0 }, .tint = .{ 0.91, 0.42, 0.45 } },
    .{ .normal = .{ 0, 1, 0 }, .up = .{ 0, 0, -1 }, .tint = .{ 0.49, 0.81, 0.55 } },
    .{ .normal = .{ 0, -1, 0 }, .up = .{ 0, 0, 1 }, .tint = .{ 0.49, 0.81, 0.55 } },
    .{ .normal = .{ 0, 0, 1 }, .up = .{ 0, 1, 0 }, .tint = .{ 0.45, 0.69, 0.98 } },
    .{ .normal = .{ 0, 0, -1 }, .up = .{ 0, 1, 0 }, .tint = .{ 0.45, 0.69, 0.98 } },
};

const compass_corners = [_][2]f32{ .{ -1, -1 }, .{ 1, -1 }, .{ 1, 1 }, .{ -1, 1 } };

const Compass = struct {
    cr: ?*c.cairo_t,
    right: V,
    down: V,
    x: f64,
    y: f64,
    half: f32,

    fn init(cr: ?*c.cairo_t, camera: Camera, width: f64, height: f64) ?Compass {
        if (@min(width, height) < 96) return null;
        return .{
            .cr = cr,
            .right = camera.right(),
            .down = s.scale(camera.up(), -1),
            .x = width - 55,
            .y = 55,
            .half = 19,
        };
    }

    fn project(self: Compass, world: V) [2]f64 {
        return .{
            self.x + s.dot(world, self.right) * self.half,
            self.y + s.dot(world, self.down) * self.half,
        };
    }

    fn path(self: Compass, normal: V, right: V, up: V, points: []const [2]f32) void {
        for (points, 0..) |point, index| {
            const world = s.add(normal, s.add(s.scale(right, point[0]), s.scale(up, point[1])));
            const screen = self.project(world);
            if (index == 0) c.cairo_move_to(self.cr, screen[0], screen[1]) else c.cairo_line_to(self.cr, screen[0], screen[1]);
        }
    }

    fn face(self: Compass, item: CompassFace, index: usize, facing: f32) void {
        const across = s.cross(item.up, item.normal);
        self.path(item.normal, across, item.up, &compass_corners);
        c.cairo_close_path(self.cr);
        const shade: f64 = 0.25 + 0.25 * facing;
        const tint = item.tint;
        c.cairo_set_source_rgb(self.cr, tint[0] * shade, tint[1] * shade, tint[2] * shade);
        c.cairo_fill_preserve(self.cr);
        c.cairo_set_source_rgb(self.cr, 0.11 + tint[0] * 0.39, 0.11 + tint[1] * 0.39, 0.11 + tint[2] * 0.39);
        c.cairo_set_line_width(self.cr, 1);
        c.cairo_stroke(self.cr);

        // The signs and letters use face-local coordinates, so the whole
        // label foreshortens and turns with its face.
        if (facing < 0.14) return;
        c.cairo_set_source_rgba(self.cr, 0.96, 0.98, 1, @min(1, (facing - 0.14) / 0.22));
        c.cairo_set_line_width(self.cr, 1.65);
        self.path(item.normal, across, item.up, &.{ .{ -0.61, 0 }, .{ -0.28, 0 } });
        if (index % 2 == 0) self.path(item.normal, across, item.up, &.{ .{ -0.445, -0.17 }, .{ -0.445, 0.17 } });
        switch (index / 2) {
            0 => {
                self.path(item.normal, across, item.up, &.{ .{ -0.04, 0.30 }, .{ 0.47, -0.30 } });
                self.path(item.normal, across, item.up, &.{ .{ -0.04, -0.30 }, .{ 0.47, 0.30 } });
            },
            1 => {
                self.path(item.normal, across, item.up, &.{ .{ -0.04, 0.30 }, .{ 0.215, 0 }, .{ 0.47, 0.30 } });
                self.path(item.normal, across, item.up, &.{ .{ 0.215, 0 }, .{ 0.215, -0.30 } });
            },
            2 => self.path(item.normal, across, item.up, &.{ .{ -0.04, 0.30 }, .{ 0.47, 0.30 }, .{ -0.04, -0.30 }, .{ 0.47, -0.30 } }),
            else => unreachable,
        }
        c.cairo_stroke(self.cr);
    }
};

pub fn drawCompass(cr: ?*c.cairo_t, camera: Camera, width: f64, height: f64) void {
    const compass = Compass.init(cr, camera, width, height) orelse return;
    c.cairo_save(cr);
    defer c.cairo_restore(cr);
    const toward = s.cross(compass.down, compass.right);
    for (compass_faces, 0..) |face, index| {
        const facing = s.dot(face.normal, toward);
        if (facing > 0.001) compass.face(face, index, facing);
    }
}

/// Hit-test the same projected faces used for drawing, in reverse draw order
/// so a click exactly along a shared edge picks the face drawn last.
pub fn snapCompass(camera: Camera, width: f64, height: f64, x: f64, y: f64) ?Camera {
    const compass = Compass.init(null, camera, width, height) orelse return null;
    const reach = 2 * @as(f64, compass.half);
    if (@abs(x - compass.x) > reach or @abs(y - compass.y) > reach) return null;
    const toward = s.cross(compass.down, compass.right);
    var index = compass_faces.len;
    while (index > 0) {
        index -= 1;
        const face = compass_faces[index];
        if (s.dot(face.normal, toward) <= 0.001) continue;
        const across = s.cross(face.up, face.normal);
        var corners: [4][2]f64 = undefined;
        for (compass_corners, &corners) |local, *screen| {
            screen.* = compass.project(s.add(face.normal, s.add(s.scale(across, local[0]), s.scale(face.up, local[1]))));
        }
        for (corners, 0..) |first, i| {
            const next = corners[(i + 1) % corners.len];
            const side = (next[0] - first[0]) * (y - first[1]) - (next[1] - first[1]) * (x - first[0]);
            // Facing polygons wind clockwise because screen Y points down.
            if (side > 0) break;
        } else {
            var snapped = camera;
            const quarter_turn = std.math.pi / 2.0;
            snapped.yaw = switch (index) {
                0 => quarter_turn,
                1 => -quarter_turn,
                5 => std.math.pi,
                else => 0,
            };
            snapped.pitch = switch (index) {
                2 => quarter_turn,
                3 => -quarter_turn,
                else => 0,
            };
            return snapped;
        }
    }
    return null;
}

test "compass snaps all six faces while preserving the camera center and zoom" {
    const orientations = [_][2]f32{
        .{ 1, 0.5 },  .{ -1, 0.5 }, .{ 1, 0.5 },
        .{ 1, -0.5 }, .{ 1, 0.5 },  .{ 2.4, 0.5 },
    };
    for (compass_faces, orientations) |face, angles| {
        const original: Camera = .{ .yaw = angles[0], .pitch = angles[1], .target = .{ 2, 3, 4 }, .zoom = 2 };
        const compass = Compass.init(null, original, 640, 480).?;
        const center = compass.project(face.normal);
        const snapped = snapCompass(original, 640, 480, center[0], center[1]).?;
        try std.testing.expectApproxEqAbs(@as(f32, 1), s.dot(face.normal, snapped.toward()), 0.0001);
        try std.testing.expectEqual(original.target, snapped.target);
        try std.testing.expectEqual(original.zoom, snapped.zoom);
        try std.testing.expect(snapCompass(original, 640, 480, 0, 0) == null);
    }
}

/// Shared by the live camera and offline renders. Values are absolute so a
/// client can restore the previous view without replaying pointer gestures.
pub const View = struct {
    yaw: ?f32 = null,
    pitch: ?f32 = null,
    zoom: ?f32 = null,
    target: ?V = null,
    fit: bool = false,

    pub fn read(camera: Camera) View {
        return .{ .yaw = std.math.radiansToDegrees(camera.yaw), .pitch = std.math.radiansToDegrees(camera.pitch), .zoom = camera.zoom, .target = camera.target };
    }

    pub fn apply(self: View, start: Camera, doc: *const core.document.Document, width: f32, height: f32) !Camera {
        var result = start;
        if (self.yaw) |yaw| {
            if (!std.math.isFinite(yaw) or @abs(yaw) > 360000) return error.InvalidYaw;
            result.yaw = std.math.degreesToRadians(yaw);
        }
        if (self.pitch) |pitch| {
            if (!std.math.isFinite(pitch) or @abs(pitch) > 90) return error.InvalidPitch;
            result.pitch = std.math.degreesToRadians(pitch);
        }
        if (self.fit) result.fit(doc, width, height);
        if (self.zoom) |zoom| {
            if (!std.math.isFinite(zoom) or zoom < 0.3 or zoom > 100) return error.InvalidZoom;
            result.zoom = zoom;
        }
        if (self.target) |target| {
            for (target) |v| if (!std.math.isFinite(v) or @abs(v) > 100000) return error.InvalidTarget;
            result.target = target;
        }
        return result;
    }
};
fn rgb(r: f32, g: f32, b: f32) u32 {
    const rr: u32 = @intFromFloat(std.math.clamp(r, 0, 1) * 255);
    const gg: u32 = @intFromFloat(std.math.clamp(g, 0, 1) * 255);
    const bb: u32 = @intFromFloat(std.math.clamp(b, 0, 1) * 255);
    return (rr << 16) | (gg << 8) | bb;
}
fn edge(a: V, b: V, x: f32, y: f32) f32 {
    return (x - a[0]) * (b[1] - a[1]) - (y - a[1]) * (b[0] - a[0]);
}
pub const SurfaceHit = struct { vertex: u32, position: V };
/// Intersect the orthographic camera ray with both sides of each triangle.
/// The largest depth wins, matching the viewport depth buffer.
fn hiddenVertex(doc: *const core.document.Document, mesh: core.surface.Mesh, vertex: usize) bool {
    if (mesh.mode == .fused) {
        var best: f32 = std.math.inf(f32);
        var hidden = false;
        for (doc.pointSlice()) |p| {
            const v = s.sub(mesh.positions[vertex], p.position);
            const distance = s.dot(v, v);
            if (distance < best) {
                best = distance;
                hidden = doc.hidden(p.id);
            }
        }
        return hidden;
    }
    var sources = std.mem.reverseIterator(mesh.sources);
    while (sources.next()) |source| if (source.first_vertex <= vertex) return doc.hidden(source.point);
    return false;
}
fn hasHidden(doc: *const core.document.Document) bool {
    const scene = &doc.anim.data.scene;
    for (scene.items[0..scene.count]) |g| if (g.hidden) return true;
    return false;
}
pub fn pickSurface(doc: *const core.document.Document, mesh: core.surface.Mesh, camera: Camera, x: f32, y: f32, w: f32, h: f32) ?SurfaceHit {
    const f = camera.factor(w, h);
    const origin = s.add(camera.target, s.add(s.scale(camera.right(), (x - w / 2) / f), s.scale(camera.up(), (h / 2 - y) / f)));
    const direction = camera.toward();
    var front = -std.math.inf(f32);
    var vertex: ?u32 = null;
    var i: usize = 0;
    const filtering = hasHidden(doc);
    while (i < mesh.indices.len) : (i += 3) {
        if (filtering and hiddenVertex(doc, mesh, mesh.indices[i])) continue;
        const a = mesh.positions[mesh.indices[i]];
        const ab = s.sub(mesh.positions[mesh.indices[i + 1]], a);
        const ac = s.sub(mesh.positions[mesh.indices[i + 2]], a);
        const p = s.cross(direction, ac);
        const det = s.dot(ab, p);
        if (@abs(det) < 1e-12) continue;
        const offset = s.sub(origin, a);
        const u = s.dot(offset, p) / det;
        if (u < 0 or u > 1) continue;
        const q = s.cross(offset, ab);
        const v = s.dot(direction, q) / det;
        if (v < 0 or u + v > 1) continue;
        const depth = s.dot(ac, q) / det;
        if (depth > front) {
            front = depth;
            vertex = mesh.indices[i];
        }
    }
    return .{ .vertex = vertex orelse return null, .position = s.add(origin, s.scale(direction, front)) };
}
pub fn surfacePoint(doc: core.document.Document, mesh: core.surface.Mesh, hit: SurfaceHit) ?u32 {
    if (mesh.mode == .fused) return core.generation.fusedSourcePoint(doc, hit.position);
    var it = std.mem.reverseIterator(mesh.sources);
    while (it.next()) |source| if (source.first_vertex <= hit.vertex) return source.point;
    return null;
}
pub const BranchHit = struct { index: usize, along: f32 };
/// Pick the drawn control segment in logical pixels, independent of mesh density.
/// At overlapping lines prefer the frontmost segment, then document order.
pub fn pickBranch(doc: core.document.Document, camera: Camera, x: f32, y: f32, w: f32, h: f32) ?BranchHit {
    var hit: ?BranchHit = null;
    var nearest: f32 = 10 * 10;
    var front = -std.math.inf(f32);
    for (doc.edgeSlice(), 0..) |e, index| {
        if (doc.hidden(e.a)) continue;
        const a = camera.project(doc.points[doc.index(e.a).?].position, w, h);
        const b = camera.project(doc.points[doc.index(e.b).?].position, w, h);
        const dx = b[0] - a[0];
        const dy = b[1] - a[1];
        const length2 = dx * dx + dy * dy;
        if (length2 < 1) continue;
        const t = std.math.clamp(((x - a[0]) * dx + (y - a[1]) * dy) / length2, 0, 1);
        const ex = x - (a[0] + t * dx);
        const ey = y - (a[1] + t * dy);
        const distance = ex * ex + ey * ey;
        const depth = a[2] + t * (b[2] - a[2]);
        if (distance >= 100) continue;
        if (hit == null or distance < nearest - 0.01 or (@abs(distance - nearest) <= 0.01 and depth > front)) {
            nearest = distance;
            front = depth;
            hit = .{ .index = index, .along = t };
        }
    }
    return hit;
}
pub const ResizeHandle = struct { axis: usize, sign: f32, anchor: V, screen: V };

pub fn resizeHandles(point: core.document.Point, camera: Camera, w: f32, h: f32) [6]?ResizeHandle {
    const center = camera.project(point.position, w, h);
    const size = point.size();
    var handles = [_]?ResizeHandle{null} ** 6;
    for ([_]usize{ 0, 2, 1 }, 0..) |axis, i| for ([_]f32{ -1, 1 }, 0..) |sign, j| {
        var world = point.position;
        world[axis] += size[axis] * 0.5 * sign;
        const anchor = camera.project(world, w, h);
        var screen = anchor;
        if (axis == 1) {
            if (@abs(@cos(camera.pitch)) < 0.01) continue;
            // World Y projects vertically. A short stem leaves room to grab even a flat point.
            screen[1] -= sign * 18;
        } else {
            const dx = anchor[0] - center[0];
            const dy = anchor[1] - center[1];
            if (dx * dx + dy * dy <= 400) continue;
        }
        handles[2 * i + j] = .{ .axis = axis, .sign = sign, .anchor = anchor, .screen = screen };
    };
    return handles;
}

pub fn pickResizeHandle(point: core.document.Point, camera: Camera, w: f32, h: f32, x: f64, y: f64) ?ResizeHandle {
    var hit: ?ResizeHandle = null;
    var nearest: f64 = 8 * 8;
    for (resizeHandles(point, camera, w, h)) |item| {
        const handle = item orelse continue;
        const dx = handle.screen[0] - x;
        const dy = handle.screen[1] - y;
        const distance = dx * dx + dy * dy;
        if (distance <= nearest) {
            nearest = distance;
            hit = handle;
        }
    }
    return hit;
}
// Regular meshes store ordered runs. Resolve visibility once per run
// instead of searching the entire source list for every triangle.
fn hiddenMask(a: std.mem.Allocator, doc: *const core.document.Document, mesh: s.Mesh) ![]bool {
    if (!hasHidden(doc)) return &.{};
    const hidden = try a.alloc(bool, mesh.positions.len);
    if (mesh.mode == .fused) {
        for (hidden, 0..) |*item, i| item.* = hiddenVertex(doc, mesh, i);
    } else {
        @memset(hidden, false);
        for (mesh.sources, 0..) |source, i| {
            const end = if (i + 1 < mesh.sources.len) mesh.sources[i + 1].first_vertex else hidden.len;
            @memset(hidden[source.first_vertex..end], doc.hidden(source.point));
        }
    }
    return hidden;
}

// Each worker owns whole rows (including the depth buffer) and visits
// triangles in mesh order. No locks or Cairo calls inside the rasterizer.
const Raster = struct {
    w: usize,
    h: usize,
    mesh: s.Mesh,
    projected: []const V,
    display_colors: []const V,
    toward: V,
    depth: []f32,
    pixels: []u32,
    hidden: []const bool,
    next_row: std.atomic.Value(usize) = .init(0),
    blocks: []const Bounds = &.{},
    const Bounds = struct { min: f32, max: f32 };
    const block_size = 3 * 32;
    const rows = 48;

    fn render(self: *Raster, a: std.mem.Allocator) !void {
        if (self.mesh.indices.len < 3 * 16000 or self.h <= rows) return self.triangles(0, self.mesh.indices.len, 0, @floatFromInt(self.h));
        const bounds = try a.alloc(Bounds, (self.mesh.indices.len + block_size - 1) / block_size);
        defer a.free(bounds);
        // Nearby triangles usually share a ring. Skip entire blocks above or
        // below a worker's strip, with memory proportional to mesh size.
        for (bounds, 0..) |*b, i| {
            b.* = .{ .min = std.math.inf(f32), .max = -std.math.inf(f32) };
            for (self.mesh.indices[i * block_size .. @min((i + 1) * block_size, self.mesh.indices.len)]) |id| {
                const y = self.projected[id][1];
                b.min = @min(b.min, y);
                b.max = @max(b.max, y);
            }
        }
        self.blocks = bounds;
        var threads: [5]std.Thread = undefined;
        var count: usize = 0;
        const workers = @min(threads.len + 1, std.Thread.getCpuCount() catch 1, (self.h + rows - 1) / rows);
        while (count + 1 < workers) : (count += 1) {
            threads[count] = std.Thread.spawn(.{}, work, .{self}) catch break;
        }
        self.work();
        for (threads[0..count]) |thread| thread.join();
    }

    fn work(self: *Raster) void {
        while (true) {
            const y = self.next_row.fetchAdd(rows, .monotonic);
            if (y >= self.h) return;
            const low: f32 = @floatFromInt(y);
            const high: f32 = @floatFromInt(@min(self.h, y + rows));
            for (self.blocks, 0..) |b, i| {
                if (b.max < low or b.min >= high) continue;
                self.triangles(i * block_size, @min((i + 1) * block_size, self.mesh.indices.len), low, high);
            }
        }
    }

    fn triangles(self: *const Raster, first: usize, end: usize, low: f32, high: f32) void {
        const mesh = self.mesh;
        const projected = self.projected;
        const display_colors = self.display_colors;
        const w = self.w;
        const wf: f32 = @floatFromInt(w);
        const depth = self.depth;
        const pixels = self.pixels;
        const toward = self.toward;
        const light = s.unit(.{ -0.5, 0.8, 0.7 });
        var j = first;
        while (j < end) : (j += 3) {
            if (self.hidden.len != 0 and self.hidden[mesh.indices[j]]) continue;
            const ids = mesh.indices[j..][0..3];
            const v0 = projected[ids[0]];
            const v1 = projected[ids[1]];
            const v2 = projected[ids[2]];
            const area = edge(v0, v1, v2[0], v2[1]);
            if (@abs(area) < 0.0001) continue;
            // Only sample centers inside the bounds can pass the edge tests.
            // Use half-open spans so offscreen and subpixel triangles can be empty.
            const x0: usize = @intFromFloat(std.math.clamp(@ceil(@min(v0[0], v1[0], v2[0]) - 0.5), 0, wf));
            const x1: usize = @intFromFloat(std.math.clamp(@floor(@max(v0[0], v1[0], v2[0]) + 0.5), 0, wf));
            if (x0 >= x1) continue;
            const y0: usize = @intFromFloat(std.math.clamp(@ceil(@min(v0[1], v1[1], v2[1]) - 0.5), low, high));
            const y1: usize = @intFromFloat(std.math.clamp(@floor(@max(v0[1], v1[1], v2[1]) + 0.5), low, high));
            if (y0 >= y1) continue;
            for (y0..y1) |y| for (x0..x1) |x| {
                const xf = @as(f32, @floatFromInt(x)) + 0.5;
                const yf = @as(f32, @floatFromInt(y)) + 0.5;
                const u = edge(v1, v2, xf, yf) / area;
                const v = edge(v2, v0, xf, yf) / area;
                const t = 1 - u - v;
                if (u < 0 or v < 0 or t < 0) continue;
                const z = u * v0[2] + v * v1[2] + t * v2[2];
                const k = y * w + x;
                if (z <= depth[k]) continue;
                depth[k] = z;
                const normal = s.unit(s.add(s.add(s.scale(mesh.normals[ids[0]], u), s.scale(mesh.normals[ids[1]], v)), s.scale(mesh.normals[ids[2]], t)));
                const diffuse = @max(0, s.dot(normal, light));
                const facing = 1 - @abs(s.dot(normal, toward));
                const rim = facing * facing * facing * 0.16;
                const shade = 0.35 + diffuse * 0.65;
                const tint = s.add(s.add(s.scale(display_colors[ids[0]], u), s.scale(display_colors[ids[1]], v)), s.scale(display_colors[ids[2]], t));
                pixels[k] = rgb(tint[0] * shade + rim, tint[1] * shade + rim, tint[2] * shade + rim);
            };
        }
    }
};

pub fn draw(a: std.mem.Allocator, cr: ?*c.cairo_t, width: i32, height: i32, doc: core.document.Document, mesh: core.surface.Mesh, camera: Camera, selected: ?u32, selected_branch: ?usize, guides: bool) !void {
    return drawWithSamples(a, cr, width, height, doc, mesh, camera, selected, selected_branch, guides, 2);
}
pub fn drawWithSamples(a: std.mem.Allocator, cr: ?*c.cairo_t, width: i32, height: i32, doc: core.document.Document, mesh: core.surface.Mesh, camera: Camera, selected: ?u32, selected_branch: ?usize, guides: bool, sample_axis: usize) !void {
    if (sample_axis != 1 and sample_axis != 2) return error.InvalidAntialiasing;
    const input_w: f32 = @floatFromInt(@max(1, width));
    const input_h: f32 = @floatFromInt(@max(1, height));
    const ratio = @min(1, @min(2000 / input_w, 1600 / input_h));
    const output_w: usize = @intFromFloat(@max(1, input_w * ratio));
    const output_h: usize = @intFromFloat(@max(1, input_h * ratio));
    const w = output_w * sample_axis;
    const h = output_h * sample_axis;
    c.cairo_save(cr);
    defer c.cairo_restore(cr);
    const wf: f32 = @floatFromInt(w);
    const hf: f32 = @floatFromInt(h);
    const pixels = try a.alloc(u32, w * h);
    defer a.free(pixels);
    const depth = try a.alloc(f32, w * h);
    defer a.free(depth);
    @memset(depth, -std.math.inf(f32));
    for (0..h) |y| {
        const t = @as(f32, @floatFromInt(y)) / hf;
        @memset(pixels[y * w ..][0..w], rgb(0.067 + t * 0.015, 0.085 + t * 0.018, 0.105 + t * 0.022));
    }
    // Ground grid is part of the camera, not model geometry.
    for (0..21) |i| {
        const offset = (@as(f32, @floatFromInt(i)) - 10) * 0.5;
        for (0..2) |axis| {
            const first = camera.project(if (axis == 0) .{ -5, -1.6, offset } else .{ offset, -1.6, -5 }, wf, hf);
            const last = camera.project(if (axis == 0) .{ 5, -1.6, offset } else .{ offset, -1.6, 5 }, wf, hf);
            const steps: usize = @intFromFloat(@min(4000, @max(@abs(last[0] - first[0]), @abs(last[1] - first[1])) + 1));
            for (0..steps) |j| {
                const t = @as(f32, @floatFromInt(j)) / @as(f32, @floatFromInt(steps));
                const x = first[0] + (last[0] - first[0]) * t;
                const y = first[1] + (last[1] - first[1]) * t;
                if (x < 0 or y < 0 or x >= wf or y >= hf) continue;
                const k = @as(usize, @intFromFloat(y)) * w + @as(usize, @intFromFloat(x));
                pixels[k] = if (i == 10) 0x334249 else 0x202b33;
                depth[k] = first[2] + (last[2] - first[2]) * t;
            }
        }
    }
    const projected = try a.alloc(V, mesh.positions.len);
    defer a.free(projected);
    const right = camera.right();
    const up = camera.up();
    const toward = s.cross(right, up);
    const factor = camera.factor(wf, hf);
    for (mesh.positions, projected) |p, *out| {
        const q = s.sub(p, camera.target);
        out.* = .{ wf * 0.5 + s.dot(q, right) * factor, hf * 0.5 - s.dot(q, up) * factor, s.dot(q, toward) };
    }
    const display_colors = try a.alloc(V, mesh.positions.len);
    defer a.free(display_colors);
    // Most regular vertices belong to long runs of one object color.
    if (mesh.colors.len == mesh.positions.len) {
        for (mesh.colors, display_colors, 0..) |tint, *out, i| {
            out.* = if (i != 0 and std.meta.eql(tint, mesh.colors[i - 1])) display_colors[i - 1] else .{ color.toSrgb(tint[0]), color.toSrgb(tint[1]), color.toSrgb(tint[2]) };
        }
    } else @memset(display_colors, color.default_srgb);
    const hidden = try hiddenMask(a, &doc, mesh);
    defer a.free(hidden);
    var raster = Raster{ .w = w, .h = h, .mesh = mesh, .projected = projected, .display_colors = display_colors, .toward = toward, .depth = depth, .pixels = pixels, .hidden = hidden };
    try raster.render(a);
    // Resolve independent depth/color samples into output pixels. Interior colors
    // remain sharp; only fractional edge coverage mixes surface and background.
    const resolved = if (sample_axis == 1) pixels else try a.alloc(u32, output_w * output_h);
    defer if (sample_axis != 1) a.free(resolved);
    if (sample_axis == 2) {
        for (0..output_h) |y| for (0..output_w) |x| {
            const k = 2 * (y * w + x);
            const samples = [4]u32{ pixels[k], pixels[k + 1], pixels[k + w], pixels[k + w + 1] };
            var rb: u32 = 0;
            var green: u32 = 0;
            for (samples) |value| {
                rb += value & 0xff00ff;
                green += value & 0xff00;
            }
            resolved[y * output_w + x] = (((rb + 0x020002) >> 2) & 0xff00ff) | (((green + 0x0200) >> 2) & 0xff00);
        };
    }
    const image = c.cairo_image_surface_create_for_data(@ptrCast(resolved.ptr), c.CAIRO_FORMAT_RGB24, @intCast(output_w), @intCast(output_h), @intCast(output_w * 4));
    defer c.cairo_surface_destroy(image);
    c.cairo_save(cr);
    c.cairo_scale(cr, input_w / @as(f32, @floatFromInt(output_w)), input_h / @as(f32, @floatFromInt(output_h)));
    c.cairo_set_source_surface(cr, image, 0, 0);
    c.cairo_paint(cr);
    c.cairo_restore(cr);
    const guide_w = input_w;
    const guide_h = input_h;
    if (guides) {
        // Composite all passive controls once. Coincident handles must not
        // build up opacity, and selection always draws over the skeleton.
        for ([_]bool{ false, true }) |active_pass| {
            if (!active_pass) c.cairo_push_group(cr);
            c.cairo_set_line_width(cr, 1.3);
            c.cairo_set_source_rgba(cr, 0.72, 0.84, 0.86, 0.6);
            for (doc.edgeSlice(), 0..) |e, index| {
                if ((selected_branch == index) != active_pass or doc.hidden(e.a)) continue;
                if (selected_branch == index) {
                    c.cairo_set_source_rgba(cr, 0.5, 1, 0.75, 0.95);
                } else if (e.negative) {
                    const tint = doc.points[doc.index(e.a).?].color;
                    c.cairo_set_source_rgba(cr, tint[0], tint[1], tint[2], 0.9);
                } else c.cairo_set_source_rgba(cr, 0.72, 0.84, 0.86, 0.6);
                c.cairo_set_line_width(cr, if (selected_branch == index) 2.8 else 1.3);
                const p = camera.project(doc.points[doc.index(e.a).?].position, guide_w, guide_h);
                const q = camera.project(doc.points[doc.index(e.b).?].position, guide_w, guide_h);
                c.cairo_move_to(cr, p[0], p[1]);
                c.cairo_line_to(cr, q[0], q[1]);
                c.cairo_stroke(cr);
            }
            for (doc.pointSlice()) |p| {
                if ((selected == p.id) != active_pass or doc.hidden(p.id)) continue;
                const q = camera.project(p.position, guide_w, guide_h);
                const active = selected == p.id;
                c.cairo_arc(cr, q[0], q[1], if (active) 6 else 3.2, 0, 2 * std.math.pi);
                if (p.negative) c.cairo_set_source_rgb(cr, 1, 0.3, 0.4) else if (active) c.cairo_set_source_rgb(cr, 0.5, 0.98, 0.78) else c.cairo_set_source_rgb(cr, 0.13, 0.2, 0.23);
                c.cairo_fill_preserve(cr);
                c.cairo_set_source_rgb(cr, 0.75, 0.9, 0.87);
                c.cairo_set_line_width(cr, 1.2);
                c.cairo_stroke(cr);
                if (active or p.negative) {
                    const size = p.size();
                    c.cairo_set_source_rgba(cr, if (p.negative) p.color[0] else 0.5, if (p.negative) p.color[1] else 0.98, if (p.negative) p.color[2] else 0.78, 0.65);
                    for ([_][2]usize{ .{ 0, 1 }, .{ 0, 2 }, .{ 1, 2 } }) |axes| {
                        for (0..49) |step| {
                            const angle = 2 * std.math.pi * @as(f32, @floatFromInt(step)) / 48;
                            var world = p.position;
                            world[axes[0]] += @cos(angle) * size[axes[0]] / 2;
                            world[axes[1]] += @sin(angle) * size[axes[1]] / 2;
                            const guide_point = camera.project(world, guide_w, guide_h);
                            if (step == 0) c.cairo_move_to(cr, guide_point[0], guide_point[1]) else c.cairo_line_to(cr, guide_point[0], guide_point[1]);
                        }
                        c.cairo_stroke(cr);
                    }
                }
            }
            if (!active_pass) {
                c.cairo_pop_group_to_source(cr);
                c.cairo_paint_with_alpha(cr, 0.36);
            }
        }
        if (selected) |id| if (!doc.hidden(id)) if (doc.index(id)) |i| {
            for (resizeHandles(doc.points[i], camera, guide_w, guide_h)) |item| {
                const handle = item orelse continue;
                const x = handle.screen[0];
                const y = handle.screen[1];
                if (handle.axis == 1) {
                    c.cairo_set_source_rgb(cr, 0.85, 0.71, 1);
                    c.cairo_move_to(cr, handle.anchor[0], handle.anchor[1]);
                    c.cairo_line_to(cr, x, y);
                    c.cairo_stroke(cr);
                    c.cairo_move_to(cr, x, y - 6);
                    c.cairo_line_to(cr, x + 6, y);
                    c.cairo_line_to(cr, x, y + 6);
                    c.cairo_line_to(cr, x - 6, y);
                    c.cairo_close_path(cr);
                } else {
                    if (handle.axis == 0) c.cairo_set_source_rgb(cr, 0.5, 0.98, 0.78) else c.cairo_set_source_rgb(cr, 0.4, 0.75, 1);
                    c.cairo_rectangle(cr, x - 4, y - 4, 8, 8);
                }
                c.cairo_fill_preserve(cr);
                c.cairo_set_source_rgb(cr, 0.12, 0.15, 0.20);
                c.cairo_stroke(cr);
            }
        };
    }
}
fn belongsToGroup(doc: *const core.document.Document, point_index: usize, id: u32) bool {
    const scene = &doc.anim.data.scene;
    var parent = scene.links[point_index].parent;
    while (parent) |group| {
        if (group == id) return true;
        parent = (scene.get(group) orelse return false).link.parent;
    }
    return false;
}

pub fn highlightSelection(allocator: std.mem.Allocator, cr: ?*c.cairo_t, doc: *const core.document.Document, camera: Camera, group: ?u32, object: ?u32, w: f32, h: f32) void {
    if (group == null and object == null) return;
    const marked = allocator.alloc(bool, doc.point_count) catch return;
    defer allocator.free(marked);
    if (group) |id| {
        for (marked, 0..) |*mark, index| mark.* = belongsToGroup(doc, index, id);
    } else {
        const roots = doc.objectRoots(allocator) catch return;
        defer allocator.free(roots);
        for (marked, roots) |*mark, root| mark.* = root == object.?;
    }
    c.cairo_save(cr);
    defer c.cairo_restore(cr);
    c.cairo_set_line_width(cr, 2);
    c.cairo_set_source_rgba(cr, 0.5, 1, 0.75, 0.95);
    for (doc.edgeSlice()) |branch| {
        const index = doc.index(branch.a).?;
        if (!marked[index] or doc.hidden(branch.a)) continue;
        const a = camera.project(doc.points[index].position, w, h);
        const b = camera.project(doc.points[doc.index(branch.b).?].position, w, h);
        c.cairo_move_to(cr, a[0], a[1]);
        c.cairo_line_to(cr, b[0], b[1]);
    }
    c.cairo_stroke(cr);
    for (doc.pointSlice(), 0..) |point, index| {
        if (!marked[index] or doc.hidden(point.id)) continue;
        const center = camera.project(point.position, w, h);
        c.cairo_arc(cr, center[0], center[1], 4.5, 0, 2 * std.math.pi);
        c.cairo_stroke(cr);
    }
}

pub fn png(a: std.mem.Allocator, path: [*:0]const u8, doc: core.document.Document, mesh: core.surface.Mesh) !void {
    return pngWithSamples(a, path, doc, mesh, 2);
}
pub fn pngWithSamples(a: std.mem.Allocator, path: [*:0]const u8, doc: core.document.Document, mesh: core.surface.Mesh, sample_axis: usize) !void {
    return writePreview(a, .{ .file = path }, doc, mesh, .{}, 4, true, sample_axis);
}

pub const Preview = struct {
    camera: View = .{},
    view: View = .{},
    guides: bool = false,
    frame: ?f64 = null,
};

pub fn preview(a: std.mem.Allocator, target: PngTarget, doc: *const core.document.Document, mesh: core.surface.Mesh, options: Preview) !void {
    var shown = doc.*;
    var surface = mesh;
    var player = core.playback.Player.init(a);
    defer player.deinit();
    var points: ?[]core.document.Point = null;
    defer if (points) |slice| a.free(slice);
    if (options.frame) |frame| {
        if (!std.math.isFinite(frame) or frame < 1 or frame > std.math.maxInt(u32)) return error.InvalidFrame;
        if (try player.poseFrame(doc, &mesh, 1, 1, frame)) |pose| {
            surface.positions = pose.positions;
            surface.normals = pose.normals;
            points = try a.dupe(core.document.Point, doc.pointSlice());
            shown.points = points.?;
            for (shown.points, pose.controls) |*point, position| point.position = position;
        }
    }
    const base = try options.camera.apply(.{}, &shown, 1200, 900);
    const camera = try options.view.apply(base, &shown, 1200, 900);
    try writePreview(a, target, shown, surface, camera, null, options.guides, 2);
}

pub const PngTarget = union(enum) { file: [*:0]const u8, memory: *std.Io.Writer };

fn writeChunk(context: ?*anyopaque, bytes: [*c]const u8, len: c_uint) callconv(.c) c_int {
    const writer: *std.Io.Writer = @ptrCast(@alignCast(context.?));
    writer.writeAll(bytes[0..len]) catch return c.CAIRO_STATUS_WRITE_ERROR;
    return c.CAIRO_STATUS_SUCCESS;
}

fn writePreview(a: std.mem.Allocator, target: PngTarget, doc: core.document.Document, mesh: core.surface.Mesh, camera: Camera, selected: ?u32, guides: bool, sample_axis: usize) !void {
    const image = c.cairo_image_surface_create(c.CAIRO_FORMAT_RGB24, 1200, 900);
    defer c.cairo_surface_destroy(image);
    const cr = c.cairo_create(image);
    defer c.cairo_destroy(cr);
    try drawWithSamples(a, cr, 1200, 900, doc, mesh, camera, selected, null, guides, sample_axis);
    const status = switch (target) {
        .file => |path| c.cairo_surface_write_to_png(image, path),
        .memory => |writer| c.cairo_surface_write_to_png_stream(image, &writeChunk, writer),
    };
    if (status != c.CAIRO_STATUS_SUCCESS) return error.ImageWriteFailed;
}

test "view overrides preserve framing, support overhead views and reject invalid inputs" {
    const doc = core.document.Document.figure();
    defer doc.deinit();
    const start = Camera{ .target = .{ 1, 0, 0 }, .zoom = 0.6 };
    const top = try (View{ .yaw = 0, .pitch = 90 }).apply(start, &doc, 800, 600);
    try std.testing.expectEqual(start.target, top.target);
    try std.testing.expectEqual(start.zoom, top.zoom);
    try std.testing.expectApproxEqAbs(@as(f32, 1), top.toward()[1], 1e-5);
    const front = try (View{ .fit = true, .yaw = 0, .pitch = 0 }).apply(top, &doc, 800, 600);
    for (doc.pointSlice()) |point| {
        const q = front.project(point.position, 800, 600);
        try std.testing.expect(q[0] >= 0 and q[0] <= 800 and q[1] >= 0 and q[1] <= 600);
    }
    try std.testing.expectError(error.InvalidZoom, (View{ .zoom = 0 }).apply(start, &doc, 800, 600));
    try std.testing.expectError(error.InvalidPitch, (View{ .pitch = 91 }).apply(start, &doc, 800, 600));
    try std.testing.expectError(error.InvalidTarget, (View{ .target = .{ std.math.nan(f32), 0, 0 } }).apply(start, &doc, 800, 600));
}

test "parallel bands agree with a single pass across boundaries, including equal depths" {
    const a = std.testing.allocator;
    const width = 9;
    const height = 103;
    var positions = [_]V{ .{ -2, 0, 0 }, .{ 9, 103, 0 }, .{ 8, 4, 0 }, .{ 0, 48, 0 }, .{ 3, 100, 0 }, .{ 4, 47, 0 } };
    var normals = [_]V{.{ 0, 0, 1 }} ** 6;
    const tints = [_]V{ .{ 1, 0, 0 }, .{ 1, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 1, 0 }, .{ 0, 1, 0 } };
    const indices = try a.alloc(u32, 3 * 16001);
    defer a.free(indices);
    for (indices, 0..) |*index, i| index.* = @intCast(i % 6);
    var pixels = [_]u32{0} ** (width * height);
    var depths = [_]f32{-1} ** (width * height);
    var raster = Raster{ .mesh = .{ .positions = &positions, .normals = &normals, .indices = indices }, .w = width, .h = height, .projected = &positions, .display_colors = &tints, .toward = .{ 0, 0, 1 }, .pixels = &pixels, .depth = &depths, .hidden = &.{} };
    raster.triangles(0, indices.len, 0, height);
    const expected = pixels;
    @memset(&pixels, 0);
    @memset(&depths, -1);
    try raster.render(a);
    try std.testing.expectEqualSlices(u32, &expected, &pixels);
}
