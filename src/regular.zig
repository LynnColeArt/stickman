//! Direct polygon skin of the control graph. Adjacent branches share seams on
//! a joint ellipsoid. Unconnected branches keep separate vertex indices.
const std = @import("std");
const s = @import("surface.zig");
const d = @import("document.zig");
const color = @import("color.zig");
const Request = @import("generation_types.zig").Request;
const W = @Vector(3, f64);
const tau = 2 * std.math.pi;
fn scalar(x: f64) W {
    return @splat(x);
}
fn wide(v: s.V) W {
    return @floatCast(@as(@Vector(3, f32), v));
}
fn narrow(v: W) s.V {
    return @as(@Vector(3, f32), @floatCast(v));
}
fn dot(a: W, b: W) f64 {
    return @reduce(.Add, a * b);
}
fn cross(a: W, b: W) W {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}
fn unit(v: W) W {
    return v / scalar(@sqrt(dot(v, v)));
}
fn mix(a: W, b: W, t: f64) W {
    return a + scalar(t) * (b - a);
}
fn fraction(i: usize, count: usize) f64 {
    return @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(count));
}
const Frame = struct {
    axis: W,
    x: W,
    y: W,
    fn init(axis: W) Frame {
        const up: W = if (@abs(axis[1]) < 0.999999) .{ 0, 1, 0 } else .{ 0, 0, 1 };
        const x = unit(cross(axis, up));
        return .{ .axis = axis, .x = x, .y = cross(axis, x) };
    }
    fn transport(f: Frame, axis: W) Frame {
        const x = unit(f.x - (f.axis + axis) * scalar(dot(f.x, axis) / (1 + dot(f.axis, axis))));
        return .{ .axis = axis, .x = x, .y = cross(axis, x) };
    }
    fn radial(f: Frame, angle: f64) W {
        return f.x * scalar(@cos(angle)) + f.y * scalar(@sin(angle));
    }
    fn angleOf(f: Frame, v: W) f64 {
        return @mod(std.math.atan2(dot(v, f.y), dot(v, f.x)), tau);
    }
};
const Knot = struct {
    id: u32,
    angle: f64,
    normal: W,
    fn less(_: void, a: Knot, b: Knot) bool {
        return a.angle < b.angle;
    }
};
const Ring = std.ArrayList(Knot);
const Port = struct { ring: Ring = .empty, site: W, frame: Frame, profile: Frame, path_tangent: ?W = null };
const Builder = struct {
    a: std.mem.Allocator,
    request: *const Request,
    positions: std.ArrayList(s.V) = .empty,
    normals: std.ArrayList(s.V) = .empty,
    colors: std.ArrayList(color.RGBA) = .empty,
    indices: std.ArrayList(u32) = .empty,
    fn deinit(b: *Builder) void {
        b.positions.deinit(b.a);
        b.normals.deinit(b.a);
        b.colors.deinit(b.a);
        b.indices.deinit(b.a);
    }
    fn vertex(b: *Builder, p: W, tint: color.RGBA) !u32 {
        const id: u32 = @intCast(b.positions.items.len);
        try b.positions.append(b.a, narrow(p));
        try b.normals.append(b.a, .{ 0, 0, 0 });
        try b.colors.append(b.a, tint);
        return id;
    }
    fn tri(b: *Builder, first: u32, second: u32, third: u32, reverse: bool) !void {
        if (first == second or second == third or first == third) return;
        if (b.indices.items.len / 3 >= b.request.limits.max_triangles) return error.MeshBudgetExceeded;
        const ids = [3]u32{ first, if (reverse) third else second, if (reverse) second else third };
        try b.indices.appendSlice(b.a, &ids);
        const normal = s.cross(s.sub(b.positions.items[ids[1]], b.positions.items[first]), s.sub(b.positions.items[ids[2]], b.positions.items[first]));
        for (ids) |id| b.normals.items[id] = s.add(b.normals.items[id], normal);
    }
    // Merge the two angular partitions. Every boundary edge is used once
    // even when a fork splits a circumference into unequal arcs.
    fn stitch(b: *Builder, from: []const Knot, to: []const Knot, reverse: bool) !void {
        var i: usize = 0;
        var j: usize = 0;
        while (i < from.len or j < to.len) {
            const a = from[(i + from.len - 1) % from.len].id;
            const c = to[(j + to.len - 1) % to.len].id;
            if (j == to.len or (i < from.len and from[i].angle <= to[j].angle)) {
                try b.tri(a, from[i].id, c, reverse);
                i += 1;
            } else {
                try b.tri(a, to[j].id, c, reverse);
                j += 1;
            }
        }
    }
};
const Joint = struct {
    center: W,
    radii: W,
    tint: color.RGBA,
    fn init(p: d.Point) Joint {
        return .{ .center = wide(p.position), .radii = wide(p.size()) * scalar(0.5), .tint = color.linear(p.color) };
    }
    fn vertex(j: Joint, b: *Builder, n: W) !u32 {
        return b.vertex(j.center + j.radii * n, j.tint);
    }
    fn knot(j: Joint, port: Port, n: W, id: u32) Knot {
        return .{ .id = id, .angle = port.profile.angleOf(n), .normal = unit(n / j.radii) };
    }
};
const Corner = struct { n: W, id: u32 };
fn seamVertex(b: *Builder, joint: Joint, n: W, corners: *std.ArrayList(Corner), is_corner: bool) !u32 {
    if (is_corner) for (corners.items) |item| {
        if (dot(item.n - n, item.n - n) < 1e-19) return item.id;
    };
    const id = try joint.vertex(b, n);
    if (is_corner) try corners.append(b.a, .{ .n = n, .id = id });
    return id;
}
// A two-way joint has one cross-section, perpendicular to the bisector of
// its incident centerlines. Project the world ellipsoid onto that plane:
// the positive square root of its 2D covariance maps a circle to the ellipse.
fn bend(b: *Builder, joint: Joint, left: *Port, right: *Port) !bool {
    const first = unit(left.site * joint.radii);
    const second = unit(right.site * joint.radii);
    const difference = first - second;
    if (dot(difference, difference) < 1e-6) return false;
    const plane = Frame.init(unit(difference));
    const x = plane.x * joint.radii;
    const y = plane.y * joint.radii;
    const xx = dot(x, x);
    const xy = dot(x, y);
    const yy = dot(y, y);
    const determinant = @sqrt(@max(0, xx * yy - xy * xy));
    const denominator = @sqrt(xx + yy + 2 * determinant);
    const ports = [2]*Port{ left, right };
    var charts: [2]Frame = undefined;
    for (ports, 0..) |port, i| {
        const forward = if (dot(port.frame.axis, plane.axis) >= 0) plane.axis else -plane.axis;
        charts[i] = port.frame.transport(forward);
        port.path_tangent = forward;
    }
    const segments = b.request.document.segments;
    for (0..segments) |k| {
        const angle = tau * fraction(k, segments);
        const u = @cos(angle);
        const v = @sin(angle);
        const offset = (plane.x * scalar((xx + determinant) * u + xy * v) + plane.y * scalar(xy * u + (yy + determinant) * v)) / scalar(denominator);
        const id = try b.vertex(joint.center + offset, joint.tint);
        const radial = plane.radial(angle);
        for (ports, charts) |port, chart| try port.ring.append(b.a, .{ .id = id, .angle = chart.angleOf(radial), .normal = radial });
    }
    for (ports) |port| std.mem.sort(Knot, port.ring.items, {}, Knot.less);
    return true;
}
// Intersect a pair's spherical bisector with the half-spaces of the other
// incident directions. Each surviving Voronoi arc is emitted for both ports.
fn seam(b: *Builder, joint: Joint, ports: []*Port, i: usize, j: usize, corners: *std.ArrayList(Corner)) !void {
    const a = ports[i];
    const c = ports[j];
    const plane = Frame.init(unit(a.site - c.site));
    var lo: f64 = 0;
    var hi: f64 = tau;
    var full = true;
    for (ports, 0..) |other, k| {
        if (k == i or k == j) continue;
        const v = a.site - other.site;
        const x = dot(v, plane.x);
        const y = dot(v, plane.y);
        if (x * x + y * y < 1e-24) continue;
        var middle = std.math.atan2(y, x);
        if (full) {
            lo = middle - std.math.pi / 2.0;
            hi = middle + std.math.pi / 2.0;
            full = false;
        } else {
            middle += tau * @round(((lo + hi) * 0.5 - middle) / tau);
            lo = @max(lo, middle - std.math.pi / 2.0);
            hi = @min(hi, middle + std.math.pi / 2.0);
        }
        if (hi - lo <= 1e-9) return;
    }
    const segments = b.request.document.segments;
    const steps: usize = if (full) segments else @max(1, @as(usize, @intFromFloat(@ceil((hi - lo) * @as(f64, @floatFromInt(segments)) / tau))));
    for (0..steps) |k| {
        const n = plane.radial(lo + (hi - lo) * fraction(k, steps));
        const next = plane.radial(lo + (hi - lo) * fraction(k + 1, steps));
        try arcStart(b, joint, a, c, n, next, corners, !full and k == 0, 0);
    }
    if (!full) try addBoundary(b, joint, a, c, plane.radial(hi), corners, true);
}
fn addBoundary(b: *Builder, joint: Joint, a: *Port, c: *Port, n: W, corners: *std.ArrayList(Corner), is_corner: bool) !void {
    const id = try seamVertex(b, joint, n, corners, is_corner);
    for ([2]*Port{ a, c }) |p| try p.ring.append(b.a, joint.knot(p.*, n, id));
}
fn arcStart(b: *Builder, joint: Joint, a: *Port, c: *Port, n: W, next: W, corners: *std.ArrayList(Corner), is_corner: bool, depth: usize) !void {
    // A short spherical arc can span a large part of a narrow socket.
    // Sample both angular charts before sharing this edge between the branches.
    const step = tau / @as(f64, @floatFromInt(b.request.document.segments));
    for ([2]*Port{ a, c }) |p| {
        const angle = @abs(@mod(p.profile.angleOf(next) - p.profile.angleOf(n) + std.math.pi, tau) - std.math.pi);
        if (angle > step * 1.05 and depth < 18) {
            const mid = unit(n + next);
            try arcStart(b, joint, a, c, n, mid, corners, is_corner, depth + 1);
            try arcStart(b, joint, a, c, mid, next, corners, false, depth + 1);
            return;
        }
    }
    try addBoundary(b, joint, a, c, n, corners, is_corner);
}
// The outside of a bend follows the authored ellipsoid up to the tangent
// circle of each arm. The inside begins directly at the shared seam.
fn roundJoint(b: *Builder, joint: Joint, p: *Port) !void {
    const initial = try b.a.dupe(Knot, p.ring.items);
    defer b.a.free(initial);
    const next = try b.a.alloc(Knot, initial.len);
    defer b.a.free(next);
    const steps = @max(2, b.request.document.rings / 4);
    for (0..steps) |k| {
        for (initial, 0..) |v, i| {
            const n = unit(v.normal * joint.radii);
            const axial = dot(n, p.site);
            next[i] = v;
            if (axial >= -1e-6) continue;
            const radial = unit(n - p.site * scalar(axial));
            const lat = std.math.asin(std.math.clamp(axial, -1, 1)) * (1 - fraction(k + 1, steps));
            const direction = radial * scalar(@cos(lat)) + p.site * scalar(@sin(lat));
            next[i] = .{ .angle = v.angle, .normal = unit(direction / joint.radii), .id = try joint.vertex(b, direction) };
        }
        try b.stitch(p.ring.items, next, dot(p.site, p.frame.axis) < 0);
        @memcpy(p.ring.items, next);
    }
}
// On an exact retrace, allocate distinct local sockets for coincident outgoing
// directions. Their edge endpoints and all disconnected surfaces stay distinct.
fn separateSites(ports: []*Port) void {
    for (ports, 0..) |p, i| {
        const original = p.site;
        const f = Frame.init(original);
        var attempt: usize = 0;
        while (true) : (attempt += 1) {
            var clear = true;
            for (ports[0..i]) |prev| {
                if (dot(p.site - prev.site, p.site - prev.site) < 1e-8) {
                    clear = false;
                    break;
                }
            }
            if (clear) break;
            const k: f64 = @floatFromInt(attempt + 1);
            p.site = unit(original + f.radial(k * 2.399963) * scalar(0.004 * @sqrt(k)));
        }
        const forward = if (dot(original, p.profile.axis) > 0) p.site else -p.site;
        p.profile = p.profile.transport(forward);
    }
}
fn equator(b: *Builder, joint: Joint, p: *Port) !void {
    const frame = Frame.init(p.site);
    const segments = b.request.document.segments;
    for (0..segments) |k| {
        const n = frame.radial(tau * fraction(k, segments));
        try p.ring.append(b.a, joint.knot(p.*, n, try joint.vertex(b, n)));
    }
    std.mem.sort(Knot, p.ring.items, {}, Knot.less);
}
fn cap(b: *Builder, joint: Joint, p: Port, axis: W, reverse: bool) !void {
    var previous: [64]Knot = undefined;
    var next: [64]Knot = undefined;
    const count = p.ring.items.len;
    @memcpy(previous[0..count], p.ring.items);
    const steps = @max(2, b.request.document.rings / 2);
    for (1..steps) |k| {
        const angle = std.math.pi * 0.5 * fraction(k, steps);
        for (p.ring.items, 0..) |rim, index| {
            const n = unit(rim.normal * joint.radii) * scalar(@cos(angle)) + axis * scalar(@sin(angle));
            next[index] = .{ .id = try joint.vertex(b, n), .angle = rim.angle, .normal = unit(n / joint.radii) };
        }
        try b.stitch(previous[0..count], next[0..count], reverse);
        @memcpy(previous[0..count], next[0..count]);
    }
    const pole = try joint.vertex(b, axis);
    for (0..count) |i| try b.tri(previous[i].id, previous[(i + 1) % count].id, pole, reverse);
}
const Profile = struct { p: W, n: W };
fn sampleRing(b: *Builder, ring: []const Knot, angle: f64) Profile {
    var l: usize = 0;
    var r = ring.len;
    while (l < r) {
        const m = (l + r) / 2;
        if (ring[m].angle < angle) l = m + 1 else r = m;
    }
    const right = ring[l % ring.len];
    const left = ring[(l + ring.len - 1) % ring.len];
    const span = @mod(right.angle - left.angle, tau);
    const t = if (span > 1e-12) @min(1, @mod(angle - left.angle, tau) / span) else 0;
    return .{ .p = mix(wide(b.positions.items[left.id]), wide(b.positions.items[right.id]), t), .n = unit(mix(left.normal, right.normal, t)) };
}
fn tangent(axis: W, n: W) W {
    const v = axis - n * scalar(dot(axis, n));
    return if (dot(v, v) > 1e-12) unit(v) else axis;
}
fn loftSteps(doc: *const d.Document) usize {
    return @max(4, doc.rings / 2);
}

fn loft(b: *Builder, edge: d.Edge, start: Joint, end: Joint, a: Port, c: Port) !void {
    const segments = b.request.document.segments;
    const steps = loftSteps(&b.request.document);
    const frame = a.frame;
    const delta = end.center - start.center;
    const length = @sqrt(dot(delta, delta));
    var controls: [64][4]W = undefined;
    for (0..segments) |i| {
        const angle = tau * fraction(i, segments);
        const first = sampleRing(b, a.ring.items, angle);
        const last = sampleRing(b, c.ring.items, angle);
        const chord = last.p - first.p;
        const handle = scalar(@min(length, @sqrt(dot(chord, chord))) / 3);
        controls[i] = .{ first.p, first.p + (a.path_tangent orelse tangent(frame.axis, first.n)) * handle, last.p - (c.path_tangent orelse tangent(frame.axis, last.n)) * handle, last.p };
    }
    var stored: [64]Knot = undefined;
    var row: [64]Knot = undefined;
    var previous: []const Knot = a.ring.items;
    for (1..steps) |k| {
        const t = fraction(k, steps);
        const u = 1 - t;
        const center = mix(start.center, end.center, t);
        const weight = 16 * t * t * u * u;
        const tint = color.mix(start.tint, end.tint, @floatCast(t));
        for (controls[0..segments], 0..) |p, i| {
            var pos = p[0] * scalar(u * u * u) + p[1] * scalar(3 * u * u * t) + p[2] * scalar(3 * u * t * t) + p[3] * scalar(t * t * t);
            const offset = pos - center;
            pos += frame.x * scalar(weight * (edge.width_scale - 1) * dot(offset, frame.x)) + frame.y * scalar(weight * (edge.depth_scale - 1) * dot(offset, frame.y));
            row[i] = .{ .id = try b.vertex(pos, tint), .angle = tau * fraction(i, segments), .normal = undefined };
        }
        try b.stitch(previous, row[0..segments], false);
        @memcpy(stored[0..segments], row[0..segments]);
        previous = stored[0..segments];
    }
    try b.stitch(previous, c.ring.items, false);
}
// Port rings and junction scratch are dead before topology validation.
fn buildShell(b: *Builder, sources: []s.Mesh.Source) !void {
    const a = b.a;
    const request = b.request;
    const doc = &request.document;
    // Each intermediate loft ring is stitched on both sides. Even before
    // building the joints this gives a lower bound on the final face count.
    const interior = doc.edge_count * (loftSteps(doc) - 1) * doc.segments;
    var triangles = 2 * interior;
    var patch_vertices: usize = 0;
    for (doc.patches) |patch| {
        const n: usize = patch.steps;
        triangles += 2 * n * n;
        patch_vertices += (n + 1) * (n + 1);
    }
    if (triangles > request.limits.max_triangles) return error.MeshBudgetExceeded;
    const ends = try a.alloc([2]Port, doc.edge_count);
    defer a.free(ends);
    for (doc.edgeSlice(), 0..) |edge, i| {
        const first = doc.points[doc.index(edge.a).?];
        const last = doc.points[doc.index(edge.b).?];
        const delta = wide(last.position) - wide(first.position);
        const frame = Frame.init(unit(delta));
        const start = frame.transport(unit(delta / wide(first.size())));
        const end = frame.transport(unit(delta / wide(last.size())));
        ends[i] = .{ .{ .frame = frame, .site = start.axis, .profile = start }, .{ .frame = frame, .site = -end.axis, .profile = end } };
    }
    defer for (ends[0..doc.edge_count]) |*pair| {
        for (pair) |*p| p.ring.deinit(a);
    };
    const incident = try a.alloc(*Port, doc.edge_count);
    defer a.free(incident);
    for (doc.pointSlice(), 0..) |point, i_point| {
        try request.checkCancelled();
        sources[i_point] = .{ .first_vertex = b.positions.items.len, .point = point.id };
        if (d.patches_api.find(doc, point.id) != null) continue;
        const joint = Joint.init(point);
        var count: usize = 0;
        for (doc.edgeSlice(), 0..) |edge, i| {
            if (edge.a == point.id or edge.b == point.id) {
                incident[count] = &ends[i][@intFromBool(edge.b == point.id)];
                count += 1;
            }
        }
        if (count == 0) {
            var p: Port = .{ .frame = Frame.init(.{ 0, 1, 0 }), .profile = Frame.init(.{ 0, 1, 0 }), .site = .{ 0, 1, 0 } };
            defer p.ring.deinit(a);
            try equator(b, joint, &p);
            try cap(b, joint, p, p.site, false);
            try cap(b, joint, p, -p.site, true);
            continue;
        }
        if (count == 1) {
            const p = incident[0];
            try equator(b, joint, p);
            try cap(b, joint, p.*, -p.site, dot(p.site, p.frame.axis) > 0);
            continue;
        }
        if (count == 2 and try bend(b, joint, incident[0], incident[1])) continue;
        const ports = incident[0..count];
        separateSites(ports);
        var corners: std.ArrayList(Corner) = .empty;
        defer corners.deinit(a);
        for (0..count) |i| {
            try request.checkCancelled();
            for (i + 1..count) |j| try seam(b, joint, ports, i, j, &corners);
        }
        for (ports) |p| {
            std.mem.sort(Knot, p.ring.items, {}, Knot.less);
            var n: usize = 0;
            for (p.ring.items) |v| {
                if (n == 0 or p.ring.items[n - 1].id != v.id) {
                    p.ring.items[n] = v;
                    n += 1;
                }
            }
            if (n > 1 and p.ring.items[0].id == p.ring.items[n - 1].id) n -= 1;
            if (n < 3) return error.DegenerateJunction;
            p.ring.shrinkRetainingCapacity(n);
            try roundJoint(b, joint, p);
        }
    }
    // With the port boundaries fixed, each endpoint contributes one
    // triangle per rim edge. Reserve all remaining geometry in one step.
    triangles += b.indices.items.len / 3;
    for (ends) |pair| triangles += pair[0].ring.items.len + pair[1].ring.items.len;
    if (triangles > request.limits.max_triangles) return error.MeshBudgetExceeded;
    const vertices = b.positions.items.len + interior + patch_vertices;
    try b.positions.ensureTotalCapacityPrecise(a, vertices);
    try b.normals.ensureTotalCapacityPrecise(a, vertices);
    try b.colors.ensureTotalCapacityPrecise(a, vertices);
    try b.indices.ensureTotalCapacityPrecise(a, 3 * triangles);
    for (doc.edgeSlice(), ends[0..doc.edge_count], 0..) |edge, pair, i| {
        try request.checkCancelled();
        sources[doc.point_count + i] = .{ .first_vertex = b.positions.items.len, .point = edge.a };
        try loft(b, edge, Joint.init(doc.points[doc.index(edge.a).?]), Joint.init(doc.points[doc.index(edge.b).?]), pair[0], pair[1]);
    }
}

pub fn generate(a: std.mem.Allocator, request: Request) !s.Mesh {
    const doc = &request.document;
    var b: Builder = .{ .a = a, .request = &request };
    defer b.deinit();
    const sources = try a.alloc(s.Mesh.Source, doc.point_count + doc.edge_count + doc.patches.len);
    errdefer a.free(sources);
    try buildShell(&b, sources);
    try s.validateClosed(a, request, b.positions.items.len, b.indices.items);
    for (b.normals.items) |*n| {
        const normal = wide(n.*);
        n.* = if (dot(normal, normal) > 0) narrow(unit(normal)) else .{ 0, 1, 0 };
    }
    // The regular shell is closed. Open patches have their own winding and
    // analytical normals, and use the anchor as their sole skinning source.
    for (doc.patches, 0..) |patch, i| {
        try request.checkCancelled();
        const n: usize = patch.steps;
        const count = (n + 1) * (n + 1);
        if (b.indices.items.len / 3 + 2 * n * n > request.limits.max_triangles) return error.MeshBudgetExceeded;
        const base: u32 = @intCast(b.positions.items.len);
        sources[doc.point_count + doc.edge_count + i] = .{ .first_vertex = base, .point = patch.point };
        const anchor = doc.points[doc.index(patch.point).?];
        const grid = try patch.grid();
        const xyz = try b.positions.addManyAsSlice(a, count);
        const normals = try b.normals.addManyAsSlice(a, count);
        const indices = try b.indices.addManyAsSlice(a, 6 * n * n);
        try grid.tessellate(patch.steps, xyz, normals, indices);
        for (xyz) |*p| p.* = s.add(p.*, anchor.position);
        for (indices) |*index| index.* += base;
        @memset(try b.colors.addManyAsSlice(a, count), color.linear(anchor.color));
    }
    const positions = try b.positions.toOwnedSlice(a);
    errdefer a.free(positions);
    const normals = try b.normals.toOwnedSlice(a);
    errdefer a.free(normals);
    const colors = try b.colors.toOwnedSlice(a);
    errdefer a.free(colors);
    return .{ .positions = positions, .normals = normals, .colors = colors, .sources = sources, .indices = try b.indices.toOwnedSlice(a) };
}

test "regular graph skin joins forks and loops and keeps coincident arms closed" {
    var doc: d.Document = .{ .symmetry = false, .segments = 12, .rings = 8 };
    defer doc.deinit();
    const hub = try doc.add(.{ 0, 0, 0 }, 0.23);
    try doc.dimensions(hub, .{ 0.9, 0.18, 0.42 });
    for ([_]s.V{ .{ 1, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } }) |v| try doc.connect(hub, try doc.add(v, 0.1));
    try doc.connect(3, 4); // One cycle through the fork.
    try doc.branchScale(0, 1.6, 0.55);
    var mesh = try generate(std.testing.allocator, .{ .document = doc, .limits = .{ .max_grid_points = 0, .max_field_evaluations = 0 } });
    defer mesh.deinit(std.testing.allocator);
    // For a closed triangulation with one handle V - E + F = V - F/2 = 0.
    try std.testing.expectEqual(mesh.positions.len, mesh.indices.len / 6);
    for (mesh.normals) |n| try std.testing.expectApproxEqAbs(@as(f32, 1), s.dot(n, n), 1e-5);
    try std.testing.expectError(error.MeshBudgetExceeded, generate(std.testing.allocator, .{ .document = doc, .limits = .{ .max_triangles = 12 } }));
}
test "regular crossing limbs keep distinct surfaces and colors" {
    var doc: d.Document = .{ .segments = 12, .rings = 8 };
    defer doc.deinit();
    for ([_]s.V{ .{ -1, 0, 0 }, .{ 1, 0, 0 }, .{ 0, -1, 0 }, .{ 0, 1, 0 } }) |v| _ = try doc.add(v, 0.2);
    try doc.connect(1, 2);
    try doc.connect(3, 4);
    try doc.setObjectColor(1, .{ 1, 0, 0 });
    try doc.setObjectColor(3, .{ 0, 0, 1 });
    var mesh = try generate(std.testing.allocator, .{ .document = doc });
    defer mesh.deinit(std.testing.allocator);
    try std.testing.expectEqual(mesh.positions.len, mesh.indices.len / 6 + 4);
    for (0..mesh.indices.len / 3) |i| {
        const ids = mesh.indices[i * 3 ..][0..3];
        try std.testing.expectEqual(mesh.colors[ids[0]], mesh.colors[ids[1]]);
        try std.testing.expectEqual(mesh.colors[ids[0]], mesh.colors[ids[2]]);
    }
}
test "regular branch scale changes the middle of the span and keeps the narrow tip" {
    var doc: d.Document = .{ .segments = 16, .rings = 16 };
    defer doc.deinit();
    try doc.connect(try doc.add(.{ 0, -1, 0 }, 0.3), try doc.add(.{ 0, 1, 0 }, 0.025));
    try doc.branchScale(0, 2, 0.5);
    var mesh = try generate(std.testing.allocator, .{ .document = doc });
    defer mesh.deinit(std.testing.allocator);
    var width: f32 = 0;
    var depth: f32 = 0;
    var top: f32 = 0;
    for (mesh.positions) |p| {
        if (@abs(p[1]) < 1e-5) {
            width = @max(width, @abs(p[0]));
            depth = @max(depth, @abs(p[2]));
        }
        top = @max(top, p[1]);
    }
    try std.testing.expectApproxEqAbs(@as(f32, 0.325), width, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.08125), depth, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 1.025), top, 1e-5);
}

test "loft reservation admits the exact budget and rejects one fewer triangle" {
    const a = std.testing.allocator;
    var doc: d.Document = .{ .symmetry = false, .segments = 9, .rings = 11 };
    defer doc.deinit();
    const center = try doc.add(.{ 0, 0, 0 }, 0.2);
    for ([_]s.V{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } }) |pos| try doc.connect(center, try doc.add(pos, 0.1));
    var reference = try generate(a, .{ .document = doc });
    defer reference.deinit(a);
    const faces = reference.indices.len / 3;
    var exact = try generate(a, .{ .document = doc, .limits = .{ .max_triangles = faces } });
    defer exact.deinit(a);
    try std.testing.expectEqualSlices(u32, reference.indices, exact.indices);
    try std.testing.expectError(error.MeshBudgetExceeded, generate(a, .{ .document = doc, .limits = .{ .max_triangles = faces - 1 } }));
}
