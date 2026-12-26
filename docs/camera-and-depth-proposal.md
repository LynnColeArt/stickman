# Camera manager and Underpaint handoff

**Design proposal.** The features below are pending. Start with one camera
that follows the viewport. Artists who never open the Camera tab keep
the current orbit, pan, zoom and fit controls.

## A shot in three actions

1. Frame the scene and press **C** with the viewport focused. This creates
   a named camera from the view and makes it active. The viewport can now
   orbit independently. The Camera tab shows a live, interactive preview of the shot.
2. At frame 1, press **Set Key**. Move to frame 48, navigate to the end
   composition and press **C**. On a keyed camera this records or replaces
   a key at the playhead. Choose **Smooth** on the first key for a dolly-like
   zoom. The first implementation uses orthographic projection.
3. At frame 49, snap a different composition and choose **Cut** on frame 48.
   The previous pose holds until frame 49. There are no intermediate views,
   even when a renderer samples fractional frames.

**C** always copies the viewport to the active camera in one undo step.
On an unkeyed camera it updates the static pose unless Auto Key is on.
**Shift+C** looks through the active camera without changing any keys.
**Follow Viewport** returns output control to the editor view while
retaining all cameras and tracks. Suppress shortcuts during text entry.

## Camera tab and playback

- Select Follow Viewport or a named camera. Provide New from View,
  Duplicate, Rename, Delete, Snap to View, Look Through and Set Key.
  Show frame guides, aspect ratio, output size, clipping distances and
  a preview. Deleting the active camera falls back to Follow Viewport.
- Expose position, orientation, orbit target and orthographic span.
  A single pose is authoritative. Derive the orbit target from pose and
  focus distance. Preserve Stick Man's current projection exactly when
  snapping, including its shorter-side zoom convention. Letterbox the
  preview when its aspect differs from the output. Add perspective and
  focal length in a later iteration.
- Store named cameras with stable IDs and a separate active-camera track.
  Switching IDs is always a cut. Within a camera, each key specifies the
  outgoing segment mode. Cut holds the left key, Linear uses linear
  translation and shortest-arc quaternion interpolation, and Smooth uses
  the same interpolation with eased time. Interpolate positive span in
  log space. Clamp before the first and after the last key.
- Put pose evaluation and projection in headless Zig shared by GTK, CLI,
  MCP and Underpaint. Use a separate camera revision to invalidate
  projections and depth while reusing generated geometry. Timeline pose
  and camera must use the same sample time. Keep editor navigation out of
  history. Camera edits participate in undo, redo and live revisions.
- Extend MCP model inspection and batched edits with camera creation,
  selection, pose, key and cut operations. Preview accepts an explicit
  camera ID or view override. A headless snap requires an explicit pose
  or a live viewport snapshot. Reject ambiguous requests.

## Interactive camera preview

Keep a resizable, aspect-correct monitor at the top of the Camera tab.
It follows the playhead while the artist navigates the main viewport.
Scrubbing cancels obsolete renders. Show a reduced-resolution pass during
a drag and replace it with a sharper image when the controls settle.
Scale blur radii with preview resolution. Offer three monitor modes.

| Mode | What the artist sees |
| --- | --- |
| Shot | Shaded color with the current focus and bokeh settings |
| Depth | Relief grayscale or Inlet false color with a distance readout |
| Focus | In-focus regions dark, near blur red and far blur blue |

Click a visible surface in any mode to focus there. Ignore background clicks.
Key the focus distance to pull focus between subjects without moving the
camera. Put focus distance, sharp-band width, near and far blur radius,
disk or hexagonal bokeh and focal-plane tilt below the monitor. Keep these
artistic controls independent of projection and clipping. Reuse the clean
color and depth buffers when only focus changes. Keep an original-view
toggle for comparing the effect. Do not bake false color into a depth map.

Use the same [Relief visualization module](https://github.com/LynnColeArt/underpaint/blob/8c63280cc03068c56244fe84c402da9d2e3db8d9/vendor/relief/UPSTREAM.md)
as Underpaint, with its palette notices. Feed it the renderer's depth.
Underpaint's [focus and bokeh kernels](https://github.com/LynnColeArt/underpaint/blob/8c63280cc03068c56244fe84c402da9d2e3db8d9/src/engine/spatial_kernels.zig#L89-L119)
apply the actual blur. Match their near/far weighting, alpha handling
and silhouette rejection. Test output parity on a shared fixture before
selecting a GPU path. Keep interactive display fitting separate from the
fixed calibration used for storage and export.

## Two video exports

Both commands open an MP4 save dialog. Use the project FPS, the entire
timeline including its last frame, and a constant output size. Allow an
explicit range override. Default to the project output size or a 1080p
frame preserving the selected aspect ratio. Preview the crop before export.
No intermediate PNG sequence or audio track is required.

| File menu command | Default source | Pixels in the MP4 |
| --- | --- | --- |
| **Export Depth Map…** | Active shot, or the viewport in Follow mode | Grayscale distance only. Near white, far and background black. |
| **Export Viewport Video…** | Current editor view even with a named camera active | The ordinary shaded scene, with object colors, animation and viewport background. |

Freeze the editor view at export start and let the scene animate beneath
it. Offer **Use active camera** on the color export for animated framing
and camera effects. Offer **Current viewport** on the depth export to
match a viewport clip. Remember the source and framing when exporting
a matching pair. Hide editor widgets, selection, grid, axes, bones,
guides and playback overlays in both. The viewport command never outputs
surface-normal vectors.

Depth export samples the clean geometry before shading or defocus.
Use a single linear near/far interval in camera space throughout the clip.
Allow inversion and a manual range. If requested, find a range by scanning
the whole clip once. Never stretch each frame independently. For normalized
depth d from zero near to one far, encode visible pixels as round(255 ×
(1 − d)) before video range conversion. Use neutral chroma. Preserve
sharp boundaries and omit all labels, color, side-by-side comparisons,
bokeh and focus markers. The MP4 is a visual conditioning signal. Keep
the lossless source maps for compositing.

Share one headless frame iterator, projection and raster pass. Feed one
frame at a time to an optional FFmpeg H.264 encoder with yuv420p, even
dimensions, explicit range metadata, constant frame rate and fast start.
Use a bounded queue and backpressure. Snapshot the scene before starting,
leave the editor playhead untouched, and publish the temporary file only
on encoder success. Cancellation, a missing encoder or a full disk must
leave an existing destination intact. Verify frame count, duration,
grayscale neutrality, endpoints and camera cuts by decoding both files.

## What Underpaint already does

At [Underpaint Studio 8c63280](https://github.com/LynnColeArt/underpaint/tree/8c63280cc03068c56244fe84c402da9d2e3db8d9),
[actor import](https://github.com/LynnColeArt/underpaint/blob/8c63280cc03068c56244fe84c402da9d2e3db8d9/src/engine/timeline.zig#L210-L224)
embeds the source, builds a layer and draws frame 1 with depth.
[Actor rendering](https://github.com/LynnColeArt/underpaint/blob/8c63280cc03068c56244fe84c402da9d2e3db8d9/src/engine/character.zig#L74-L118)
fits the model to a fixed front view. This loses the author's framing.
Depth alone cannot restore that composition or avoid rendering color.

## Save a reusable view

**Embed Underpaint view** on an explicit native save captures the current
frame, resolved camera and output dimensions. A follow-mode save freezes
the current view for handoff only. It leaves the editor in follow mode.
For animation the artist can pin a poster frame. Keep one color image
for immediate import and map depth at every timeline frame. Separate
the editable save from the potentially long full-resolution bake.

1. Persist camera settings and tracks in a new document schema only when
   needed. Keep derived images separate from editable scene data.
   The [v1 container](project-format.md) requires exactly one Zstd frame.
   Introduce a v2 envelope with a length-delimited project and optional,
   independently checksummed view sections. Validate sizes and offsets
   before allocating. Keep v1 reading and writing for compatible scenes.
   Plain JSON retains cameras and omits image caches.
2. Render color and depth from the same posed mesh and camera. Use a
   transparent RGBA poster and lossless linear float32 depth. Zero is near and one is far.
   Alpha distinguishes uncovered
   pixels from far geometry. Map Stick Man's larger-is-closer view Z to
   normalized distance using recorded clip planes. Resolve depth from the
   closest covered sample. Never apply gamma to depth.
3. Record dimensions, projection, frame, clip planes, depth convention,
   renderer version and a digest of the canonical scene plus render inputs.
   Reuse the cache only for an exact match. Keep it out of undo snapshots,
   recovery saves and dirty-state comparisons. Disk revisions continue to
   cover all published bytes. Save the editable project if cache creation
   fails, with a visible warning and no stale image.
4. Update Underpaint's [vendored Stick Man reader](https://github.com/LynnColeArt/underpaint/blob/8c63280cc03068c56244fe84c402da9d2e3db8d9/vendor/stickman/UPSTREAM.md)
   before enabling v2 saves by default. Respect its 16 MiB actor input cap
   and Stick Man's 32 MiB stored-file cap. Omit oversized caches and report
   when the source alone exceeds the import limit. Preserve the existing
   desktop-to-WASM path by passing only the decoded scene to the web player.
5. On import offer **Live Actor** and **Paint Snapshot**. The former uses
   the saved shot, embeds the editable source and evaluates its camera on
   playback. Apply Underpaint's canvas camera after actor projection.
   The latter opens a paintable layer with native depth and can skip mesh
   generation on a cache hit. If dimensions, pose or camera differ, render
   again from source. Keep legacy front framing available for old projects.

## Depth at every frame

Underpaint [stores a uniform or dense float32 base and changed 32 × 32
tiles](https://github.com/LynnColeArt/underpaint/blob/8c63280cc03068c56244fe84c402da9d2e3db8d9/src/engine/depth.zig#L472-L505).
Its [native project writer](https://github.com/LynnColeArt/underpaint/blob/8c63280cc03068c56244fe84c402da9d2e3db8d9/src/engine/project.zig#L270-L280)
uses lossless ZIP compression when smaller. Animated actors currently
[render their depth at the sampled pose](https://github.com/LynnColeArt/underpaint/blob/8c63280cc03068c56244fe84c402da9d2e3db8d9/src/engine/timeline.zig#L239-L248).
The following temporal extension is proposed for Stick Man.

- Sample every integer source frame, including holds. Start with the
  playhead and nearby frames for preview. A background bake fills the
  rest. Export renders any missing frame directly. Fractional poses
  require evaluation at that time, especially across cuts.
- Use a shared far plane for empty tiles, a scalar for constant tiles
  and a presence mask for partial coverage. Compare each tile with its
  predecessor. Reference identical tiles. For a changed tile compare raw
  float32, losslessly compressed samples and compressed bitwise XOR
  against the previous tile. Choose the smallest complete record.
  Benchmark Zstandard, already used in Stick Man, against DEFLATE.
- Write independent checkpoints at camera cuts and initially every 24
  frames. Start a new checkpoint sooner if a delta costs more than a
  fresh frame. Index frames by offset, size and checksum. Decode at most
  23 deltas for a seek. Keep a bounded working set of decoded tiles.
- Invalidate affected intervals when geometry, pose, visibility, framing,
  output dimensions or depth calibration change. Rebuild dependent deltas
  through the next checkpoint. Focus and palette changes reuse clean depth.
- Stream the bake into a local cache keyed to the saved scene. Embed the
  full track on an explicit save when it fits both readers' size budgets.
  Otherwise retain the poster, camera and editable animation in the file,
  with a clear status for the external cache. Underpaint can regenerate
  missing frames from the actor. A completed bake never overwrites a newer
  save. The standalone depth MP4 always covers every requested frame.
- Measure static holds, swaying branches, a moving camera, occlusion
  changes and a hard cut. Compare bytes, seek latency and peak RSS with
  independent compressed frames. Require bit-exact depth recovery before
  adopting temporal compression. A 1920 × 1080 float32 map alone takes
  7.91 MiB per frame, about 1.85 GiB for ten seconds at 24 fps.

## First acceptance scene

Use Forest Generation Lab's wave scene. Orbit away from a snapped view,
tween through the trees, cut to a close-up and save on the cut. Check the
two adjacent frames and a fractional frame before the cut in GTK, CLI,
MCP and Underpaint. Verify occlusion, transparent edges, haze direction,
aspect ratio and camera independence. Exercise a missing cache, a corrupt
cache, an oversized project, a resized canvas and v1 import. Measure
explicit save latency, file growth and peak RSS separately from GLB export.
