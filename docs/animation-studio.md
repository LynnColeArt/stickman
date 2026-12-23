# Animation studio: hardening and expansion

Status: work in progress. This is a delivery roadmap, not a declaration that
the existing prototype meets all acceptance criteria. The architectural
baseline is [animation.md](animation.md), including v6 and v7 compatibility.

## Goal

An artist can construct or open a figure, pose it, author a clip, preview the
animation in real time, save/reopen it, and export it to another application
without writing JSON. The MCP surface must ultimately support the same model
transactions and live feedback. The model/rig/pose separation stays intact:
animating a branch is not editing rest geometry.

## Phase 1 — complete the existing single-clip workflow

- [x] Make a first bend track from a selected viewport branch; edit an existing
  bend or shape-weight row at the chosen frame, not just copy a key.
- [x] Explicit loop enable/disable and frame entry beyond the existing keys.
- [x] Reject invalid key frame bounds; keep rig cache keyed by root as well as
  geometry revision and pose cache keyed by animation revision.
- [x] Stop playback and clear posed geometry on document replacement; update
  controls during generation and reset the local timeline on load/new.
- [x] Reject occupied-frame drops on the same track. Keep both keys and
  leave history and the saved state intact.
- [x] Exercise bend and shape-weight edits under GTK/Xvfb. Verify the
  document and sampled viewport positions after undo, redo, save and reopen.
- [ ] Expose root choice, interpolation, explicit track deletion and shape
  selection even with no keyed weight.
- [ ] Persist intended state only; audit undo/redo, dirty flags and live
  revisions. Guard invalid rig branches and shapes at the domain boundary,
  not only in the widget. Establish shape capture/restore workflow.
- [ ] Fix per-frame allocation and lazy bakes if profiling confirms the tick
  path performs either. Establish key-edit and playback latency baselines.

Acceptance: starting from an ordinary, unanimated editable figure, author a
two-key elbow bend and a shape weight track using the native controls. Scrub
and play both, create/remove a loop, undo/redo the edit, save, reopen and
reproduce the same pose at the same frame. No mesh generation on key-only
edits; no stale pose after same-frame key edits or root changes.

## Global timeline

The timeline spans the bottom of the editor. Each connected object has an
object layer, including single points. **Add object layer** creates an isolated
point. Expand the scene by adding objects or extending branches from their
points. Object rows show position keys and an overview of their branch keys.
Bend tracks and shape-weight tracks retain their own editable green keyframe circles.

Double-click an object, bend, or shape label to edit it in place. Press
**Enter** to apply the name or **Escape** to cancel. An empty name restores
the automatic label. Each rename is undoable. Labels can contain up to 64
UTF-8 bytes. Naming a layer saves its label in v7, even before its first key.

Click the ruler to seek. Use the frame field for distant frames, the bottom
scrollbar or page buttons for horizontal movement, and the vertical scrollbar
for more layers. **Play** changes to **Pause** during playback. Space toggles
playback when the viewport or timeline has focus.

Away from frame 1, viewport joint drags key a branch bend and surface drags
key the object's position. Shift-drag a joint to move its entire object.
Once a project has animation keys, those gestures also key the first frame.
Position fields key object movement while posing. Turn on **Edit rest** to
change the base model. A first drag later in time establishes a rest key at
frame 1, so the timeline interpolates to the new pose.

The orange bar starts at frames 1–40. Drag either handle, click inside the
orange strip to place the end handle, or edit **Export frames** and press Enter.
**All** uses the entire keyed clip. Export samples the boundary poses and
starts the clip at time zero. The playback loop remains independent.

Frame numbers use positive 32-bit integers and the visible grid is virtual.
Position tracks, groups and export ranges are saved as v7. Projects that
fit the original static profile still save as v6.

## Groups and recovery

Shift-click the names of objects or groups in the timeline, then choose
**Group** (Ctrl+G, or Command+G on Mac). Double-click a group label to
rename it and press Enter. The arrow folds its children. **Hide** affects
the viewport only. **Lock** protects the group and its members from direct
edits in both the editor and MCP. An unlocked ancestor can still move them.

Select the group row, choose a frame, then drag a member in the viewport
to key the entire group. The contextual controls show local translation,
XYZ rotation in degrees, uniform scale and the pivot, in XYZ order. Press
Enter on a pivot field to update the shared pivot. **Set key** stores a
transform at the playhead. A first key after frame 1 anchors the original
pose at frame 1. Select a child row to edit its own animation.

To move existing layers into a group, select the layers, Shift-click the
destination group last and choose **Edit → Move into selected group**.
**Move out of group** lifts selected siblings one level. **Ungroup**
(Ctrl+Shift+G or Command+Shift+G) dissolves the selected group. These
operations preserve the current world pose and the children's local keys.
Dissolving a group removes its own animated motion at other frames.
Undo restores it. GLB export includes group joints above the object joints.

The equivalent MCP operations are `create_group`, `update_group`,
`reparent`, `ungroup`, `set_group_key` and `remove_group_key`. For
example, with two ungrouped objects and no existing hierarchy, apply this
batch through `edit_model`.

```json
[
  {"op":"create_group","name":"Hat","points":[1]},
  {"op":"create_group","name":"Dancer","points":[2],"groups":[1]},
  {"op":"set_group_key","group":2,"frame":31,"position":[0,1,0],"scale":1.1},
  {"op":"set_group_key","group":1,"frame":16,"radians":[0,0,0.3]}
]
```

Use one point ID per connected object. Group IDs start at 1 and have
their own counter at `animation.hierarchy.next_id`. For existing work,
inspect the project to get IDs. Pass `frame` when moving members so the
pose is preserved at the desired frame. MCP rotations use radians.

Points, branches and timeline rows grow as you add them. Object and shape
rows are available before the first key. New points start in the same
position and size across existing shapes. Each shape stores a full copy
of the controls, so adding geometry also increases the snapshot size.

Object keys, bend keys, shapes, group layers and group transform keys
grow on demand. Undo and redo share a 128 MiB snapshot budget.
[Project files](project-format.md) support up to 64 MiB of decoded JSON
and 32 MiB in a compressed `.stick` file. Surface generation has separate
triangle and sampling budgets. Fused surfaces estimate visibility by
the nearest control point.

The editor atomically replaces a recovery copy after committed changes,
including undo, redo and live MCP edits. Copies sit under
`stick-man/recovery` in the user configuration directory. Each open
editor holds a separate lock. After a crash, the next launch opens one
available copy as an unsaved **Recovered project**. Save it under a new
name. Another launch can recover another interrupted window. The last
saved file is untouched. Saving, reverting to the saved state, or
deliberately discarding changes clears that editor’s recovery copy.
An unfinished gesture, an unconfirmed text field and the undo stack are
outside the recovery snapshot.

## Phase 2 — animated GLB interchange

The export path supports linear joint rotation and up to eight shape targets.
Clips use seconds relative to the first exported frame. The exporter includes
the default 40-frame export range or the selected inclusive boundaries.
It writes group transforms, object translations, branch rotations and
shape weights. Step and cubic tracks return `UnsupportedGltfInterpolation`. Mixed-axis bends are
subdivided to approximate the editor's linear Euler interpolation with
quaternions.

Run the independent development gates with Zig 0.16.0, the pinned Khronos
validator and Blender 4.5.11 LTS:

```sh
zig build
tools/validate-animation.sh zig-out/bin/stick-man \
  ../scoundrill-geometry/tools/asset-validation/check.mjs
blender -b --factory-startup --python-exit-code 1 \
  --python tools/verify-animation-blender.py -- zig-out/bin/stick-man \
  ../scoundrill-geometry/tools/asset-validation/check.mjs
```

The tiny rig checks an offset root, the rest rotation of a vertical branch,
a child joint, and skinned vertices. The two-shape fixture checks staggered
weight keys and evaluated vertices. Both check five times against analytic
expectations. The regenerated walk, swim, and sway each pass Khronos with
zero errors and warnings and import with actions in Blender. The old committed
gallery files predate the fix and fail Khronos validation. Regenerate them for
the release candidate.

## Phase 3 — armature editing and a usable timeline

- Rest geometry vs pose mode, visible derived hierarchy, bone selection,
  local-axis FK manipulator and explicit root control.
- Auto-key toggle: move a bone at a non-key frame to create a pose key;
  with auto-key off, treat the edit as a preview until explicitly keyed.
- Multiple selection, copy/paste, frame range actions, repeatable selection
  and undoable key gestures. Viewport interactions must never accidentally
  mutate rest geometry in pose mode.
- Explicit IK constraints and solver contract (including unreachable targets)
  after deterministic FK validation.
- Named clips and object/root transforms; define versioned migration,
  stable IDs and multi-object semantics before expanding the format.

## Phase 4 — studio features

- Camera tracks, object layers, Firewalker scripting seam, gesture/photo
  pose capture and blendshape authoring.
- MCP clip, bone, key and pose operations with revision conflict handling,
  atomic edits, feedback and real-time viewport updates. Share the same
  model validation and edit path as the native editor.
- Establish performance and memory budgets on representative rigs and
  extended sessions; measure before making claims. Preserve the native
  Zig architecture, self-contained builds and minimal binary footprint.

Each phase lands in independently testable commits. Release acceptance is
an independent consumer/workflow check, not a green unit test count alone.
