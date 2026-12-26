# Camera manager and Underpaint handoff

**Design proposal.** Both features are pending. Start with one camera
that follows the viewport. Artists who never open the Camera tab keep
the current orbit, pan, zoom and fit controls.

## A shot in three actions

1. Frame the scene and press **C** with the viewport focused. This creates
   a named camera from the view and makes it active. The viewport can now
   orbit independently. A live thumbnail shows what the camera sees.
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
For animation the artist can pin a poster frame. Store one image pair
per project, never a sequence on ordinary saves.

1. Persist camera settings and tracks in a new document schema only when
   needed. Keep the derived image pair separate from editable scene data.
   The [v1 container](project-format.md) requires exactly one Zstd frame.
   Introduce a v2 envelope with a length-delimited project and optional,
   independently checksummed view sections. Validate sizes and offsets
   before allocating. Keep v1 reading and writing for compatible scenes.
   Plain JSON retains cameras and omits image caches.
2. Render color and depth from the same posed mesh and camera. Use a
   transparent RGBA image and linear 16-bit grayscale depth, both losslessly
   compressed. Zero is near, 65535 is far. Alpha distinguishes uncovered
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

## First acceptance scene

Use Forest Generation Lab's wave scene. Orbit away from a snapped view,
tween through the trees, cut to a close-up and save on the cut. Check the
two adjacent frames and a fractional frame before the cut in GTK, CLI,
MCP and Underpaint. Verify occlusion, transparent edges, haze direction,
aspect ratio and camera independence. Exercise a missing cache, a corrupt
cache, an oversized project, a resized canvas and v1 import. Measure
explicit save latency, file growth and peak RSS separately from GLB export.
