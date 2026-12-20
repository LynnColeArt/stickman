# Animation: timelines over generated figures

Status: design for review. No code in this slice. The agreed v1 deliverable is
on-screen loop playback with skinning plus animated GLB export; this document
records the model, the borrowed component, the file-format change and the test
plan before any of it is built.

## 1. Summary

Stick Man documents are points and edges — already skeletons. Animation derives
a bone tree from that edge graph, auto-weights the generated surface, and drives
it from a frame timeline: one bend channel per animated branch, one weight
channel per captured shape. Playback deforms the already-generated mesh with
linear-blend skinning and morph weights; full regeneration is the test oracle,
never the playback path. Export produces glTF 2.0 with a skin, morph targets and
animation samplers, so a walking figure can be opened in Blender unchanged.

Three acceptance scenarios: a stick man walks, a fish swims (spine bend chain),
a tree sways in the wind. One timeline, three rig topologies.

## 2. Principles

- Self-contained. Only Stick Man code and the vendored `scoundrill-geometry`
  module. No new build dependencies, no sibling checkouts, no runtime services.
- Control-level semantics. Bend channels and shapes are defined on the
  document, never on vertices. They survive regeneration and stay valid while
  the mesh is re-derived.
- Deterministic. Same document, same animation, same frame: same vertices.
  Every cache is keyed by revision exactly like the existing generation queue.
- Closed glTF profile. The encoder/decoder keeps rejecting what it does not
  understand; animation support extends the profile deliberately, in geometry,
  and the profile statement is updated there.
- The UI timeline is a view. It owns no clip, no edit history, no playback
  clock — the ownership contract the borrowed component already states.

## 3. The borrowed component: `frame_timeline.zig`

Copied near-verbatim from the Actamorph studio (`src/frame_timeline.zig`,
origin commit `dccd20f`, extraction from Pose recorded at `2a5c5ab`, gesture
sharing across Pose/Perform/Render at the tip). Both components are proprietary
to the same owner; git records sole authorship (`LynnColeArt`). Provenance goes
to `licenses/PROVENANCE.md` at copy time with the source commit hash.

What it provides:

| Part | Role |
| --- | --- |
| `Grid` | 1-based frame cells, gutter, page math, `frameAt`/`left` conversions |
| `Drag` | Scrub, key-drag, range-handle drag, edge auto-scroll state machine |
| `Track`, `Painter` | Row labels and Cairo painting of ruler, rows, ranges |
| `Range`, `cell`, `row_height`… | Geometry constants for hit testing |

What it deliberately does not provide: clip storage, key model, playback clock.
Those are the owner's job in every app that embeds it. Stick Man provides its
own (sections 5, 8, 10).

Adaptation required: the file imports a module named `gtk` whose top-level
symbols are plain `extern "c"` declarations — Stick Man's `src/gtk.zig` is
already that shape. Three declarations are missing there
(`cairo_fill`, `cairo_set_font_size`, `cairo_show_text`) and are added,
verified against installed GTK 3 headers like the rest of the file. The pure
logic (`Grid`, `Drag`, `rowAt`) is unit-tested headlessly; no GTK session is
needed for those tests.

## 4. Clock (`src/clock.zig`)

- `fps: u32 = 30`, frames are 1-based integers (`dccd20f` convention).
- `loop: ?FrameRange` where `FrameRange = { first: u32, last: u32 }`, inclusive.
- Ticks ride `g_timeout_add` at the fps interval; timestamps come from
  `g_get_monotonic_time` (already declared in `gtk.zig`).
- `frame(seconds)` = `floor(seconds * fps) + 1`, clamped to the loop range;
  looping wraps `seconds * fps` modulo the inclusive range length before the
  `+1`. Exact wrap algebra is unit-tested (section 14).
- Editing the document pauses playback and preserves the playhead; it never
  destroys animation state.

## 5. Rig derivation (`src/rig.zig`)

- Input: `Document` edges. BFS from the smallest point id in each connected
  component; one bone per edge actually visited in that tree.
- Back-edges (cycles — the orrery's rings are real) contribute surface weights
  as fixed segments but receive no bend channel in v1.
- Multiple components: the largest component's tree is the exportable skin
  skeleton; smaller components stay rigid in v1. The single-root constraint of
  the glTF skin profile is the reason; revisiting costs nothing later.
- Bone local transform is a translation-only rest (`geometry.math.Mat4` from
  parent joint to child joint); `deform.worldTransforms` and
  `deform.evaluatePalette(parents, rest_local, pose_delta)` do the rest.
- Joint names are `b<point-id>` so `.stick.json`, glTF and test failures all
  refer to the same thing.
- Rig is recomputed only when the document revision changes; the derivation is
  pure and unit-tested for determinism.

## 6. Automatic skin weights (`src/rig_weights.zig`)

- For each generated vertex: weight for bone *k* =
  `falloff(distance(vertex, bone segment))`, falloff radius from the branch's
  point sizes. Keep the four largest influences, renormalize
  (`geometry.weights.Cleanup` semantics, no painting in v1).
- Pure function of (generated mesh, document). Cached per revision next to the
  mesh the way `ui.zig` already caches generation results.
- No weight mirroring in v1: symmetric documents already generate symmetric
  geometry, so symmetric weights fall out of symmetric distances.
- Rest pose must be identity: an unposed skeleton (all rest transforms) maps
  every vertex to itself exactly. This is the first oracle test.

## 7. Tracks and channels

- `bend` track — one per animated branch (edge `{a, b}`). Value is a local
  Euler XYZ rotation (radians) of the child joint inside the bone frame:
  rest X points along the branch, Z is the branch's rest "up" chosen by a
  document-stable rule (Z of the bone frame = normalized cross of branch
  direction with world +Y, degenerate handled by the fallback rule in code
  comments). Interpolation via `geometry.animation` (`step`/`linear`/`cubic`;
  default `linear`).
- `weight` track — one per shape (section 8). Value is `f32` clamped 0..1.
- No point-offset tracks in v1 (non-goal); bends and shape weights cover the
  three scenarios.
- Keys are sorted by frame. A track with no keys contributes its rest value
  (bend: identity, weight: 0). A one-key track is constant.

## 8. Shapes (blendshapes at the control level)

- A shape is `{ name, target }` where `target` is a full document snapshot of
  `points` and `edges` captured by the user at authoring time. Documents are
  capped at 128 points / 256 edges, so snapshots are trivial.
- Capture validation: topology must match the base document — same point
  count, same ids, same edges (`{a, b}` set equality). Only positions, sizes,
  negatives, colors and blends may differ. Capture rejects topology changes
  with a visible error instead of storing a shape that cannot be baked.
- Baking: generate the mesh with the shape's snapshot as the document, subtract
  the base generated positions. Baked deltas are cached per document revision —
  any structural edit invalidates and re-bakes through the existing async
  generation queue (with its cancel path). Baking is never on the playback
  thread.
- Composition during playback: `geometry.morph.Layer` per shape
  (`deltas`, `weight`) through `morph.compose`, **before** skinning
  (morph-then-skin, matching glTF).
- Export: shapes are glTF morph targets — `geometry.gltf.Asset.shapes` plus
  `shape_weights` already carries this; the animated part is the weight
  sampler channel (section 10).

## 9. Playback pipeline (`src/playback.zig`)

Per frame, in order:

1. Sample every track at the playhead (`geometry.animation.scalar`, loop-aware).
2. Build pose deltas for bend channels → `deform.evaluatePalette`.
3. Compose shape deltas at their sampled weights (`morph.compose`).
4. Skin the composed positions (`deform.skinInto`, scratch buffer from the
   cache).
5. Hand the posed positions to the viewport's existing draw path (it already
   swaps positions per generation job; this is the same shape of swap).

No allocation per frame beyond the two persistent buffers; caches are keyed by
(document revision, frame), because a same-revision same-frame pose is a pure
function.

## 10. Animated GLB export (upstream geometry, then vendor bump)

The canonical `scoundrill-geometry` repo gains a deliberate profile extension:

- `Asset.animations`: sampler/channel arrays. Channels target joint nodes
  (rotation, matching `pose_delta` sampling) and morph weights. Times in
  seconds float, values rotation quaternions or weight floats — the standard
  `KHR_animation_stack` subset, in the file's stated closed profile.
- Decode accepts and validates animations structurally (accessor bounds,
  channel target sanity) without applying them to nodes; a document with
  animations passes roundtrip. The profile README/`docs/` in geometry states
  the extension.
- Stick Man then refreshes `vendor/scoundrill-geometry` at the recorded commit
  and records the bump in `licenses/` and `PROVENANCE`.

Alternative rejected: writing animation JSON post-hoc against Stick Man's
encoded buffer. It forks knowledge of the private profile into a second place
and drifts the vendored library; the upstream change is smaller than the fork.

Export composition per figure: base mesh + `object-color` attribute (as today)
+ skin + morph targets + animation samplers derived from the same tracks as
playback (bends as quaternion samplers on joint nodes, shape weights as float
samplers). The exporter shares the sampling code in section 9; no second
interpretation of a track exists.

## 11. File format: `Disk` version 7

- `version: 7`. The optional key `animation` carries everything; a file with
  no `animation` key (all v6 files) decodes to a static document with default
  clock and no tracks, exactly as today.
- Shape of the new key:

```json
"animation": {
  "fps": 30,
  "loop": null,
  "root": null,
  "shapes": [
    { "name": "gill-flare", "target": { "points": [], "edges": [] } },
  ],
  "tracks": [
    { "kind": "bend",  "edge": [12, 13], "interp": "linear",
      "keys": [ { "frame": 1, "radians": [0, 0, 0] },
                { "frame": 30, "radians": [0, 0.4, 0] } ] },
    { "kind": "weight", "shape": "gill-flare",
      "keys": [ { "frame": 1, "weight": 0 },
                { "frame": 15, "weight": 1 } ] }
  ]
}
```

- `loop` is `{ first, last }` when looping; null means one-shot. `root` is an
  optional point-id override for rig derivation; null auto-derives (section 5).
- Bend tracks address the branch by `[a, b]` endpoint ids, the same addressing
  the `Edit.update_branch` variant already uses. Deleting a branch that a
  track references drops the track (documented, not an error); the ids stay
  stable otherwise because `next_id` never reuses.
- Decoder/validate rejects: duplicate shape names, duplicate frames in one
  track, non-monotonic or unsorted keys, weights outside 0..1, bend tracks on
  absent edges, tracks on edges of components outside the skin skeleton (v1:
  bend on a rigid component is a decode error) — every rejection is unit-test
  material.
- Migration ladder: versions 1–5 unchanged, version 6 parses as today plus an
  empty animation, version 7 is the new maximum. The existing test that
  asserts `{"version":7}` is `UnsupportedVersion` moves to `{"version":8}`.
- Undo: `History` records whole documents, so animation edits ride existing
  snapshot history unchanged; keyframe commits are single records (the
  timeline commits on release, per its contract).

## 12. UI (`src/animation_ui.zig`)

- New notebook page. Top: the `frame_timeline` drawing area — one row per
  bend track and one per weight track, ruler scrub, key drag, loop-range
  handles, edge auto-scroll, all from the borrowed component.
- Below: Play/Stop, Loop toggle, fps entry (default 30), Add key at playhead,
  Delete key, Capture shape (with name entry).
- Row height and gutter match the component's constants; the panel scrolls
  when tracks exceed the visible rows instead of resizing rows.
- The panel is disabled while the generation queue is unsatisfied (no cached
  mesh to skin) and enabled when the preview catches up, mirroring how the
  rest of the editor treats unsatisfied revisions.

## 13. MCP / live co-editing

v1 keeps live editing at the document level exactly as it is; animation state
is document state, so it is shared, but the wire contract gains no animation
verbs this slice. Playback is a local-UI concept. A follow-up can add
clip-level MCP verbs (author a swim cycle, read track lists) once the format
has settled across a release.

## 14. Tests (`zig build test`)

- `frame_timeline` pure: `Grid.page`, `frameAt` clamping, `Drag.frame` during
  drag vs release, `rowAt` boundaries, range handles via `Drag.range`.
- `clock`: frame rounding at boundary times, loop wrap algebra, one-shot clamp.
- `rig`: derivation determinism, cycle handling (orrery), two-component
  document picks the largest component, explicit `root` override wins.
- `rig_weights`: top-4 clamp, normalization sum, rest-pose identity (exact
  equality, no epsilon).
- `tracks`: step/linear/cubic sampling, empty and one-key tracks constant,
  loop-seam continuity (sample at `first` equals composition of `last` wrap),
  validation rejections from section 11.
- `shapes`: capture rejects topology change, bake determinism, revision
  invalidation rebuilds deltas once, compose ordering (morph before skin).
- `playback`: rest frame equals the generated mesh exactly; single-bone bend
  equals a rigid rotation of that bone's assigned surface; mid-document-edit
  pause preserves playhead and state.
- Format: v7 roundtrip with and without `animation`, v6 decode unchanged,
  version 8 now the unsupported sentinel (updated from the existing v7 test),
  `History` roundtrip with animation edits.
- GLB (after the geometry bump): animated GLB encode/decode roundtrip in
  geometry's own test suite, plus a Stick Man golden-file export checked with
  accessor-level assertions (not byte equality).
- UI smoke: extend `--ui-smoke DIR` to open the animation panel, scrub to a
  fixed frame, and capture the window; existing smoke runner already exercises
  native editor and window capture.

## 15. Slices, in order

1. Vendor the timeline component + provenance + gtk.zig additions + headless
   component tests. (No visible feature; the seam is honest.)
2. Clock + rig + rig weights + tracks (pure model), full test coverage from
   section 14. (Still no visible feature.)
3. Playback wired into the viewport with the rest-pose and bend oracles green.
4. Animation panel: scrub, play, loop; bend key editing.
5. Shapes: capture UI, baking, weight tracks, morph export path.
6. Geometry upstream: animation profile extension, vendor bump, animated GLB
   export CLI: `stick-man --export PROJECT GLB` gains animation when the
   document has tracks.
7. Demo gallery: walk/swim/sway example `.stick.json` models and renders.

Each slice ends committed and green; the next one starts from a clean tree.

## 16. Non-goals (v1)

Point-offset tracks, IK handles, spring/dynamic simulation, MCP clip authoring
verbs, animation import/retargeting, audio sync, sub-frame timing, weight
painting tools. Each gets its own review if it earns its way in.

## 17. Licensing

All involved components (`stickman`, `cerebus`/Actamorph, `scoundrill-geometry`)
are proprietary to the same owner with sole recorded authorship; the AGPL text
seen in some sibling files was characterized as a mistake and is a sibling
cleanup task, not a Stick Man constraint. The vendored component's provenance
(origin repo, commit, author, adaptation list) lives in
`licenses/PROVENANCE.md`.
