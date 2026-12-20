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

## Phase 2 — correct animated GLB interchange (release blocker)

The gallery's committed GLBs currently put animation samplers on the root
object, not in each animation object. The native decoder mirrors the mistake.
Passing the native encoder/decoder roundtrip cannot establish compliance.

Reproducible independent gate (uses the existing pinned validator environment
in Scoundrill Geometry, no new runtime dependency):

```sh
zig build
tools/validate-animation.sh zig-out/bin/stick-man \
  ../scoundrill-geometry/tools/asset-validation/check.mjs
```

Baseline, freshly generated with Stick Man at `029e8a7`, Khronos
`gltf-validator` 2.0.0-dev.3.10:

| Asset | Errors | Warnings |
| --- | ---: | ---: |
| Walk | 1 | 15 |
| Swim | 1 | 6 |
| Sway | 1 | 12 |

All three fail with `UNDEFINED_PROPERTY /animations/0` (required samplers
missing). The gate deliberately fails until the interchange implementation is
corrected; it does not alter the committed gallery. A clean schema report alone
will still not establish numerical playback parity.

- Extend/fix the canonical scoundrill-geometry interchange implementation,
  then vendor the verified change with provenance. Do not fork the GLB
  postprocessor in Stickman.
- Animation samplers belong to their animation; enforce per-animation channel
  target uniqueness, input bounds and output accessor shape/count.
- Animated joint nodes need TRS rather than matrix fields. Export local rest
  rotation composed with the authored bend, not the bend delta alone;
  verify virtual-root transforms against the same playback oracle.
- Emit one scalar weight output stream covering all morph targets per
  timestamp, not competing fixed-four-vector channels. Support the documented
  eight shapes or reject unsupported combinations explicitly.
- Define and test interpolation/loop export semantics and decoder ownership
  (preserve supported animation data or reject unsupported profiles explicitly).
- Inspect generated GLB with an independent Khronos validator; compare
  sampled world transforms and morph weights with editor playback; open
  walk, swim and sway in at least one independent consumer.
- Regenerate gallery GLBs only after verification; do not claim compatibility
  until independent acceptance passes.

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
