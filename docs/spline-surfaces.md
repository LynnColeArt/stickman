# Spline surfaces and group attachments

Build the editor and MCP server from this checkout with Zig 0.16.0.
Both ends of a shared session must support version 8 projects.

In **Surface → Regular**, choose **Add spline plane** for a six-meter
square with a 9 × 9 control lattice. Use **Sculpt spline** to raise or
lower a region in meters. U and V are normalized patch coordinates.
The radius is in parameter space. A smooth falloff weights the controls,
so a small radius between controls can miss all of them.

Choose **Attach or detach group** to snap an existing group's pivot to a
surface sample. The group keeps its orientation. Offset moves it along the
surface normal. Sculpting again translates its rest geometry and pivots.
Detach keeps the current placement. Undo and redo include these operations.

## MCP

Call modeling_guide with topic surfaces for the built-in guide. The following
model_new arguments create a 4 × 4 lattice, a sphere and a persistent attachment.

```json
{
  "path": "patch.stick",
  "operations": [
    {"op":"surface_create","as":"ground","columns":4,"rows":4,"steps":32,
     "controls":[[-4,0,-4],[0,0,-4],[4,0,-4],[8,0,-4],
                 [-4,0,0],[0,1,0],[4,0,0],[8,0,0],
                 [-4,0,4],[0,0,4],[4,1,4],[8,0,4],
                 [-4,0,8],[0,0,8],[4,0,8],[8,0,8]]},
    {"op":"add_point","as":"ball","position":[0,0,0],"size":[0.4,0.4,0.4]},
    {"op":"create_group","as":"fruit","points":["@ball"],"name":"Fruit"},
    {"op":"surface_attach","point":"@ground","group":"@fruit","uv":[0.5,0.5],"offset":0.2}
  ]
}
```

- Call surface_sample with path, point 1 and uv [0.5,0.5]. The result
  includes the revision, rest position, du, dv and unit normal dv × du.
- For model_edit use the latest expected_revision. Send surface_update
  with point 1 and the full replacement controls, steps, or both.
  The lattice dimensions stay fixed. Use model_preview with the same
  operations to inspect the result before applying.
- surface_detach takes a group ID. surface_attach can additionally specify
  child, the unique name of a direct child of group. This lets a single
  transaction bind plants inside newly imported project wrappers.
- The surface origin is an isolated point. Move it with update_point,
  color it with set_object_color, or delete it with delete_point.
  Deleting it releases dependent attachments in place.

## Representation and limits

Each patch stores 4–64 control rows and columns in local XYZ, U fastest.
The uniform cubic basis uses one outer support control on either side.
For N evenly spaced controls the visible range runs from index 1 to N−2.
Tessellation uses 1–256 equal divisions per axis. For S divisions there
are (S+1)² vertices and 2S² triangles, subject to the scene triangle budget.
Open patches cannot be connected to branches, mirrored or fused. Each patch
uses one point, independent of the tessellation. Group joints still count.

Attachments are rest edits. Each change translates the bound subtree so
its pivot matches S(u,v) + offset × normal. The normal is analytical, so
contact with a coarse triangle approximation can differ slightly. Existing
animation runs afterward. This version has no per-frame lattice keys,
orientation tracking or constraint solver for separately animated ancestors.
Use a common parent when moving a patch and its plants together on the
timeline. Bindings cannot nest or contain a surface. GLB carries the
tessellated mesh and animation. Keep the .stick project for editable
lattices and attachments. Scenes without patches still use v6/v7.
