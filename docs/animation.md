# Animation: timelines over generated figures

The animation prototype is under hardening. See the
[Animation studio roadmap](animation-studio.md) for verified workflows and
remaining release gates.

## 1. Summary

Stick Man documents are points and edges — already skeletons. Animation derives
a bone tree from that edge graph, auto-weights the generated surface, and drives
it from a frame timeline: one bend channel per animated branch, one weight
channel per captured shape. Playback deforms the already-generated mesh with
linear-blend skinning and morph weights; full regeneration is the test oracle,
never the playback path. Export produces glTF 2.0 with a skin, morph targets and
animation samplers. The regenerated gallery imports with animation in Blender.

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
own (sections 5, 8, 9, 11).

Adaptation required: the file imports a module named `gtk` whose top-level
symbols are plain `extern "c"` declarations — Stick Man's `src/gtk.zig` is
already that shape, but it was a file import (`c.zig` shim) rather than a
build module, and a file may belong to only one module. `build.zig` therefore
defines a `gtk` module rooted at `src/gtk.zig` and adds it to both the `core`
and `root` module import lists (the studio solved this the same way). Four
declarations were missing there (`cairo_fill`, `cairo_clip`,
`cairo_set_font_size`, `cairo_show_text`) and are added, verified against the
installed `/usr/include/cairo/cairo.h` like the rest of the file. The pure
logic (`Grid`, `Drag`, `rowAt`) is unit-tested headlessly; no GTK session is
needed for those tests.

## 4. Clock (`src/clock.zig`)

- `fps: u32 = 30`, frames are 1-based integers (`dccd20f` convention).
- `loop: ?FrameRange` where `FrameRange = { first: u32, last: u32 }`, inclusive.
- Ticks ride `g_timeout_add` at the fps interval; timestamps come from
  `g_get_monotonic_time` (already declared in `gtk.zig`).
- Wrap algebra as built: playback starts at seconds = 0 on frame 1. Looping
  maps `seconds * fps` floor-mod the inclusive range length onto
  `[loop.first, loop.last]` — the seam instant wraps to `loop.first`, so
  `loop.last` is reachable as the instant before it. One-shot clamps to
  `[1, end]`, where `end` is derived from the deepest key and never
  serialized. Exact wrap algebra is unit-tested (section 15).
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
- Bone frames are full rigid rests, not translation-only. A bone's frame
  origin sits at the branch's parent-side joint — the pivot a bend swings, so
  the elbow bends the forearm; X points along the branch (parent → child); Z
  completes a right-handed frame against world +Y, with a document-stable
  fallback for near-vertical branches recorded next to the code; Y closes the
  right-handed triple. `rest_local` composes that child frame into the parent's
  frame — orientation plus translation. The bend eulers of section 7 are
  expressed in exactly this frame, and `deform.worldTransforms` /
  `deform.evaluatePalette(parents, rest_local, pose_delta)` consume it
  directly (deltas right-multiply `rest_local`).
- Joint names are `b<parent-point-id>.<child-point-id>` so sibling branches
  have distinct names in glTF.
- The rig is pure and recomputed only when the geometry revision changes
  (section 9); derivation is unit-tested for determinism.

## 6. Automatic skin weights (`src/rig_weights.zig`)

- For each generated vertex: weight for bone *k* =
  `falloff(distance(vertex, bone segment))`, falloff radius from the branch's
  point sizes. Keep the four largest influences, renormalize
  (`geometry.weights.Cleanup` semantics, no painting in v1).
- Pure function of (generated mesh, document). Cached per geometry revision
  (section 9) next to the mesh the way `ui.zig` already caches generation
  results.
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
- A position track translates a connected object relative to its rest
  position. Each isolated point can have its own position track.
- Keys are sorted by frame. A track with no keys contributes its rest value
  (bend: identity, weight: 0). A one-key track is constant. Looping is a hard
  snap at the seam: sampling at `loop.last` yields that key's value, and the
  next instant wraps to `loop.first` — authors key matching endpoint poses;
  the panel's loop handles make the seam visible.
- Position, bend and shape tracks share a dynamic key pool. Groups,
  group transform keys and captured shapes also grow on demand.
  Shape names accept up to 48 UTF-8 bytes.
  See [groups and recovery](animation-studio.md#groups-and-recovery).

## 8. Shapes (blendshapes at the control level)

- A shape is `{ name, target, digest }` where `target` is a full document
  snapshot of `points` and `edges` captured by the user at authoring time and
  `digest` is a Wyhash over the ordered control fields. Points and edges
  grow on demand. Adding geometry extends each target with the new rest
  controls. Removing geometry removes those controls from the targets.
  Both operations update the digest and preserve existing shape edits.
- Capture validation: topology must match the base document — same point
  count, same ids, same edges (`{a, b}` set equality). Only positions, sizes,
  negatives, colors and blends may differ. Capture rejects topology changes
  with a visible error instead of storing a shape that cannot be baked.
- Capture also requires ordinary generation mode. Fused blending and
  subtractive (negative) structures produce different mesh topologies from
  near-identical control graphs — field meshes have position-dependent vertex
  counts, and subtraction moves boundaries — so fused or negative shape
  targets reject at capture with a visible message. (Subtraction already
  requires fused mode in `validate`, so ordinary documents have no negative
  structures at all.) `geometry.morph.transfer` — barycentric delta transport
  across differing topologies — is the designed mechanism for a fused
  follow-up, not a v1 dependency.
- Morph correspondence contract: ordinary mode emits each point's sphere run
  and each branch's tube run contiguously, in document order, recording the
  boundaries in `Mesh.sources` (`Source { first_vertex, point }`). Run lengths
  depend on control-graph valence and generation settings (`segments`,
  `rings`), never on positions. Baking therefore guarantees correspondence by
  exact check: base and target generations must agree on total vertex count
  and on the entire `sources` boundary array, byte for byte. Any mismatch is
  a hard bake error (`error.CorrespondenceLost`), never silent garbage
  deltas.
- Baking: generate the mesh with the shape's snapshot as the document,
  subtract the base generated positions. Baked deltas are cached per
  (geometry revision, shape digest) — any control edit invalidates and
  re-bakes through the existing async generation queue (with its cancel
  path). As built: bakes happen at transport start and at the commit re-poses
  that introduce or stale a shape — synchronous, off the playback tick; the
  per-frame path only ever consumes baked entries. Baking is never triggered
  by pure playback (section 9).
- Composition during playback: `geometry.morph.Layer` per shape
  (`deltas`, `weight`) through `morph.compose`, **before** skinning
  (morph-then-skin, matching glTF).
- Export: shapes are glTF morph targets — `geometry.gltf.Asset.shapes` plus
  `shape_weights` already carries this; the animated part is the weight
  sampler channel (section 11).

## 9. Revision model

Two revision clocks: one queues, one caches. Moving a keyframe never triggers
mesh generation or blendshape re-baking.

- `geometry_revision` — bumped by control edits only: the existing `Edit`
  variants that change points, branches, colors or generation settings. The
  generation queue, the mesh cache, the rig, the skin weights and the shape
  bake caches all follow this clock.
- `animation_revision` — bumped by animation-state edits: track and keyframe
  changes, fps, loop range, root override, shape lists. It never launches a
  geometry generation job. Root overrides are an exception to rig/weight
  reuse: the rig cache includes the selected root. Shape list/digest changes
  can invalidate corresponding bakes.
- `commit()` classifies edits by variant (the Edit union's animation variants
  are a known set), so a keyframe move is a document mutation, a history
  record and a viewport redraw — nothing else. Only control edits go through
  `rebuild()`'s queue-and-invalidate path.
- Playback pose caches key on `(geometry_revision, animation_revision,
  frame)`; the skinned and morph scratch buffers are stable allocations
  re-run in place. Shape digest re-checking is free against the baked cache
  because the digest is store-time data, not a live hash of the document.
- Animation-only commits leave the panel interactive with no job underneath
  it; control edits keep the existing "Generating surface…" behavior and
  pause playback without destroying the playhead (section 4).

## 10. Playback pipeline (`src/playback.zig`)

Per frame, in order:

1. Sample every track at the playhead (`geometry.animation.scalar`, loop-aware).
2. Build pose deltas for bend channels → `deform.evaluatePalette`.
3. Compose shape deltas at their sampled weights (`morph.compose`).
4. Skin the composed positions (`deform.skinInto`, scratch buffer from the
   cache).
5. Hand the posed positions to the viewport's existing draw path (it already
   swaps positions per generation job; this is the same shape of swap).

No allocation per frame beyond the two persistent buffers; caches are keyed by
(geometry revision, animation revision, frame), because a same-revision
same-frame pose is a pure function.

## 11. Animated GLB export (upstream geometry, then vendor bump)

Stick Man exports through the vendored Scoundrill Geometry codec. The codec
owns clip-local samplers and accessors, combines shape tracks on a shared
time grid, and reads the animation back into the imported asset.

Stick Man composes the joint's local rest rotation with each authored bend.
It uses a synthetic skin root with a joint tree for each connected object.
An object with position keys gets a local translation channel above its
branches. Mixed-axis linear bends are sampled between authored keys for
quaternion playback. The orange export range defaults to frames 1–40 and trims and rebases the
clip. The playback loop controls the editor transport. See the [interchange gate](animation-studio.md#phase-2--animated-glb-interchange)
for the export subset and Blender verification.

## 12. Project file compatibility

The [native project format](project-format.md) stores the same JSON
schema inside a compressed `.stick` file. Choose `.stick.json` for
plain JSON or for an older reader. Both use these schema rules.

- Projects with default animation state, at most 128 points and at most
  256 branches save as v6 for Stick Man 0.3.0. Larger projects use v7,
  even with no animation. The editor reads both versions.
- Projects with tracks, captured shapes, a root override, a loop, or a
  nondefault frame rate save as v7. An export range preference also needs v7.
  Removing this state returns a project to v6 once its geometry fits.
- The v7 animation block:

```json
"animation": {
  "fps": 30,
  "loop": null,
  "root": null,
  "shapes": [
    { "name": "gill-flare", "digest": "…", "target": { "points": [], "edges": [] } },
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
- The `animation` key is written only when the state differs from its
  defaults, so static models keep clean file diffs; decode of an absent key
  restores those defaults exactly. Decode recomputes derived clock state but
  never prunes — dangling tracks are validation errors. Runtime edits prune
  instead (section 11 of this file's format rules; see `pruneAnimation`).
- Bend tracks address the branch by `[a, b]` endpoint ids, the same addressing
  the `Edit.update_branch` variant already uses. Deleting a branch that a
  track references drops the track (documented, not an error); the ids stay
  stable otherwise because `next_id` never reuses.
- Decoder/validate rejects: duplicate shape names, duplicate frames in one
  track, non-monotonic or unsorted keys, weights outside 0..1, bend tracks on
  absent edges, tracks on edges of components outside the skin skeleton (v1:
  bend on a rigid component is a decode error), and shape `digest` values
  that no longer match a recomputation over the target snapshot — hand-edited
  targets fail loudly instead of baking silent garbage. Every rejection is
  unit-test material.
- Migration ladder: versions 1–5 unchanged, version 6 parses as today plus an
  empty animation, version 7 is the new maximum. The existing test that
  asserts `{"version":7}` is `UnsupportedVersion` moves to `{"version":8}`.
- Undo and redo share a 128 MiB budget for independent document
  snapshots. A keyframe drag commits one record on release.

## 13. UI (`src/animation_ui.zig`)

As built for the playback slices:

- New inspector page. Top: the `frame_timeline` drawing area — one row per
  bend track (weight rows arrive with shapes), ruler scrub, key drag, loop
  range handled by dragging the strip's orange handles: a drag commits
  `set_loop` and thereby turns looping on; range previews live during the
  drag. Clicking a row selects it; clicking a key grabs it, and release
  commits the move as one atomic batch (remove at the old frame, set at the
  new) through the shared `commit` path, so history and the two clocks stay
  honest. Dragging the ruler scrubs the playhead; playing keeps the playhead
  in sync and repaints the strip each tick.
- The Loop checkbox explicitly creates or clears a loop. Range handles edit
  its inclusive bounds. The frame field can seek beyond the deepest key to
  author new keys; with a loop enabled it seeks inside the loop.
- Key selected branch creates a track using the selected viewport branch
  and the XYZ degree fields, unless the branch is outside the derived
  skeleton. Key row creates or replaces a key using the selected row's
  bend or weight fields. Row selection samples the current value into
  the fields. The key editor is an early numeric FK workflow, not a
  viewport bone manipulator.
- Transport row: Play / Pause, Stop (pauses, clears the pose and resets the
  playhead), Add key (keys the selected row's current sampled value at the
  playhead; a lone bend row is auto-selected), Delete key (exact frame at
  the playhead), and a frames-per-second entry that applies on Enter and
  restarts the tick when playing.
- The panel disables while the generation queue is unsatisfied, mirroring
  the rest of the editor's treatment of stale revisions.

## 14. MCP / live co-editing

Enable **File → Share Live with MCP** and use the `live:` path returned by
`sessions`. Read the revision and point IDs with `model_info`.
An `model_edit` batch is one undo step. The timeline shows new keys and the
viewport resamples the current frame, including after a surface rebuild.
**Edit rest** keeps the base figure visible. Playback controls stay local.

For example, this operation moves the object containing point 1 half a
meter up at frame 9. A new position track starts at rest on frame 1.

```json
{"op":"set_position_key","point":1,"frame":9,"position":[0,0.5,0]}
```

Position keys are XYZ offsets from rest. Bend keys take an edge and XYZ
radians. Weight keys take a zero-based shape index and a weight from 0 to 1.
All three support setting and removing keys. The same operations work on
saved projects. Use `set_loop` for playback and `set_export_range` for export.
Both ranges include the first and last frames.

Use `rename_layer` in an edit batch with exactly one target. For example,
the following operations label an object, a bend track and a shape-weight
track. An empty name restores the default label.

```json
[
  {"op":"rename_layer","point":1,"name":"Bell"},
  {"op":"rename_layer","edge":[20,21],"name":"Left tentacle"},
  {"op":"rename_layer","shape":1,"name":"Wink"}
]
```

Object names live in `animation.object_names` under the oldest point ID of
each object. Bend and weight tracks store their own optional `label`.
The underlying shape name stays available to animation and export.

### Live projects

Use **File → Share Live with MCP** or start the editor with `--share-live`.
Each command takes the `live:` path and the latest revision as `expected_revision`. It returns
the same session ID, an updated revision, the model, its workspace-relative
`file_path` when saved, and a `dirty` flag for unsaved work.

| Tool | Behavior |
| --- | --- |
| `project_save_as` | Write a new `.stick` or `.stick.json` at `file_path` and make it the current file. |
| `project_save` | Save the current file. If it changed on disk, save a copy with a new name. |
| `project_new` | Start a blank untitled project in the shared window. |
| `project_open` | Load an existing project from `file_path` in the shared window. |

Save changes before switching projects. Use paths inside the MCP workspace
with existing parent directories. MCP project switches reset history and the
playhead while keeping the live connection. Using New or Open from the File
menu ends document sharing.

## 15. Tests (`zig build test`)

- `frame_timeline` pure: `Grid.page`, `frameAt` clamping, `Drag.frame` during
  drag vs release, `rowAt` boundaries, range handles via `Drag.range`.
- `clock`: frame rounding at boundary times, loop wrap algebra, one-shot clamp.
- `rig`: derivation determinism, cycle handling (orrery), two-component
  document picks the largest component, explicit `root` override wins; bone
  frame reconstruction (X maps to the branch direction), the vertical-branch
  Z fallback, and a 90° bend producing the expected world rotation of that
  bone's surface.
- `rig_weights`: top-4 clamp, normalization sum, rest-pose identity (exact
  equality, no epsilon).
- `tracks`: step/linear/cubic sampling, empty and one-key tracks constant,
  loop-seam continuity (sample at `first` equals composition of `last` wrap),
  validation rejections from section 12.
- `shapes`: capture rejects topology change, fused and negative captures
  reject, `Mesh.sources` boundary equality holds across position edits
  (move, rotate, taper a branch), a forced source mismatch surfaces as
  `error.CorrespondenceLost`, bake determinism, compose ordering (morph
  before skin), digest recompute rejects mismatched targets.
- `revisions`: a keyframe move bumps only `animation_revision` with no
  queued generation job and no weights or bake invalidation; fps and loop
  edits queue nothing; a control edit bumps `geometry_revision`, queues
  generation and invalidates exactly the dependent caches.
- `playback`: rest frame equals the generated mesh exactly; single-bone bend
  equals a rigid rotation of that bone's assigned surface; mid-document-edit
  pause preserves playhead and state.
- Format: static v7 projects that fit the legacy limits save as v6.
  Animated v7 projects retain their settings and tracks through save/reopen
  and history. MCP integration inspects, edits, renders and exports both
  versions.
- GLB: animated encode/decode roundtrip in geometry's test suite, independent
  Khronos validation of generated demos, and analytic playback checks in Blender
  for a two-joint rig and two staggered morph tracks.
- UI smoke: extend `--ui-smoke DIR` to open the animation panel, scrub to a
  fixed frame, and capture the window; existing smoke runner already exercises
  native editor and window capture.

## 16. Slices, in order

1. Vendor the timeline component + provenance + gtk.zig additions + headless
   component tests. (No visible feature; the seam is honest.)
2. Two-revision model in `commit()` + clock + rig + rig weights + tracks
   (pure model), full test coverage from section 15. (Still no visible
   feature.)
3. Playback wired into the viewport with the rest-pose and bend oracles green.
4. Animation panel: scrub, play, loop; bend key editing.
5. Shapes: capture UI with mode restrictions, baking with `sources`-equality
   checks, weight tracks, morph export path.
6. Geometry upstream: animation profile extension, vendor bump, animated GLB
   export CLI: `stick-man --export PROJECT GLB` gains animation when the
   document has tracks.
7. Demo gallery: walk/swim/sway example `.stick.json` models and renders.

Each slice ends committed and green; the next one starts from a clean tree.

## 17. Non-goals (v1)

Point-offset tracks, IK handles, spring/dynamic simulation, MCP clip authoring
verbs, animation import/retargeting, audio sync, sub-frame timing, weight
painting tools, and fused/subtractive shape targets (deferred with
`morph.transfer` as the designed mechanism; section 8). Each gets its own
review if it earns its way in.

## 18. Licensing

All involved components (`stickman`, `cerebus`/Actamorph, `scoundrill-geometry`)
are proprietary to the same owner with sole recorded authorship; the AGPL text
seen in some sibling files was characterized as a mistake and is a sibling
cleanup task, not a Stick Man constraint. The vendored component's provenance
(origin repo, commit, author, adaptation list) lives in
`licenses/PROVENANCE.md`.
