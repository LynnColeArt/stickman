//! Implicit solids and shared-edge marching tetrahedra.
const std = @import("std");
const d = @import("document.zig");
const s = @import("surface.zig");
const Request = @import("generation_types.zig").Request;
const V = s.V;
const colors = @import("color.zig");
// Inverse of the branch's width/depth stretch. Its axes are perpendicular
// to the branch, so it leaves the centerline itself fixed.
const CrossScale = struct {
    x: V,
    z: V,
    x_adjust: f32,
    z_adjust: f32,
    max_scale: f32,

    fn apply(self: CrossScale, v: V) V {
        return s.add(v, s.add(s.scale(self.x, s.dot(v, self.x) * self.x_adjust), s.scale(self.z, s.dot(v, self.z) * self.z_adjust)));
    }
};
fn divide(v: V, radii: V) V {
    return .{ v[0] / radii[0], v[1] / radii[1], v[2] / radii[2] };
}
fn ellipsoidDistance(v: V, gradient: V, minimum: f32) f32 {
    const k0 = @sqrt(s.dot(v, v));
    const k1 = @sqrt(s.dot(gradient, gradient));
    return if (k1 > 0.0000001) k0 * (k0 - 1) / k1 else -minimum;
}
const Primitive = struct {
    center: V,
    radii: V,
    negative: bool,
    cap_inset: f32 = 0,
    end: ?V = null,
    end_radii: V = .{ 0, 0, 0 },
    cross_scale: ?CrossScale = null,
    round_branch: bool = false,
    inv_length2: f32 = 0,
    tint: colors.RGBA,
    end_tint: colors.RGBA = .{ 0, 0, 0, 1 },
    blend: f32,
    end_blend: f32 = 0,
    fallback_blend: f32 = 0,
    branch_blend: ?f32 = null,
    start_local: bool = false,
    end_local: bool = false,
    fn blendAt(self: Primitive, p: V) f32 {
        if (self.branch_blend) |blend| return blend;
        const end = self.end orelse return self.blend;
        if (!self.start_local and !self.end_local) return self.fallback_blend;
        const edge = s.sub(end, self.center);
        const length = @sqrt(s.dot(edge, edge));
        const along = std.math.clamp(s.dot(s.sub(p, self.center), edge) / length, 0, length);
        var result = self.fallback_blend;
        if (self.start_local) {
            const reach = @min(length * 0.5, 2 * @max(@max(self.radii[0], self.radii[1]), @max(self.radii[2], self.blend)));
            const h = std.math.clamp(1 - along / @max(reach, 0.000001), 0, 1);
            result += (self.blend - self.fallback_blend) * h * h * (3 - 2 * h);
        }
        if (self.end_local) {
            const reach = @min(length * 0.5, 2 * @max(@max(self.end_radii[0], self.end_radii[1]), @max(self.end_radii[2], self.end_blend)));
            const h = std.math.clamp(1 - (length - along) / @max(reach, 0.000001), 0, 1);
            result += (self.end_blend - self.fallback_blend) * h * h * (3 - 2 * h);
        }
        return std.math.clamp(result, 0, 0.5);
    }
    fn distance(self: Primitive, p: V) f32 {
        const local = s.sub(p, self.center);
        const end = self.end orelse {
            const v = divide(local, self.radii);
            return ellipsoidDistance(v, divide(v, self.radii), @min(self.radii[0], self.radii[1], self.radii[2])) + self.cap_inset;
        };
        const edge = s.sub(end, self.center);
        const t = std.math.clamp(s.dot(local, edge) * self.inv_length2, 0, 1);
        // Monotone interpolation with zero slope at both authored profiles.
        const h = t * t * (3 - 2 * t);
        if (self.round_branch) {
            const radial = s.sub(local, s.scale(edge, t));
            return @sqrt(s.dot(radial, radial)) - std.math.lerp(self.radii[0], self.end_radii[0], h);
        }
        const radii = s.add(s.scale(self.radii, 1 - h), s.scale(self.end_radii, h));
        // Project in the ellipsoid's unit-sphere coordinates. A constant
        // profile is then the exact sweep of that ellipsoid along the edge,
        // including its tangent caps, for every branch orientation.
        const offset = if (self.cross_scale) |cs| cs.apply(local) else local;
        const v = divide(offset, radii);
        const direction = divide(edge, radii);
        const along = std.math.clamp(s.dot(v, direction) / s.dot(direction, direction), 0, 1);
        const radial = s.sub(v, s.scale(direction, along));
        const gradient = divide(radial, radii);
        return ellipsoidDistance(radial, if (self.cross_scale) |cs| cs.apply(gradient) else gradient, @min(radii[0], radii[1], radii[2]));
    }
};
const Field = struct {
    primitives: []Primitive,
    count: usize = 0,
    blend: f32,
    has_overrides: bool = false,
    fn deinit(self: *const Field) void {
        @import("storage.zig").allocator.free(self.primitives);
    }

    fn init(doc: d.Document) !Field {
        const heap = @import("storage.zig").allocator;
        const degree = try heap.alloc(usize, doc.point_count);
        defer heap.free(degree);
        @memset(degree, 0);
        var out: Field = .{ .blend = doc.generation.blend, .primitives = try heap.alloc(Primitive, doc.point_count + doc.edge_count) };
        for (doc.pointSlice()) |p| {
            out.primitives[out.count] = .{ .center = p.position, .radii = s.scale(p.size(), 0.5), .negative = p.negative, .tint = colors.linear(p.color), .blend = p.blend orelse doc.generation.blend };
            out.has_overrides = out.has_overrides or p.blend != null;
            out.count += 1;
        }
        for (doc.edgeSlice()) |e| {
            const a = doc.index(e.a).?;
            const b = doc.index(e.b).?;
            const p = doc.points[a];
            const q = doc.points[b];
            for ([_]usize{ a, b }) |i| {
                degree[i] += 1;
                const point = &out.primitives[i];
                // An unscaled branch already supplies its leaf's outer cap.
                // Avoid adding the same cap twice in the smooth union. A
                // narrower branch exposes part of the point, which still blends.
                if (degree[i] == 1 and !point.negative and !e.negative) {
                    const shrink = 1 - @min(1, e.width_scale, e.depth_scale);
                    const uncovered = shrink * @max(point.radii[0], point.radii[1], point.radii[2]);
                    point.cap_inset = @max(0, doc.generation.blend - uncovered);
                } else point.cap_inset = 0;
            }
            const edge = s.sub(q.position, p.position);
            const cs: ?CrossScale = if (e.width_scale != 1 or e.depth_scale != 1) block: {
                const axis = s.unit(edge);
                const horizontal = s.cross(axis, .{ 0, 1, 0 });
                const x: V = if (s.dot(horizontal, horizontal) > 0.00000001) s.unit(horizontal) else s.unit(s.cross(axis, .{ 0, 0, 1 }));
                break :block .{ .x = x, .z = s.cross(x, axis), .x_adjust = 1 / e.width_scale - 1, .z_adjust = 1 / e.depth_scale - 1, .max_scale = @max(1, e.width_scale, e.depth_scale) };
            } else null;
            const pr = s.scale(p.size(), 0.5);
            const qr = s.scale(q.size(), 0.5);
            out.primitives[out.count] = .{
                .center = p.position,
                .radii = pr,
                .negative = e.negative,
                .end = q.position,
                .end_radii = qr,
                .cross_scale = cs,
                .round_branch = cs == null and pr[0] == pr[1] and pr[0] == pr[2] and qr[0] == qr[1] and qr[0] == qr[2],
                .inv_length2 = 1 / s.dot(edge, edge),
                .tint = colors.linear(p.color),
                .end_tint = colors.linear(q.color),
                .blend = p.blend orelse doc.generation.blend,
                .end_blend = q.blend orelse doc.generation.blend,
                .fallback_blend = doc.generation.blend,
                .branch_blend = e.blend,
                .start_local = p.blend != null,
                .end_local = q.blend != null,
            };
            out.has_overrides = out.has_overrides or e.blend != null;
            out.count += 1;
        }
        return out;
    }
    fn smoothMin(a: f32, b: f32, k: f32) f32 {
        if (k == 0 or !std.math.isFinite(a)) return @min(a, b);
        const h = @max(k - @abs(a - b), 0) / k;
        return @min(a, b) - h * h * k * 0.25;
    }
    const Combination = struct { distance: f32, blend: f32, weight: f32 };
    fn combine(a: f32, ka: f32, b: f32, kb: f32) Combination {
        if (!std.math.isFinite(a)) return .{ .distance = b, .blend = kb, .weight = 1 };
        // Carry the nearest primitive's setting outside the joint; interpolate
        // within its finite support so a distant override cannot tint every join.
        const support = @max(ka, kb);
        const proximity = if (support == 0) @as(f32, if (b < a) 1 else 0) else std.math.clamp(0.5 + 0.5 * (a - b) / support, 0, 1);
        const k = if (ka == kb) ka else ka + (kb - ka) * proximity;
        const weight = if (k == 0) @as(f32, if (b < a) 1 else 0) else std.math.clamp(0.5 + 0.5 * (a - b) / k, 0, 1);
        return .{ .distance = smoothMin(a, b, k), .blend = if (ka == kb) ka else ka + (kb - ka) * weight, .weight = weight };
    }
    fn sampleColor(self: *const Field, p: V) colors.RGBA {
        var best = std.math.inf(f32);
        var tint = colors.linear(colors.default_srgb);
        var active_blend = self.blend;
        for (self.primitives[0..self.count]) |primitive| {
            if (primitive.negative) continue;
            const value = primitive.distance(p);
            const incoming = if (primitive.end) |end| block: {
                const edge = s.sub(end, primitive.center);
                const t = std.math.clamp(s.dot(s.sub(p, primitive.center), edge) / s.dot(edge, edge), 0, 1);
                break :block colors.mix(primitive.tint, primitive.end_tint, t);
            } else primitive.tint;
            if (self.has_overrides) {
                const combination = combine(best, active_blend, value, primitive.blendAt(p));
                tint = colors.mix(tint, incoming, combination.weight);
                best = combination.distance;
                active_blend = combination.blend;
                continue;
            }
            const weight = if (!std.math.isFinite(best)) 1 else if (self.blend == 0) @as(f32, if (value < best) 1 else 0) else std.math.clamp(0.5 + 0.5 * (best - value) / self.blend, 0, 1);
            tint = colors.mix(tint, incoming, weight);
            best = smoothMin(best, value, self.blend);
        }
        return tint;
    }
    pub fn sample(self: *const Field, p: V) f32 {
        if (self.has_overrides) {
            var positive = std.math.inf(f32);
            var negative = std.math.inf(f32);
            var positive_blend = self.blend;
            var negative_blend = self.blend;
            for (self.primitives[0..self.count]) |primitive| {
                const value = primitive.distance(p);
                const blend = primitive.blendAt(p);
                if (primitive.negative) {
                    const combination = combine(negative, negative_blend, value, blend);
                    negative = combination.distance;
                    negative_blend = combination.blend;
                } else {
                    const combination = combine(positive, positive_blend, value, blend);
                    positive = combination.distance;
                    positive_blend = combination.blend;
                }
            }
            // A cutter owns its rim radius; body settings only affect body unions.
            return -smoothMin(-positive, negative, negative_blend);
        }
        var positive = std.math.inf(f32);
        var negative = std.math.inf(f32);
        for (self.primitives[0..self.count]) |primitive| {
            const value = primitive.distance(p);
            if (primitive.negative) negative = smoothMin(negative, value, self.blend) else positive = smoothMin(positive, value, self.blend);
        }
        // A smooth intersection rounds the lip where a cut meets positive material.
        // Zero blend retains the exact sharp difference.
        return -smoothMin(-positive, negative, self.blend);
    }
};
// On a blended surface, pick the positive point or sweep closest to the
// visible hit in the same field used to generate the mesh. A cut face
// belongs to its remaining solid. Cutters can be grabbed by their guides.
pub fn sourcePoint(doc: d.Document, position: V) ?u32 {
    const field = Field.init(doc) catch return null;
    defer field.deinit();
    var nearest = std.math.inf(f32);
    var point: ?u32 = null;
    for (field.primitives[0..field.count], 0..) |primitive, i| {
        if (primitive.negative) continue;
        const distance = primitive.distance(position);
        if (distance < nearest) {
            nearest = distance;
            point = if (i < doc.point_count) doc.points[i].id else doc.edges[i - doc.point_count].a;
        }
    }
    return point;
}
const Builder = struct {
    a: std.mem.Allocator,
    request: Request,
    p: std.ArrayList(V) = .empty,
    n: std.ArrayList(V) = .empty,
    ids: std.ArrayList(u32) = .empty,
    cache: std.AutoHashMap(u64, u32),
    values: []const f32,
    field: *const Field,
    evaluations: usize,
    low: V,
    cell: f32,
    nx: usize,
    ny: usize,
    fn point(self: *const Builder, id: u32) V {
        const i: usize = id;
        const x = i % self.nx;
        const y = (i / self.nx) % self.ny;
        const z = i / (self.nx * self.ny);
        return s.add(self.low, .{ @as(f32, @floatFromInt(x)) * self.cell, @as(f32, @floatFromInt(y)) * self.cell, @as(f32, @floatFromInt(z)) * self.cell });
    }
    fn crossing(self: *Builder, a: u32, b: u32) !u32 {
        const first = @min(a, b);
        const second = @max(a, b);
        const va = self.values[first];
        const vb = self.values[second];
        const edge_key = (@as(u64, first) << 32) | second;
        if (self.cache.get(edge_key)) |id| return id;
        const origin = self.point(first);
        const delta = s.sub(self.point(second), origin);
        // Refine the true zero crossing rather than interpolating a hard CSG crease.
        var low: f32 = 0;
        var high: f32 = 1;
        var f_low = va;
        var f_high = vb;
        for (0..6) |_| {
            self.evaluations += self.field.count;
            if (self.evaluations > self.request.limits.max_field_evaluations) return error.WorkBudgetExceeded;
            const middle = (low + high) * 0.5;
            const value = self.field.sample(s.add(origin, s.scale(delta, middle)));
            if (@abs(value) < 1e-8) {
                low = middle;
                high = middle;
                break;
            }
            if ((value < 0) == (f_low < 0)) {
                low = middle;
                f_low = value;
            } else {
                high = middle;
                f_high = value;
            }
        }
        var t = if (low == high) low else low + (high - low) * f_low / (f_low - f_high);
        t = std.math.clamp(t, 0, 1);
        const snapped: ?u32 = if (t < 0.00001) first else if (t > 0.99999) second else null;
        const key = if (snapped) |id| (@as(u64, id) << 32) | id else edge_key;
        if (self.cache.get(key)) |id| {
            try self.cache.put(edge_key, id);
            return id;
        }
        if (snapped) |id| t = if (id == first) 0 else 1;
        const p = s.add(origin, s.scale(delta, t));
        const id: u32 = @intCast(self.p.items.len);
        try self.p.append(self.a, p);
        try self.n.append(self.a, .{ 0, 0, 0 });
        try self.cache.put(key, id);
        if (key != edge_key) try self.cache.put(edge_key, id);
        return id;
    }
    fn triangle(self: *Builder, a: u32, b: u32, c: u32, outward: V) !void {
        if (self.ids.items.len / 3 >= self.request.limits.max_triangles) return error.MeshBudgetExceeded;
        if (a == b or b == c or c == a) return;
        const normal = s.cross(s.sub(self.p.items[b], self.p.items[a]), s.sub(self.p.items[c], self.p.items[a]));
        if (s.dot(normal, normal) == 0) return;
        const flip = s.dot(normal, outward) < 0;
        try self.ids.appendSlice(self.a, if (flip) &.{ a, c, b } else &.{ a, b, c });
        const n = if (flip) s.scale(normal, -1) else normal;
        for ([_]u32{ a, b, c }) |id| self.n.items[id] = s.add(self.n.items[id], n);
    }
    fn tetra(self: *Builder, vertices: [4]u32) !void {
        var inside: [4]u32 = undefined;
        var outside: [4]u32 = undefined;
        var ni: usize = 0;
        var no: usize = 0;
        for (vertices) |id| {
            if (self.values[id] < 0) {
                inside[ni] = id;
                ni += 1;
            } else {
                outside[no] = id;
                no += 1;
            }
        }
        if (ni == 0 or ni == 4) return;
        var center_in: V = .{ 0, 0, 0 };
        var center_out: V = .{ 0, 0, 0 };
        for (inside[0..ni]) |id| center_in = s.add(center_in, self.point(id));
        for (outside[0..no]) |id| center_out = s.add(center_out, self.point(id));
        const outward = s.sub(s.scale(center_out, 1 / @as(f32, @floatFromInt(no))), s.scale(center_in, 1 / @as(f32, @floatFromInt(ni))));
        if (ni == 1) {
            try self.triangle(try self.crossing(inside[0], outside[0]), try self.crossing(inside[0], outside[1]), try self.crossing(inside[0], outside[2]), outward);
        } else if (ni == 3) {
            try self.triangle(try self.crossing(outside[0], inside[0]), try self.crossing(outside[0], inside[1]), try self.crossing(outside[0], inside[2]), outward);
        } else {
            const a = try self.crossing(inside[0], outside[0]);
            const b = try self.crossing(inside[0], outside[1]);
            const c = try self.crossing(inside[1], outside[0]);
            const dd = try self.crossing(inside[1], outside[1]);
            try self.triangle(a, b, c, outward);
            try self.triangle(b, dd, c, outward);
        }
    }
};
pub fn generate(a: std.mem.Allocator, request: Request) !s.Mesh {
    const doc = request.document;
    const field = try Field.init(doc);
    defer field.deinit();
    const cell = doc.generation.cell_size;
    var low: V = .{ std.math.inf(f32), std.math.inf(f32), std.math.inf(f32) };
    var high: V = .{ -std.math.inf(f32), -std.math.inf(f32), -std.math.inf(f32) };
    var positive_count: usize = 0;
    var extra_padding: f32 = 0;
    for (field.primitives[0..field.count]) |p| if (!p.negative) {
        positive_count += 1;
        extra_padding += @max(0, (p.branch_blend orelse @max(p.blend, if (p.end != null) p.end_blend else p.blend)) - doc.generation.blend) * 0.25;
        // Conservative radius bounds also cover oriented edge profiles and caps.
        const extent = @max(p.radii[0], p.radii[1], p.radii[2], p.end_radii[0], p.end_radii[1], p.end_radii[2]) * (if (p.cross_scale) |cs| cs.max_scale else @as(f32, 1));
        for (0..3) |k| {
            low[k] = @min(low[k], p.center[k] - extent);
            high[k] = @max(high[k], p.center[k] + extent);
        }
        if (p.end) |end| {
            for (0..3) |k| {
                low[k] = @min(low[k], end[k] - extent);
                high[k] = @max(high[k], end[k] + extent);
            }
        }
    };
    if (positive_count == 0) return .{ .positions = try a.alloc(V, 0), .normals = try a.alloc(V, 0), .indices = try a.alloc(u32, 0) };
    const padding = cell * 2 + doc.generation.blend * @as(f32, @floatFromInt(positive_count)) * 0.25 + extra_padding;
    var dimensions: [3]usize = undefined;
    for (0..3) |k| {
        low[k] = @floor((low[k] - padding) / cell) * cell - cell * 0.173205;
        high[k] += padding;
        const count = @ceil((high[k] - low[k]) / cell) + 1;
        if (count > @as(f32, @floatFromInt(request.limits.max_grid_points))) return error.GridBudgetExceeded;
        dimensions[k] = @intFromFloat(count);
    }
    const count = std.math.mul(usize, dimensions[0], dimensions[1]) catch return error.GridBudgetExceeded;
    const total = std.math.mul(usize, count, dimensions[2]) catch return error.GridBudgetExceeded;
    if (total > request.limits.max_grid_points or total > std.math.maxInt(u32)) return error.GridBudgetExceeded;
    if (total * field.count > request.limits.max_field_evaluations) return error.WorkBudgetExceeded;
    var builder: Builder = .{ .a = a, .request = request, .cache = std.AutoHashMap(u64, u32).init(a), .values = &.{}, .field = &field, .evaluations = total * field.count, .low = low, .cell = cell, .nx = dimensions[0], .ny = dimensions[1] };
    errdefer {
        builder.p.deinit(a);
        builder.n.deinit(a);
        builder.ids.deinit(a);
    }
    {
        // Field samples and the crossing cache are only needed during extraction.
        defer builder.cache.deinit();
        const values = try a.alloc(f32, total);
        defer a.free(values);
        builder.values = values;
        for (values, 0..) |*value, i| {
            if (i % count == 0) try request.checkCancelled();
            value.* = field.sample(builder.point(@intCast(i)));
            const x = i % dimensions[0];
            const y = (i / dimensions[0]) % dimensions[1];
            const z = i / count;
            if (value.* < 0 and (x == 0 or y == 0 or z == 0 or x == dimensions[0] - 1 or y == dimensions[1] - 1 or z == dimensions[2] - 1)) return error.ClippedSurface;
            if (@abs(value.*) < 1e-7) value.* = 1e-7;
        }
        const tets = [_][4]usize{ .{ 0, 1, 3, 7 }, .{ 0, 3, 2, 7 }, .{ 0, 2, 6, 7 }, .{ 0, 6, 4, 7 }, .{ 0, 4, 5, 7 }, .{ 0, 5, 1, 7 } };
        for (0..dimensions[2] - 1) |z| {
            try request.checkCancelled();
            for (0..dimensions[1] - 1) |y| for (0..dimensions[0] - 1) |x| {
                const base: u32 = @intCast(z * count + y * dimensions[0] + x);
                const nx: u32 = @intCast(dimensions[0]);
                const plane: u32 = @intCast(count);
                const corners = [_]u32{ base, base + 1, base + nx, base + nx + 1, base + plane, base + plane + 1, base + plane + nx, base + plane + nx + 1 };
                for (tets) |tet| try builder.tetra(.{ corners[tet[0]], corners[tet[1]], corners[tet[2]], corners[tet[3]] });
            };
        }
    }
    if (doc.generation.refine) try @import("refinement.zig").apply(a, &field, &request, &builder.p, &builder.n, &builder.ids, &builder.evaluations);
    if (builder.evaluations + builder.p.items.len * 7 * field.count > request.limits.max_field_evaluations) return error.WorkBudgetExceeded;
    const epsilon = cell * 0.025;
    for (builder.n.items, builder.p.items, 0..) |*n, p, i| {
        if (i % 1024 == 0) try request.checkCancelled();
        var gradient: V = undefined;
        for (0..3) |axis| {
            var before = p;
            var after = p;
            before[axis] -= epsilon;
            after[axis] += epsilon;
            gradient[axis] = field.sample(after) - field.sample(before);
        }
        n.* = s.unit(if (s.dot(gradient, gradient) > 1e-14) gradient else n.*);
    }
    try s.validateClosed(a, request, builder.p.items.len, builder.ids.items);
    const vertex_colors = try a.alloc(colors.RGBA, builder.p.items.len);
    errdefer a.free(vertex_colors);
    for (builder.p.items, vertex_colors, 0..) |p, *tint, i| {
        if (i % 1024 == 0) try request.checkCancelled();
        tint.* = field.sampleColor(p);
    }
    const positions = try builder.p.toOwnedSlice(a);
    errdefer a.free(positions);
    const normals = try builder.n.toOwnedSlice(a);
    errdefer a.free(normals);
    return .{ .positions = positions, .normals = normals, .indices = try builder.ids.toOwnedSlice(a), .colors = vertex_colors };
}

test "subtractive ellipsoid and negative branch carve positive volume" {
    var doc: d.Document = .{ .generation = .{ .mode = .fused, .blend = 0 } };
    defer doc.deinit();
    const p = try doc.add(.{ 0, 0, 0 }, 0.8);
    try doc.dimensions(p, .{ 2, 1.6, 1.2 });
    const cut = try doc.add(.{ 0.5, 0, 0 }, 0.4);
    try doc.setNegative(cut, true, false);
    const initial = try Field.init(doc);
    defer initial.deinit();
    try std.testing.expect(initial.sample(.{ 0.5, 0, 0 }) > 0);
    try std.testing.expect(initial.sample(.{ -0.5, 0, 0 }) < 0);
    const next = try doc.extend(cut, .{ 0, 0, 0.6 });
    _ = next;
    const field = try Field.init(doc);
    defer field.deinit();
    try std.testing.expect(field.sample(.{ 0.5, 0, 0.3 }) > 0);
}
test "fusion limits and cancellation fail explicitly" {
    var doc = d.Document.figure();
    defer doc.deinit();
    doc.generation.mode = .fused;
    try std.testing.expectError(error.GridBudgetExceeded, generate(std.testing.allocator, .{ .document = doc, .limits = .{ .max_grid_points = 8 } }));
    var cancel = std.atomic.Value(bool).init(true);
    try std.testing.expectError(error.Cancelled, generate(std.testing.allocator, .{ .document = doc, .cancel = &cancel }));
}

test "fused cavity mesh is closed and consistently wound" {
    const a = std.testing.allocator;
    var doc: d.Document = .{ .symmetry = false, .generation = .{ .mode = .fused, .cell_size = 0.14, .blend = 0 } };
    defer doc.deinit();
    _ = try doc.add(.{ 0, 0, 0 }, 0.8);
    const cut = try doc.add(.{ 0.6, 0, 0 }, 0.45);
    try doc.setNegative(cut, true, false);
    var mesh = try generate(a, .{ .document = doc });
    defer mesh.deinit(a);
    const Incidence = struct { count: u32 = 0, direction: i32 = 0 };
    var edges = std.AutoHashMap(u64, Incidence).init(a);
    defer edges.deinit();
    var volume: f64 = 0;
    var i: usize = 0;
    while (i < mesh.indices.len) : (i += 3) {
        const ids = mesh.indices[i..][0..3];
        volume += @as(f64, s.dot(mesh.positions[ids[0]], s.cross(mesh.positions[ids[1]], mesh.positions[ids[2]]))) / 6;
        for (0..3) |j| {
            const first = ids[j];
            const second = ids[(j + 1) % 3];
            const key = (@as(u64, @min(first, second)) << 32) | @max(first, second);
            const entry = try edges.getOrPut(key);
            if (!entry.found_existing) entry.value_ptr.* = .{};
            entry.value_ptr.count += 1;
            entry.value_ptr.direction += if (first < second) @as(i32, 1) else -1;
        }
    }
    var iterator = edges.valueIterator();
    while (iterator.next()) |entry| {
        try std.testing.expectEqual(@as(u32, 2), entry.count);
        try std.testing.expectEqual(@as(i32, 0), entry.direction);
    }
    try std.testing.expect(volume > 0 and volume < 4.0 / 3.0 * std.math.pi * 0.8 * 0.8 * 0.8);
}

fn allocationProbe(a: std.mem.Allocator) !void {
    var doc: d.Document = .{ .generation = .{ .mode = .fused, .cell_size = 0.25, .blend = 0 } };
    defer doc.deinit();
    _ = try doc.add(.{ 0, 0, 0 }, 0.3);
    var mesh = try generate(a, .{ .document = doc });
    defer mesh.deinit(a);
}
test "fused allocation failures release grid, cache, mesh and validation buffers" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationProbe, .{});
}

test "blend rounds cut rims while zero blend keeps a sharp intersection" {
    var doc: d.Document = .{ .symmetry = false, .generation = .{ .mode = .fused, .blend = 0 } };
    defer doc.deinit();
    _ = try doc.add(.{ 0, 0, 0 }, 1);
    const cut = try doc.add(.{ 0.8, 0, 0 }, 0.6);
    try doc.setNegative(cut, true, false);
    const crease: V = .{ 0.8, 0.6, 0 };
    var hard = try Field.init(doc);
    defer hard.deinit();
    try std.testing.expectApproxEqAbs(@as(f32, 0), hard.sample(crease), 1e-6);
    doc.generation.blend = 0.2;
    var soft = try Field.init(doc);
    defer soft.deinit();
    try std.testing.expectApproxEqAbs(@as(f32, 0.05), soft.sample(crease), 1e-6);
}
test "refined sphere vertices closely follow the implicit zero surface" {
    const a = std.testing.allocator;
    var doc: d.Document = .{ .symmetry = false, .generation = .{ .mode = .fused, .cell_size = 0.17, .blend = 0, .refine = false } };
    defer doc.deinit();
    _ = try doc.add(.{ 0, 0, 0 }, 0.8);
    var mesh = try generate(a, .{ .document = doc });
    defer mesh.deinit(a);
    for (mesh.positions) |p| try std.testing.expectApproxEqAbs(@as(f32, 0.8), @sqrt(s.dot(p, p)), 0.0001);
}

test "cut faces retain positive object color rather than cutter color" {
    const doc = d.Document.coloredDemo();
    defer doc.deinit();
    const field = try Field.init(doc);
    defer field.deinit();
    const tint = field.sampleColor(.{ -0.72, 0.1, 0 });
    const blue = colors.linear(.{ 0.15, 0.55, 0.95 });
    for (tint, blue) |actual, expected| try std.testing.expectApproxEqAbs(expected, actual, 1e-6);
}

fn sphereFaceError(mesh: s.Mesh, radius: f32) f32 {
    var maximum: f32 = 0;
    var i: usize = 0;
    while (i < mesh.indices.len) : (i += 3) {
        const ids = mesh.indices[i..][0..3];
        const centroid = s.scale(s.add(s.add(mesh.positions[ids[0]], mesh.positions[ids[1]]), mesh.positions[ids[2]]), 1.0 / 3.0);
        maximum = @max(maximum, @abs(@sqrt(s.dot(centroid, centroid)) - radius));
    }
    return maximum;
}
test "projected refinement reduces actual surface faceting and keeps shared topology" {
    const a = std.testing.allocator;
    var doc: d.Document = .{ .symmetry = false, .generation = .{ .mode = .fused, .cell_size = 0.2, .blend = 0, .refine = false } };
    defer doc.deinit();
    _ = try doc.add(.{ 0, 0, 0 }, 0.8);
    var coarse = try generate(a, .{ .document = doc });
    defer coarse.deinit(a);
    doc.generation.refine = true;
    var refined = try generate(a, .{ .document = doc });
    defer refined.deinit(a);
    try std.testing.expectEqual(coarse.indices.len * 4, refined.indices.len);
    try std.testing.expect(sphereFaceError(refined, 0.8) < sphereFaceError(coarse, 0.8) * 0.6);
}

test "point override changes one hole while a distant hole keeps global blending" {
    var doc: d.Document = .{ .symmetry = false, .generation = .{ .mode = .fused, .blend = 0.04, .refine = false } };
    defer doc.deinit();
    const body = try doc.add(.{ 0, 0, 0 }, 1);
    try doc.dimensions(body, .{ 3.4, 2, 1 });
    const left = try doc.add(.{ -0.75, 0, 0 }, 0.24);
    try doc.dimensions(left, .{ 0.48, 0.48, 2.2 });
    try doc.setNegative(left, true, false);
    const right = try doc.add(.{ 0.75, 0, 0 }, 0.24);
    try doc.dimensions(right, .{ 0.48, 0.48, 2.2 });
    try doc.setNegative(right, true, false);
    const original = try Field.init(doc);
    defer original.deinit();
    try doc.setPointBlend(left, 0.3);
    const local = try Field.init(doc);
    defer local.deinit();
    try std.testing.expect(@abs(original.sample(.{ -0.75, 0.24, 0.42 }) - local.sample(.{ -0.75, 0.24, 0.42 })) > 0.01);
    for ([_]f32{ 0.5, 0.75, 1.0 }) |x| for ([_]f32{ 0, 0.18, 0.24, 0.3 }) |y| for ([_]f32{ 0.3, 0.42, 0.5, 0.6 }) |z| {
        const p: V = .{ x, y, z };
        try std.testing.expectApproxEqAbs(original.sample(p), local.sample(p), 1e-6);
    };
    try std.testing.expectEqual(@as(f32, 0.04), doc.generation.blend);
    try doc.setPointBlend(left, null);
    const restored = try Field.init(doc);
    defer restored.deinit();
    try std.testing.expectEqual(original.sample(.{ -0.75, 0.24, 0.42 }), restored.sample(.{ -0.75, 0.24, 0.42 }));
}
test "junction blend fades locally on edges without changing the far connection" {
    var doc: d.Document = .{ .symmetry = false, .generation = .{ .mode = .fused, .blend = 0.04, .refine = false } };
    defer doc.deinit();
    const left = try doc.add(.{ -1.5, 0, 0 }, 0.3);
    const right = try doc.add(.{ 1.5, 0, 0 }, 0.3);
    try doc.connect(left, right);
    _ = try doc.extend(left, .{ 0, 0.8, 0 });
    _ = try doc.extend(right, .{ 0, 0.8, 0 });
    const original = try Field.init(doc);
    defer original.deinit();
    try doc.setPointBlend(left, 0.3);
    const local = try Field.init(doc);
    defer local.deinit();
    try std.testing.expect(@abs(original.sample(.{ -1.5, 0, 0.3 }) - local.sample(.{ -1.5, 0, 0.3 })) > 0.01);
    for ([_]f32{ 1.2, 1.5, 1.8 }) |x| for ([_]f32{ -0.3, 0, 0.3 }) |y| for ([_]f32{ 0, 0.2, 0.3 }) |z| {
        const p: V = .{ x, y, z };
        try std.testing.expectApproxEqAbs(original.sample(p), local.sample(p), 1e-6);
    };
}
test "explicit overrides equal to global preserve the existing field and color" {
    var doc = d.Document.coloredDemo();
    defer doc.deinit();
    const original = try Field.init(doc);
    defer original.deinit();
    for (doc.points[0..doc.point_count]) |*p| p.blend = doc.generation.blend;
    const explicit = try Field.init(doc);
    defer explicit.deinit();
    for ([_]V{ .{ 0, 0, 0 }, .{ -0.8, 0.3, 0.2 }, .{ 0.9, 0.1, 0.4 }, .{ -0.9, 0.1, 0.18 } }) |p| {
        try std.testing.expectEqual(original.sample(p), explicit.sample(p));
        try std.testing.expectEqual(original.sampleColor(p), explicit.sampleColor(p));
    }
}

test "branch cut blend overrides endpoint fades and leaves a distant cut unchanged" {
    var doc: d.Document = .{ .symmetry = false, .generation = .{ .mode = .fused, .blend = 0.04 } };
    defer doc.deinit();
    const body = try doc.add(.{ 0, 0, 0 }, 1);
    try doc.dimensions(body, .{ 3.4, 2, 1 });
    for ([_]f32{ -0.75, 0.75 }) |x| {
        const first = try doc.add(.{ x, 0, -1 }, 0.24);
        const last = try doc.add(.{ x, 0, 1 }, 0.24);
        try doc.setNegative(first, true, false);
        try doc.setNegative(last, true, false);
        try doc.connect(first, last);
        try doc.branchNegative(doc.edge_count - 1, true);
    }
    try doc.setPointBlend(2, 0.12);
    const original = try Field.init(doc);
    defer original.deinit();
    try doc.branchBlend(0, 0.3);
    const local = try Field.init(doc);
    defer local.deinit();
    const branch = local.primitives[doc.point_count];
    for ([_]f32{ -1, 0, 1 }) |z| try std.testing.expectEqual(@as(f32, 0.3), branch.blendAt(.{ -0.75, 0.24, z }));
    try std.testing.expect(@abs(original.sample(.{ -0.75, 0.24, 0.42 }) - local.sample(.{ -0.75, 0.24, 0.42 })) > 0.01);
    for ([_]f32{ 0.5, 0.75, 1 }) |x| for ([_]f32{ 0, 0.24, 0.3 }) |y| for ([_]f32{ 0.3, 0.42, 0.5 }) |z| {
        const p: V = .{ x, y, z };
        try std.testing.expectApproxEqAbs(original.sample(p), local.sample(p), 1e-6);
    };
    try doc.branchBlend(0, 0);
    const sharp = try Field.init(doc);
    defer sharp.deinit();
    try std.testing.expectEqual(@as(f32, 0), sharp.primitives[doc.point_count].blendAt(.{ -0.75, 0.24, 0 }));
    try doc.branchBlend(0, null);
    const reset = try Field.init(doc);
    defer reset.deinit();
    try std.testing.expectEqual(original.sample(.{ -0.75, 0.24, 0.42 }), reset.sample(.{ -0.75, 0.24, 0.42 }));
}
test "positive branch blend affects its join and preserves distant positive features" {
    var doc: d.Document = .{ .symmetry = false, .generation = .{ .mode = .fused, .blend = 0.04 } };
    defer doc.deinit();
    for ([_]f32{ -1.5, 1.5 }) |x| {
        const first = try doc.add(.{ x, 0, 0 }, 0.3);
        _ = try doc.extend(first, .{ 0, 0.8, 0 });
    }
    const original = try Field.init(doc);
    defer original.deinit();
    try doc.branchBlend(0, doc.generation.blend);
    const explicit = try Field.init(doc);
    defer explicit.deinit();
    try std.testing.expectEqual(original.sample(.{ -1.5, 0, 0.3 }), explicit.sample(.{ -1.5, 0, 0.3 }));
    try std.testing.expectEqual(original.sampleColor(.{ -1.5, 0, 0.3 }), explicit.sampleColor(.{ -1.5, 0, 0.3 }));
    try doc.branchBlend(0, 0.3);
    const local = try Field.init(doc);
    defer local.deinit();
    try std.testing.expect(@abs(original.sample(.{ -1.5, 0, 0.3 }) - local.sample(.{ -1.5, 0, 0.3 })) > 0.01);
    for ([_]f32{ 0, 0.4, 0.8 }) |y| try std.testing.expectEqual(original.sample(.{ 1.5, y, 0.3 }), local.sample(.{ 1.5, y, 0.3 }));
}

test "a tapered branch eases through its profiles and the default blend preserves its tip" {
    var doc: d.Document = .{ .symmetry = false };
    defer doc.deinit();
    const base = try doc.add(.{ -1, 0, 0 }, 0.36);
    const tip = try doc.add(.{ 1, 0, 0 }, 0.025);
    try doc.connect(base, tip);
    for (0..2) |_| {
        const field = try Field.init(doc);
        defer field.deinit();
        // Hermite interpolation reaches 5/32 and 27/32 of the size
        // change at the two quarter stations, and is tangent at each end.
        for ([_]f32{ 0, 0.25, 0.5, 0.75, 1 }, [_]f32{ 0, 5.0 / 32.0, 0.5, 27.0 / 32.0, 1 }) |t, h| {
            const radius = std.math.lerp(@as(f32, 0.36), 0.025, h);
            const x = -1 + 2 * t;
            try std.testing.expectApproxEqAbs(@as(f32, 0), field.sample(.{ x, radius, 0 }), 1e-6);
            try std.testing.expect(field.sample(.{ x, radius + 0.002, 0 }) > 0);
            try std.testing.expect(field.sample(.{ x, radius - 0.002, 0 }) < 0);
        }
        try std.testing.expectApproxEqAbs(@as(f32, 0), field.sample(.{ 1.025, 0, 0 }), 1e-6);
        std.mem.swap(u32, &doc.edges[0].a, &doc.edges[0].b);
    }
}

test "a diagonal branch carries the flattened world-space ellipsoid into a bend" {
    var doc: d.Document = .{ .symmetry = false };
    defer doc.deinit();
    const first = try doc.add(.{ -1, -1, 0 }, 0.1);
    try doc.dimensions(first, .{ 1, 0.2, 0.4 });
    const joint = try doc.extend(first, .{ 2, 2, 0 });
    _ = try doc.extend(joint, .{ 1, -1, 0 });
    const field = try Field.init(doc);
    defer field.deinit();
    const branch = field.primitives[doc.point_count];
    // The support point of this ellipsoid along the (-1,1,0) normal
    // lies on the sweep at every interior station of the diagonal.
    const normal = s.unit(.{ -1, 1, 0 });
    const support = s.scale(.{ -0.25, 0.01, 0 }, 1 / @sqrt(@as(f32, 0.26)));
    for ([_]f32{ -0.4, 0, 0.4 }) |t| {
        const surface = s.add(.{ t, t, 0 }, support);
        try std.testing.expectApproxEqAbs(@as(f32, 0), branch.distance(surface), 1e-6);
        try std.testing.expect(branch.distance(s.add(surface, s.scale(normal, 0.005))) > 0);
        try std.testing.expect(branch.distance(s.sub(surface, s.scale(normal, 0.005))) < 0);
    }
    // The bend's ellipsoid and its two sweeps meet on the same depth contour.
    const outer: V = .{ 1, 1, 0.2 };
    for ([_]usize{ 1, doc.point_count, doc.point_count + 1 }) |i|
        try std.testing.expectApproxEqAbs(@as(f32, 0), field.primitives[i].distance(outer), 1e-6);
    try std.testing.expect(field.sample(outer) < 0);

    try doc.branchScale(0, 1.5, 0.6);
    const scaled_field = try Field.init(doc);
    defer scaled_field.deinit();
    const scaled = scaled_field.primitives[doc.point_count];
    try std.testing.expectApproxEqAbs(@as(f32, 0), scaled.distance(.{ 0, 0, 0.3 }), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0), scaled.distance(s.add(support, s.scale(normal, -0.4 * s.dot(normal, support)))), 1e-6);
}
