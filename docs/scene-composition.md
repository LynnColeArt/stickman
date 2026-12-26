# Reuse an object or project

Select an object or group by its timeline label, then click **Duplicate** or
choose **Edit → Duplicate** (Ctrl+D on Linux, Command+D on macOS). The new
copy is selected half a unit to the right in its parent's coordinates. A
point copies its entire connected object. A group copies every nested group
and object, including pivots, shapes and animation. Editing a copy leaves the
original alone.

Choose **File → Import Stick Man Project…** to bring a saved `.stick` or
`.stick.json` into the current document as one editable group. The group is
named after the file. The project remains usable if the source file moves.

- **Mesh only** uses the saved rest pose and skips shapes and animation keys.
- **Mesh and timeline** preserves keyframe numbers. The current project keeps
  its frame rate, loop and export range. A clip recorded at a different frame
  rate will play at a different speed.

Static projects go straight into the scene. One undo removes the import.
Surface settings apply to the whole document. Importing a fused project into
an ordinary one switches the scene to fused surfaces. Large ordinary scenes
can use fewer polygons to stay inside the triangle budget, including on export.
The generator counts the intermediate rings and spline grids first. Once the
joint boundaries are known, it can reserve the remaining vertices and triangles
or retry at lower detail before filling the branches. Retries leave the saved
quality settings and spline resolution unchanged.

Ordinary and fused shells must have exactly one reverse edge for every
directed triangle edge. Validation stores sorted outgoing neighbors and
compares each row with its incoming edges. For V vertices and C triangle
corners, nonempty shells require 4 × (C + 2V + 1) bytes of array storage.
Open spline grids are appended after this check.

## MCP

Use these operations in `model_edit` with the current revision as `expected_revision`, including
on a shared editor's `live:` path. Use the same batch in `model_preview`
to try it without committing. Import paths are relative to the MCP workspace.

```json
[
  {"op":"import_project","source":"Sunny.stick","mode":"mesh_and_timeline","as":"sunny"},
  {"op":"duplicate","group":"@sunny","offset":[4,0,0],"as":"copy"},
  {"op":"update_group","group":"@copy","name":"Sunny on the right"},
  {"op":"import_project","source":"Rocket.stick","mode":"mesh_only","offset":[0,5,0]}
]
```

For a single connected object use `{"op":"duplicate","point":7}`. Choose
exactly one of `point` or `group`. Both operations accept an optional
`offset` vector and an `as` reference for subsequent operations. Imported
groups default to the source coordinates. Each live batch is one undo step.
