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
    for (mesh.positions, projected) |p, *out| out.* = camera.project(p, wf, hf);
    const display_colors = try a.alloc(V, mesh.positions.len);
    defer a.free(display_colors);
    for (display_colors, 0..) |*rgb_color, i| {
        rgb_color.* = if (mesh.colors.len == mesh.positions.len) .{ color.toSrgb(mesh.colors[i][0]), color.toSrgb(mesh.colors[i][1]), color.toSrgb(mesh.colors[i][2]) } else color.default_srgb;
    }
    const light = s.unit(.{ -0.5, 0.8, 0.7 });
    var j: usize = 0;
    const filtering = hasHidden(&doc);
    while (j < mesh.indices.len) : (j += 3) {
        if (filtering and hiddenVertex(&doc, mesh, mesh.indices[j])) continue;
        const ids = mesh.indices[j..][0..3];
        const v0 = projected[ids[0]];
        const v1 = projected[ids[1]];
        const v2 = projected[ids[2]];
        const area = edge(v0, v1, v2[0], v2[1]);
        if (@abs(area) < 0.0001) continue;
        const x0: usize = @intFromFloat(std.math.clamp(@floor(@min(v0[0], @min(v1[0], v2[0]))), 0, wf - 1));
        const x1: usize = @intFromFloat(std.math.clamp(@ceil(@max(v0[0], @max(v1[0], v2[0]))), 0, wf - 1));
        const y0: usize = @intFromFloat(std.math.clamp(@floor(@min(v0[1], @min(v1[1], v2[1]))), 0, hf - 1));
        const y1: usize = @intFromFloat(std.math.clamp(@ceil(@max(v0[1], @max(v1[1], v2[1]))), 0, hf - 1));
        for (y0..y1 + 1) |y| for (x0..x1 + 1) |x| {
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
            const rim = std.math.pow(f32, 1 - @abs(s.dot(normal, camera.toward())), 3) * 0.16;
            const shade = 0.35 + diffuse * 0.65;
            const tint = s.add(s.add(s.scale(display_colors[ids[0]], u), s.scale(display_colors[ids[1]], v)), s.scale(display_colors[ids[2]], t));
            pixels[k] = rgb(tint[0] * shade + rim, tint[1] * shade + rim, tint[2] * shade + rim);
        };
    }
    // Resolve independent depth/color samples into output pixels. Interior colors
    // remain sharp; only fractional edge coverage mixes surface and background.
    const resolved = try a.alloc(u32, output_w * output_h);
    defer a.free(resolved);
    for (0..output_h) |y| for (0..output_w) |x| {
        var red: u32 = 0;
        var green: u32 = 0;
        var blue: u32 = 0;
        for (0..sample_axis) |dy| for (0..sample_axis) |dx| {
            const value = pixels[(y * sample_axis + dy) * w + x * sample_axis + dx];
            red += (value >> 16) & 255;
            green += (value >> 8) & 255;
            blue += value & 255;
        };
        const count: u32 = @intCast(sample_axis * sample_axis);
        resolved[y * output_w + x] = (((red + count / 2) / count) << 16) | (((green + count / 2) / count) << 8) | ((blue + count / 2) / count);
    };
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
        c.cairo_set_line_width(cr, 1.3);
        c.cairo_set_source_rgba(cr, 0.72, 0.84, 0.86, 0.6);
        for (doc.edgeSlice(), 0..) |e, index| {
            if (doc.hidden(e.a)) continue;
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
            if (doc.hidden(p.id)) continue;
            const q = camera.project(p.position, guide_w, guide_h);
            const active = selected == p.id;
            c.cairo_arc(cr, q[0], q[1], if (active) 6 else 3.8, 0, 2 * std.math.pi);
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
pub fn png(a: std.mem.Allocator, path: [*:0]const u8, doc: core.document.Document, mesh: core.surface.Mesh) !void {
    return pngWithSamples(a, path, doc, mesh, 2);
}
pub fn pngWithSamples(a: std.mem.Allocator, path: [*:0]const u8, doc: core.document.Document, mesh: core.surface.Mesh, sample_axis: usize) !void {
    const image = c.cairo_image_surface_create(c.CAIRO_FORMAT_RGB24, 1200, 900);
    defer c.cairo_surface_destroy(image);
    const cr = c.cairo_create(image);
    defer c.cairo_destroy(cr);
    try drawWithSamples(a, cr, 1200, 900, doc, mesh, .{}, 4, null, true, sample_axis);
    if (c.cairo_surface_write_to_png(image, path) != c.CAIRO_STATUS_SUCCESS) return error.ImageWriteFailed;
}
