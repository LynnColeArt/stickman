//! Strict, headless JSON adapter for the same native library APIs.
const std = @import("std");
const g = @import("scoundrill_geometry");
const Selection = struct { mesh: g.Mesh, selected: []const u32 };
const Transform = struct { mesh: g.Mesh, selected: []const u32, matrix: g.math.Mat4 };
const Smooth = struct { mesh: g.Mesh, selected: []const u32, factor: f32, iterations: u32 = 1, preserve_boundary: bool = false };
const Skin = struct { mesh: g.Mesh, parents: []const ?u32, rest_local: []const g.math.Mat4, pose_delta: []const g.math.Mat4, layers: []const g.morph.Layer = &.{} };
const Operation = union(enum) {
    asset_pose: struct { asset: g.gltf.Asset, pose_delta: []const g.math.Mat4 = &.{}, shape_weights: ?[]const f64 = null },
    local_pose_deltas: struct { parents: []const ?u32, rest_world: []const g.math.Mat4, posed_world: []const g.math.Mat4 },
    retarget_deltas: struct { source: []const g.math.Mat4, bindings: []const g.animation.RetargetBinding },
    animation_blend: struct { from: g.animation.Trs, to: g.animation.Trs, factor: f64 },
    animation_matrix: struct { value: g.animation.Trs },
    coordinate_asset: struct { asset: g.gltf.Asset, basis: g.coordinate.Basis },
    corrective_context: struct { base: []const g.Vec3, context: g.corrective.Context, revision: u64, layers: []const g.corrective.Layer },
    animation_scalar: struct { keys: []const g.animation.Key, time: f64, mode: g.animation.Mode = .linear },
    animation_bezier: struct { keys: []const g.animation.BezierKey, time: f64 },
    animation_trs: struct { keys: []const g.animation.TrsKey, time: f64, mode: g.animation.Mode = .linear },
    integer_tween: struct { start: i32, end: i32, frame: u32, duration: u32, ease: g.animation.Ease = .linear },
    coordinate_mesh: struct { mesh: g.Mesh, basis: g.coordinate.Basis },
    absolute_mode: struct { keys: []const g.morph.AbsoluteKey, time: f64, mode: g.morph.AbsoluteMode },
    mesh_repair: struct { mesh: g.Mesh, options: g.diagnostics.RepairOptions = .{} },
    inset_region: struct { mesh: g.Mesh, selected: []const u32, thickness: f32, external_vectors: []const g.Vec3 = &.{} },
    merge_unanchored: struct { mesh: g.Mesh, selected: []const u32, distance: f32, external_vectors: []const g.Vec3 = &.{} },
    pose_corrective: struct { context: g.corrective.Context, rest: []const g.Vec3, sculpted: []const g.Vec3, weights: []const g.Influence, matrices: []const g.math.Mat4, max_condition: f64 = 1e8, max_error: f64 = 3e-6 },
    mesh_diagnostics: struct { mesh: g.Mesh, options: g.diagnostics.Options = .{} },
    collapse_connected: struct { mesh: g.Mesh, selected: []const u32, external_vectors: []const g.Vec3 = &.{} },
    brush_stroke: struct { mesh: g.Mesh, samples: []const g.brush.Sample, settings: g.brush.Settings },
    brush_replay: struct { mesh: g.Mesh, changes: []const g.brush.Change, redo: bool },
    attribute_edit: struct { mesh: g.Mesh, kind: enum { split, subdivide, inset, extrude, triangulate, delete }, selected: []const u32, factor: f32 = 0.5, thickness: f32 = 0.1, translation: g.Vec3 = .{ 0, 0, 1 } },
    render_buffers: struct { mesh: g.Mesh, options: g.render.Options = .{} },
    uv_cube: struct { mesh: g.Mesh, selected: []const u32, size: f32 = 1 },
    uv_unwrap: struct { mesh: g.Mesh, options: g.uv_ops.Options = .{}, padding: f32 = 0.01 },
    uv_frames: struct { mesh: g.Mesh },
    uv_analyze: struct { mesh: g.Mesh, options: g.uv_ops.Options = .{} },
    uv_transform: struct { mesh: g.Mesh, selected: []const u32, settings: g.uv_ops.Transform = .{} },
    uv_project: struct { mesh: g.Mesh, selected: []const u32, frame: g.uv_ops.Projection = .{} },
    uv_pack: struct { mesh: g.Mesh, options: g.uv_ops.Options = .{}, padding: f32 = 0.01 },
    uv_sample: struct { mesh: g.Mesh, points: []const g.Vec2 },
    transform: Transform,
    smooth: Smooth,
    delete_faces: Selection,
    triangulate: Selection,
    adjacency: struct { mesh: g.Mesh },
    skin: Skin,
    skin_palette: struct { positions: []const g.Vec3, weights: []const g.Influence, matrices: []const g.math.Mat4 },
    morph: struct { base: []const g.Vec3, layers: []const g.morph.Layer },
    absolute: struct { keys: []const g.morph.AbsoluteKey, time: f64 },
    weights: struct { mesh: g.Mesh, settings: g.weights.Cleanup = .{} },
    stroke: struct { mesh: g.Mesh, hits: []const g.weights.Hit, paint: g.weights.Paint },
    bake: struct { base: []const g.Vec3, layers: []const g.morph.Layer, edit: ?g.Operation = null },
    split_edges: struct { mesh: g.Mesh, selected: []const u32, factor: f32 = 0.5 },
    extrude_faces: struct { mesh: g.Mesh, selected: []const u32, translation: g.Vec3, keep_base: bool = true, external_vectors: []const g.Vec3 = &.{} },
    subdivide_quads: struct { mesh: g.Mesh, selected: []const u32, external_vectors: []const g.Vec3 = &.{} },
    weld_vertices: struct { mesh: g.Mesh, pairs: []const g.mesh_edit.Weld, external_vectors: []const g.Vec3 = &.{} },
    smooth_weights: struct { mesh: g.Mesh, settings: g.weights.Smoothing },
    sampled_stroke: struct { mesh: g.Mesh, samples: []const g.weights.Sample, brush: g.weights.SampleBrush },
    collapse_edges: struct { mesh: g.Mesh, selected: []const u32, external_vectors: []const g.Vec3 = &.{} },
    merge_distance: struct { mesh: g.Mesh, selected: []const u32, keepers: []const u32, distance: f32, external_vectors: []const g.Vec3 = &.{} },
    fill_hole: struct { mesh: g.Mesh, selected: []const u32, attribute_face: u32 = 0, external_vectors: []const g.Vec3 = &.{} },
    inset_faces: struct { mesh: g.Mesh, selected: []const u32, thickness: f32, external_vectors: []const g.Vec3 = &.{} },
    flatten: struct { mesh: g.Mesh, selected: []const u32, origin: g.Vec3, normal: g.Vec3, factor: f32 = 1 },
};
const Request = struct { schema_version: u32, operation: Operation };

fn write(init: std.process.Init, path: []const u8, value: anytype) !void {
    const bytes = try std.json.Stringify.valueAlloc(init.gpa, .{ .schema_version = @as(u32, 1), .result = value }, .{});
    defer init.gpa.free(bytes);
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = path, .data = bytes });
}
pub fn main(init: std.process.Init) !void {
    const a = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3) return error.InvalidArguments;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], a, .limited(128 * 1024 * 1024));
    defer a.free(bytes);
    const parsed = try std.json.parseFromSlice(Request, a, bytes, .{});
    defer parsed.deinit();
    if (parsed.value.schema_version != 1) return error.UnsupportedSchema;
    switch (parsed.value.operation) {
        .asset_pose => |r| {
            const positions = try g.gltf.evaluate(a, r.asset, r.pose_delta, r.shape_weights);
            defer a.free(positions);
            try write(init, args[2], .{ .positions = positions });
        },
        .local_pose_deltas => |r| {
            const out = try g.deform.localDeltas(a, r.parents, r.rest_world, r.posed_world);
            defer a.free(out);
            try write(init, args[2], .{ .deltas = out });
        },
        .retarget_deltas => |r| {
            const out = try g.animation.retarget(a, r.source, r.bindings);
            defer a.free(out);
            try write(init, args[2], .{ .deltas = out });
        },
        .animation_blend => |r| try write(init, args[2], try g.animation.blend(r.from, r.to, r.factor)),
        .animation_matrix => |r| try write(init, args[2], .{ .matrix = try g.animation.matrix(r.value) }),
        .coordinate_asset => |r| {
            var result = try g.gltf.convertCoordinates(a, r.asset, r.basis);
            defer result.deinit();
            try write(init, args[2], .{ .asset = result.asset });
        },
        .corrective_context => |r| {
            const out = try g.corrective.composeContext(a, r.base, r.context, r.revision, r.layers);
            defer a.free(out);
            try write(init, args[2], .{ .positions = out });
        },
        .animation_scalar => |r| try write(init, args[2], .{ .value = try g.animation.scalar(r.keys, r.time, r.mode) }),
        .animation_bezier => |r| try write(init, args[2], .{ .value = try g.animation.bezier(r.keys, r.time) }),
        .animation_trs => |r| try write(init, args[2], try g.animation.trs(r.keys, r.time, r.mode)),
        .integer_tween => |r| try write(init, args[2], .{ .value = try g.animation.integerTween(r.start, r.end, r.frame, r.duration, r.ease) }),
        .coordinate_mesh => |r| {
            var result = try g.coordinate.mesh(a, r.mesh, r.basis);
            defer result.deinit();
            try write(init, args[2], .{ .mesh = result.mesh });
        },
        .absolute_mode => |r| {
            const result = try g.morph.absoluteMode(a, r.keys, r.time, r.mode);
            defer a.free(result);
            try write(init, args[2], .{ .positions = result });
        },
        .mesh_repair => |r| {
            var result = try g.diagnostics.repair(a, r.mesh, r.options);
            defer result.deinit();
            try write(init, args[2], .{ .mesh = result.owned.mesh, .vertex_sources = result.vertex_sources, .corner_sources = result.corner_sources, .face_sources = result.face_sources });
        },
        .inset_region => |r| {
            var result = try g.mesh_edit.insetRegion(a, r.mesh, r.selected, r.thickness);
            defer result.deinit();
            try writeEdit(init, args[2], result, r.external_vectors);
        },
        .merge_unanchored => |r| {
            var result = try g.mesh_edit.mergeUnanchored(a, r.mesh, r.selected, r.distance);
            defer result.deinit();
            try writeEdit(init, args[2], result, r.external_vectors);
        },
        .pose_corrective => |r| {
            var result = try g.corrective.capture(a, r.context, r.rest, r.sculpted, r.weights, r.matrices, r.max_condition, r.max_error);
            defer result.deinit();
            try write(init, args[2], .{ .context = result.context, .deltas = result.deltas, .rest_corrected = result.rest_corrected, .reconstructed = result.reconstructed, .max_abs_error = result.max_abs_error });
        },
        .mesh_diagnostics => |r| {
            var result = try g.diagnostics.inspect(a, r.mesh, r.options);
            defer result.deinit();
            try write(init, args[2], .{ .face_areas = result.face_areas, .degenerate_faces = result.degenerate_faces, .short_edges = result.short_edges, .boundary_edges = result.boundary_edges, .nonmanifold_edges = result.nonmanifold_edges, .inconsistent_edges = result.inconsistent_edges, .isolated_vertices = result.isolated_vertices, .duplicate_faces = result.duplicate_faces });
        },
        .collapse_connected => |r| {
            var result = try g.mesh_edit.collapseConnected(a, r.mesh, r.selected);
            defer result.deinit();
            try writeEdit(init, args[2], result, r.external_vectors);
        },
        .brush_stroke => |r| {
            var result = try g.brush.stroke(a, r.mesh, r.samples, r.settings);
            defer result.deinit();
            try write(init, args[2], .{ .mesh = result.owned.mesh, .before = result.before, .changes = result.changes, .sample_changes = result.sample_changes, .trace = result.trace });
        },
        .brush_replay => |r| {
            var result = try g.brush.replay(a, r.mesh, r.changes, r.redo);
            defer result.deinit();
            try write(init, args[2], .{ .mesh = result.mesh });
        },
        .attribute_edit => |r| switch (r.kind) {
            .split => {
                var result = try g.mesh_split.splitEdges(a, r.mesh, r.selected, r.factor);
                defer result.deinit();
                try write(init, args[2], .{ .mesh = result.owned.mesh });
            },
            .subdivide => {
                var result = try g.mesh_edit.subdivideQuads(a, r.mesh, r.selected);
                defer result.deinit();
                try write(init, args[2], .{ .mesh = result.owned.mesh });
            },
            .inset => {
                var result = try g.mesh_edit.insetFaces(a, r.mesh, r.selected, r.thickness);
                defer result.deinit();
                try write(init, args[2], .{ .mesh = result.owned.mesh });
            },
            .extrude => {
                var result = try g.mesh_edit.extrudeFaces(a, r.mesh, r.selected, r.translation, true);
                defer result.deinit();
                try write(init, args[2], .{ .mesh = result.owned.mesh });
            },
            .triangulate => {
                var result = try g.topology.triangulateConvex(a, r.mesh, r.selected);
                defer result.deinit();
                try write(init, args[2], .{ .mesh = result.owned.mesh });
            },
            .delete => {
                var result = try g.topology.deleteFaces(a, r.mesh, r.selected);
                defer result.deinit();
                try write(init, args[2], .{ .mesh = result.owned.mesh });
            },
        },

        .render_buffers => |r| {
            var result = try g.render.build(a, r.mesh, r.options);
            defer result.deinit();
            try write(init, args[2], .{ .vertices = result.vertices, .indices = result.indices, .draws = result.draws, .vertex_sources = result.vertex_sources, .index_corner_sources = result.index_corner_sources, .triangle_faces = result.triangle_faces, .attributes = result.attributes, .attribute_source_domains = result.attribute_source_domains, .weights = result.weights, .group_names = result.group_names, .material_names = result.material_names, .stride = @sizeOf(g.render.Vertex) });
        },

        .uv_cube => |r| {
            var result = try g.uv_ops.cubeProject(a, r.mesh, r.selected, r.size);
            defer result.deinit();
            try write(init, args[2], .{ .mesh = result.mesh });
        },
        .uv_unwrap => |r| {
            var result = try g.uv_ops.unwrapPlanar(a, r.mesh, r.options, r.padding);
            defer result.deinit();
            try write(init, args[2], .{ .mesh = result.mesh });
        },
        .uv_frames => |r| {
            const result = try g.uv_ops.frames(a, r.mesh);
            defer a.free(result);
            try write(init, args[2], .{ .frames = result });
        },

        .uv_analyze => |r| {
            var result = try g.uv_ops.analyze(a, r.mesh, r.options);
            defer result.deinit();
            try write(init, args[2], .{ .face_islands = result.face_islands, .island_count = result.island_count, .edges = result.edges, .edge_seams = result.edge_seams });
        },
        .uv_transform => |r| {
            var result = try g.uv_ops.transform(a, r.mesh, r.selected, r.settings);
            defer result.deinit();
            try write(init, args[2], .{ .mesh = result.mesh });
        },
        .uv_project => |r| {
            var result = try g.uv_ops.project(a, r.mesh, r.selected, r.frame);
            defer result.deinit();
            try write(init, args[2], .{ .mesh = result.mesh });
        },
        .uv_pack => |r| {
            var result = try g.uv_ops.pack(a, r.mesh, r.options, r.padding);
            defer result.deinit();
            try write(init, args[2], .{ .mesh = result.mesh });
        },
        .uv_sample => |r| {
            const result = try g.uv_ops.sample(a, r.mesh, r.points);
            defer a.free(result);
            try write(init, args[2], .{ .samples = result });
        },

        .transform => |r| {
            const positions = try g.mesh_ops.transform(a, r.mesh, r.selected, r.matrix);
            defer a.free(positions);
            try write(init, args[2], .{ .positions = positions });
        },
        .smooth => |r| {
            const positions = try g.mesh_ops.smooth(a, r.mesh, r.selected, r.factor, r.iterations, r.preserve_boundary);
            defer a.free(positions);
            try write(init, args[2], .{ .positions = positions });
        },
        .flatten => |r| {
            const positions = try g.mesh_ops.flatten(a, r.mesh, r.selected, r.origin, r.normal, r.factor);
            defer a.free(positions);
            try write(init, args[2], .{ .positions = positions });
        },
        .delete_faces, .triangulate => |r, tag| {
            var result = if (tag == .delete_faces) try g.topology.deleteFaces(a, r.mesh, r.selected) else try g.topology.triangulateConvex(a, r.mesh, r.selected);
            defer result.deinit();
            try write(init, args[2], .{ .mesh = result.owned.mesh, .vertex_sources = result.vertex_sources, .corner_sources = result.corner_sources, .face_sources = result.face_sources });
        },
        .adjacency => |r| {
            var result = try g.topology.adjacency(a, r.mesh);
            defer result.deinit();
            try write(init, args[2], .{ .edges = result.edges, .corner_edges = result.corner_edges, .edge_face_offsets = result.edge_face_offsets, .edge_faces = result.edge_faces, .vertex_offsets = result.vertex_offsets, .vertex_neighbors = result.vertex_neighbors, .vertex_face_offsets = result.vertex_face_offsets, .vertex_faces = result.vertex_faces });
        },
        .skin => |r| {
            try r.mesh.validate();
            if (r.mesh.group_names.len != r.parents.len) return error.InvalidSkeletonSize;
            const palette = try g.deform.evaluatePalette(a, r.parents, r.rest_local, r.pose_delta);
            defer palette.deinit(a);
            const morphed = try g.morph.compose(a, r.mesh.positions, r.layers);
            defer a.free(morphed);
            const positions = try g.deform.linearBlendSkinning(a, morphed, r.mesh.weights, palette.skin);
            defer a.free(positions);
            try write(init, args[2], .{ .positions = positions, .skin_matrices = palette.skin, .rest_world = palette.rest_world, .posed_world = palette.posed_world });
        },
        .skin_palette => |r| {
            const positions = try g.deform.linearBlendSkinning(a, r.positions, r.weights, r.matrices);
            defer a.free(positions);
            try write(init, args[2], .{ .positions = positions });
        },
        .morph => |r| {
            const positions = try g.morph.compose(a, r.base, r.layers);
            defer a.free(positions);
            try write(init, args[2], .{ .positions = positions });
        },
        .absolute => |r| {
            const positions = try g.morph.absolute(a, r.keys, r.time);
            defer a.free(positions);
            try write(init, args[2], .{ .positions = positions });
        },
        .weights => |r| {
            try r.mesh.validate();
            const weights = try g.weights.cleanup(a, r.mesh.positions.len, r.mesh.group_names.len, r.mesh.weights, r.settings);
            defer a.free(weights);
            try write(init, args[2], .{ .weights = weights });
        },
        .stroke => |r| {
            try r.mesh.validate();
            const transaction = try g.weights.stroke(a, r.mesh.positions.len, r.mesh.group_names.len, r.mesh.weights, r.hits, r.paint);
            defer transaction.deinit(a);
            try write(init, args[2], .{ .before = transaction.before, .after = transaction.after });
        },
        .bake => |r| {
            const composed = try g.morph.compose(a, r.base, r.layers);
            defer a.free(composed);
            const corrected = if (r.edit) |edit| try g.proportionalTranslate(a, composed, edit) else try a.dupe(g.Vec3, composed);
            defer a.free(corrected);
            const deltas = try g.morph.bakeDeltas(a, r.base, corrected);
            defer a.free(deltas);
            try write(init, args[2], .{ .positions = corrected, .deltas = deltas });
        },
        .split_edges => |r| {
            var result = try g.mesh_split.splitEdges(a, r.mesh, r.selected, r.factor);
            defer result.deinit();
            try write(init, args[2], .{ .mesh = result.owned.mesh, .vertex_interpolation = result.vertex_interpolation, .corner_interpolation = result.corner_interpolation, .face_sources = result.face_sources, .source_normals_invalidated = result.source_normals_invalidated });
        },
        .extrude_faces => |r| {
            var result = try g.mesh_edit.extrudeFaces(a, r.mesh, r.selected, r.translation, r.keep_base);
            defer result.deinit();
            try writeEdit(init, args[2], result, r.external_vectors);
        },
        .subdivide_quads => |r| {
            var result = try g.mesh_edit.subdivideQuads(a, r.mesh, r.selected);
            defer result.deinit();
            try writeEdit(init, args[2], result, r.external_vectors);
        },
        .weld_vertices => |r| {
            var result = try g.mesh_edit.weldVertices(a, r.mesh, r.pairs);
            defer result.deinit();
            try writeEdit(init, args[2], result, r.external_vectors);
        },
        .smooth_weights => |r| {
            const tx = try g.weights.smooth(a, r.mesh, r.settings);
            defer tx.deinit(a);
            try write(init, args[2], .{ .before = tx.before, .after = tx.after });
        },
        .sampled_stroke => |r| {
            const tx = try g.weights.sampledStroke(a, r.mesh, r.samples, r.brush);
            defer tx.deinit(a);
            try write(init, args[2], .{ .before = tx.before, .after = tx.after });
        },
        .collapse_edges => |r| {
            var result = try g.mesh_edit.collapseEdges(a, r.mesh, r.selected);
            defer result.deinit();
            try writeEdit(init, args[2], result, r.external_vectors);
        },
        .merge_distance => |r| {
            var result = try g.mesh_edit.mergeByDistance(a, r.mesh, r.selected, r.keepers, r.distance);
            defer result.deinit();
            try writeEdit(init, args[2], result, r.external_vectors);
        },
        .fill_hole => |r| {
            var result = try g.mesh_edit.fillHole(a, r.mesh, r.selected, r.attribute_face);
            defer result.deinit();
            try writeEdit(init, args[2], result, r.external_vectors);
        },
        .inset_faces => |r| {
            var result = try g.mesh_edit.insetFaces(a, r.mesh, r.selected, r.thickness);
            defer result.deinit();
            try writeEdit(init, args[2], result, r.external_vectors);
        },
    }
}

fn writeEdit(init: std.process.Init, path: []const u8, result: g.mesh_edit.Result, external_vectors: []const g.Vec3) !void {
    const mapped = if (external_vectors.len == 0) try init.gpa.alloc(g.Vec3, 0) else try result.vertex_map.vectors(init.gpa, external_vectors);
    defer init.gpa.free(mapped);
    try write(init, path, .{ .mesh = result.owned.mesh, .vertex_map = result.vertex_map, .corner_map = result.corner_map, .position_offsets = result.position_offsets, .face_sources = result.face_sources, .old_to_new = result.old_to_new, .source_normals_invalidated = result.source_normals_invalidated, .mapped_vectors = mapped });
}
