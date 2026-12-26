# Stick Man modeling

## start

Choose an unused workspace-relative path. Make a tapered branch, inspect its two control points and preview the silhouette.

```
model_new {"path":"sprout.stick","operations":[{"op":"add_point","as":"base","position":[0,0,0]},{"op":"add_point","as":"tip","position":[0.3,1,0],"size":[0.1,0.1,0.1]},{"op":"connect","endpoints":["@base","@tip"]},{"op":"rename_layer","point":"@base","name":"Stem"}]}
model_stats {"path":"sprout.stick"}
model_preview {"path":"sprout.stick","view":{"fit":true}}
```

Expect one connected object, two points and one edge. XYZ positions are meters with Y up. Size is width, height and depth. References like @tip last one batch. Use objects with name Stem to find the stored ID.

Ask modeling_guide for topic workflow, surfaces or timeline, or supply tool to see its exact schema.

## workflow

Call sessions to discover editors sharing through File → Share Live with MCP. Use the intended live: path directly. A file path edits the saved copy independently. Read model_info for the current revision. Keep using the same path.

Supply expected_revision and operations to model_stats and model_preview to evaluate a proposal privately. Stats measure rest point centers, excluding surface thickness. Omit output for inline previews. Send the reviewed batch to model_edit with the same guard. If the revision changed, inspect again before deciding what to apply.

A live batch is one undo step. Leave saving to the artist unless requested. For retry protection choose a unique mutation_id per live batch. Retry identical arguments including the original guard and operation field order. The editor retains 128 successful keyed edits until document replacement or sharing ends. A replay reports applied_revision alongside the current revision and model. Inspect before acting on an uncertain edit.

## timeline

Use timeline with the shared path and action inspect. Supply expected_revision for transport. Seek takes a one-based frame and pauses. Play resumes. Pause holds the pose. Stop returns to the playback range start. Rest displays the unposed model. Transport does not add undo steps.

Use model_preview with frame for a private sample. Author keys through model_edit operations. Position keys translate an object relative to rest. Bend keys use XYZ radians. Camera yaw and pitch use degrees. Model saves preserve the editable animation. Use model_export for GLB.

## surfaces

In regular mode use surface_create inside model_new or model_edit. Give it columns and rows (4–64), row-major local XYZ controls, optional origin position, rgb, steps (1–256 per axis) and an as name. The result is a point ID. The first and last controls in each direction provide cubic support. A flat XZ plane with 4 columns and 4 rows uses controls [column-1, 0, row-1] for zero-based indices. Its visible domain is the unit square.

Use surface_sample with path, point and uv to read rest position, du, dv and the unit normal dv × du. surface_attach takes point, group, uv and optional offset in meters along the normal. It snaps the rest pivot and translates the whole group. Optional child names a direct child of the given group. Replace the lattice or change tessellation with surface_update (point, controls or steps). Release with surface_detach (group). Nested attachments and attaching a surface to itself are unsupported. Use align_normal=true on surface_attach to tilt group +Y onto the normal before local motion. Use surface_key with point, frame and a complete absolute controls array. Keys interpolate linearly and hold at the ends. surface_unkey takes point and frame. Give surface_sample an optional frame to query the animated lattice. Keep ancestors shared for global motion. Keep the v9 project to edit keys. model_export writes animated GLB morphs and attachment transforms over the chosen export range, defaulting to the full timeline for keyed surfaces.
