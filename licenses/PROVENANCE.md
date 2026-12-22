# Provenance

Stick Man uses vendored Scoundrill Geometry and the mcp.zig JSON-RPC codec,
system GTK/Cairo and Zstandard, and Zig’s standard library.
This file records where and how component code was brought into the repo.

## `src/frame_timeline.zig`

- Origin: the Actamorph studio (`~/projects/cerebus`),
  `src/frame_timeline.zig`, copied at Cerebus commit `dccd20f`
  ("Share timeline gestures across Pose, Perform and Render and make marked
  ranges undoable").
- History: first extracted from the Pose editor as reusable drawing and hit
  testing at `2a5c5ab`; gesture sharing landed at `dccd20f`. Git logs record a
  sole author, `LynnColeArt`. Both components are proprietary to the same
  owner and the extraction is owner-approved; there are no third-party
  obligations on this file.
- Adaptations for Stick Man:
  1. Key markers use high-contrast diamonds. Both sides import a module named
     `gtk`. `build.zig` defines that module with
     `src/gtk.zig` as its root and adds it to both the `core` and `root`
     module import lists, so `src/gtk.zig` belongs to exactly one module.
  2. `src/gtk.zig` gained four declarations the widget needs
     (`cairo_fill`, `cairo_clip`, `cairo_set_font_size`, `cairo_show_text`),
     verified against the installed `/usr/include/cairo/cairo.h`.
  3. `src/c.zig` re-exports the `gtk` module through its existing shim
     (`pub const api = @import("gtk")`) instead of the previous file import.
  4. No other change: the six headless test blocks ride along verbatim.
- Verify:
  `diff ~/projects/cerebus/src/frame_timeline.zig src/frame_timeline.zig`
  should show the provenance comments and key marker drawing changes; and
  `git -C ~/projects/cerebus log --oneline -3 -- src/frame_timeline.zig`.
- The widget's ownership contract is unchanged: it does not own a clip, an
  edit history or a playback clock. The owning app provides those.

## `vendor/scoundrill-geometry` animation codec

The preview originally copied the animation codec at `9ec31f0`. The
vendor now tracks Scoundrill Geometry commit `0b45e98bef047bad341bc73b1b1ab98495015d70`.
The refresh replaces `src/gltf.zig` and `src/math.zig` with the canonical files.
`UPSTREAM.json` records the upstream hashes and the existing comment overrides.


## `vendor/mcp-codec`

The native MCP transport parses JSON-RPC with the MIT-licensed mcp.zig 0.0.6
codec. The two unmodified source files and their license are pinned in
`vendor/mcp-codec/UPSTREAM.txt`. Stick Man implements MCP version negotiation,
tools, and live subscriptions against its existing shared editor protocol.
