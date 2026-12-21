# Animation studio: hardening and expansion

Status: work in progress. This is a delivery roadmap, not a declaration that
the existing prototype meets all acceptance criteria. The architectural
baseline is [animation.md](animation.md); the existing format is v7.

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
- [ ] Verify the new authoring smoke test end-to-end under a working GTK
  display. Current environment blocks Xvfb from establishing its listening
  socket; the smoke test compiled but could not run. Test mouse picking, editing, scrubbing, range handles, undo/redo,
  and screenshot layout; the callback test alone is not a usability test.
- [ ] Expose root choice, interpolation, explicit track deletion and shape
  selection even with no keyed weight; define collision handling for key moves.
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

## Phase 2 — animated GLB interchange

The export path supports linear joint rotation and up to eight shape targets.
Clips use seconds from the first authored frame of the timeline. The loop
range controls editor playback. The exporter holds late-starting tracks at
their first value from time zero, keeps the full keyed clip, and rejects step
and cubic tracks with `UnsupportedGltfInterpolation`. Mixed-axis bends are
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
