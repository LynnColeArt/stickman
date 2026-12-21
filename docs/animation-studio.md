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
Bend tracks and shape-weight tracks retain their own editable key diamonds.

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
The current document storage still limits control points, populated tracks,
and keys per track. Position tracks and export ranges are saved as v7.

## Phase 2 — animated GLB interchange

The export path supports linear joint rotation and up to eight shape targets.
Clips use seconds relative to the first exported frame. The exporter includes
the full keyed clip by default and samples inclusive boundaries when an export
range is set. It writes object translations alongside branch rotations and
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
