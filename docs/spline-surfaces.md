# Spline surfaces and group attachments

Build the editor and MCP server from this checkout with Zig 0.16.0.
Use matching builds for shared sessions. Static surfaces use version 8.
Keyed surfaces and normal alignment require version 9.

In **Surface → Regular**, choose **Add spline plane** for a six-meter
square with a 9 × 9 control lattice. Use **Sculpt spline** to raise or
lower a region in meters. U and V are normalized patch coordinates.
The radius is in parameter space. A smooth falloff weights the controls,
so a small radius between controls can miss all of them.

Choose **Attach or detach group** to snap an existing group's pivot to a
surface sample. By default the group keeps its orientation. Check **Align group +Y** to tilt it with the slope. Offset moves it along the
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

## Animate the lattice

In **Sculpt spline**, set displacement to zero and click **Key frame 1**
to capture the starting lattice. Seek to frame 49 and key a displacement.
Seek to frame 97 and key the inverse displacement with the same center and
radius to close the loop. The object row shows the keys. **Remove key**
removes the key at the playhead. **Apply** edits the rest lattice only.

In MCP use `surface_key` with `point`, one-based `frame` and `controls`
to insert or replace an absolute local lattice. Use `surface_unkey` with
`point` and `frame` to remove it. Include `frame` in `surface_sample` to
evaluate the keyed lattice. Omit it to inspect the rest surface.

Playback linearly interpolates all XYZ coordinates between keys and holds
the first and last outside the keyed interval. Keep the lattice regular
throughout the motion. A fold that collapses a tangent can make a frame
undefined. The surface keeps its topology throughout playback.

Each attached pivot follows S(u,v) + offset × normal. Set `align_normal`
to true in `surface_attach` for the shortest rotation from +Y to the
analytical normal. At exactly −Y the rotation uses X. Local group motion
and branch bends run on top. Rest edits translate the subtree. Detaching
clears the constraint and leaves the rest placement. A coarse triangle
mesh can differ slightly from analytical contact.

Use a common parent for global transforms. Independent transforms on
the surface's ancestors do not propagate to the attached group. Bindings
cannot nest or contain a surface.

## Export an animated GLB

Choose **File → Export GLB** or call `model_export` with `path` and
`output`. A project with keyed surfaces uses the full timeline unless
you select a range. Both endpoints are sampled, including cuts between
keys. The first exported frame is time zero.

Each distinct lattice key time inside the range adds a morph target
shared by all surfaces. The exporter also includes the range endpoints.
Position changes reproduce the linear motion of the lattice. Normals
are sampled at the same times and interpolated by the viewer, so lighting
can differ between keys. Sparse targets omit unchanged vertices.
Existing shape tracks and skeletal wind share the same clip.

Normal-aligned groups and normal offsets are sampled at each moving
frame. Between frames the viewer interpolates the joint transforms.
GLB preserves playback. Keep the .stick project to edit bindings and
lattices. Scenes without patches still use v6/v7.

For large scenes, reduce tessellation or shorten the range if export
reports `SurfaceExportTooLarge`. Limits are 4,096 surface targets,
512 MiB of surface deltas starting at the first animated patch and one million additional attachment
sampling intervals. The codec and mesh also require working memory.
