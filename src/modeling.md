# Stick Man modeling

## start

Choose an unused workspace-relative path. Make a tapered branch, inspect its two control points and preview the silhouette.

```
model_new {"path":"sprout.stick","operations":[{"op":"add_point","as":"base","position":[0,0,0]},{"op":"add_point","as":"tip","position":[0.3,1,0],"size":[0.1,0.1,0.1]},{"op":"connect","endpoints":["@base","@tip"]},{"op":"rename_layer","point":"@base","name":"Stem"}]}
model_stats {"path":"sprout.stick"}
model_preview {"path":"sprout.stick","view":{"fit":true}}
```

Expect one connected object, two points and one edge. XYZ positions are meters with Y up. Size is width, height and depth. References like @tip last one batch. Use objects with name Stem to find the stored ID.

Ask modeling_guide for topic workflow or timeline, or supply tool to see its exact schema.

## workflow

Call sessions to discover editors sharing through File → Share Live with MCP. Use the intended live: path directly. A file path edits the saved copy independently. Read model_info for the current revision. Keep using the same path.

Supply expected_revision and operations to model_stats and model_preview to evaluate a proposal privately. Stats measure rest point centers, excluding surface thickness. Omit output for inline previews. Send the reviewed batch to model_edit with the same guard. If the revision changed, inspect again before deciding what to apply.

A live batch is one undo step. Leave saving to the artist unless requested. For retry protection choose a unique mutation_id per live batch. Retry identical arguments including the original guard and operation field order. The editor retains 128 successful keyed edits until document replacement or sharing ends. A replay reports applied_revision alongside the current revision and model. Inspect before acting on an uncertain edit.

## timeline

Use timeline with the shared path and action inspect. Supply expected_revision for transport. Seek takes a one-based frame and pauses. Play resumes. Pause holds the pose. Stop returns to the playback range start. Rest displays the unposed model. Transport does not add undo steps.

Use model_preview with frame for a private sample. Author keys through model_edit operations. Position keys translate an object relative to rest. Bend keys use XYZ radians. Camera yaw and pitch use degrees. Model saves preserve the editable animation. Use model_export for GLB.
