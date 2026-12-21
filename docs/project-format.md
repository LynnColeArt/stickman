# Stick Man projects

New saves default to `.stick`. To make an editable text copy, choose **File → Save As**
and use a name ending in `.stick.json`. Saving an existing JSON project keeps it in
JSON. Opening either format leaves the original file alone.

## Compatibility

Both formats carry the same [document schema](animation.md#12-project-file-compatibility).
The reader accepts schema versions 1–7. A static drawing with default animation
state, up to 128 points and up to 256 branches saves with schema v6.
Other drawings use v7, including projects with groups, named layers or keyframes.

For Stick Man 0.3.0, choose `.stick.json` and keep the drawing within the v6
profile. Older applications cannot read the compressed container. Renaming a
file does not convert it.

## MCP and the command line

Use either suffix with `create_model`, `inspect_model`, `edit_model`,
`render_preview`, `export_glb`, `open_project` and `save_project_as`.
The MCP server sends structured JSON for both formats. File revisions cover the
actual saved bytes. Inspect again after a conversion or an external change.
Live edits still use the shared editor's revision. Each batch is one undo step.
A live request can contain up to 256 KiB of JSON, including its envelope.

The native executable handles compression for the MCP server. Use a matching
executable and server script. The CLI can convert an existing project by
applying an empty edit list. Use a fresh destination name to keep the original.

```sh
printf '[]\n' > empty-edits.json
stick-man --apply-edits drawing.stick.json empty-edits.json drawing.stick
stick-man --apply-edits drawing.stick empty-edits.json drawing-copy.stick.json
stick-man --export drawing.stick drawing.glb
```

## Storage and recovery

Point, branch, track, keyframe, group and shape collections grow as needed.
Each captured shape includes a copy of the geometry controls. The editor
checks the encoded size before committing changes, so the project can be
saved and recovered. The file budgets are 64 MiB of decoded JSON and 32 MiB
for the complete compressed file. Mesh generation has separate work limits.

Undo and redo share a 128 MiB snapshot budget. When that budget fills, the
editor drops the snapshots farthest from the current edit. A new edit clears
redo. Each window keeps a separate recovery slot. New checkpoints use
compression. The recovery reader also accepts old JSON checkpoints and
keeps an existing slot's format until the document is saved.

## Container version 1

A 20-byte header precedes one Zstandard frame. Integers are little-endian.

| Offset | Bytes | Value |
| --- | --- | --- |
| 0 | 5 | ASCII `STICK` |
| 5 | 1 | Container version 1 |
| 6 | 1 | Codec 1 (Zstandard) |
| 7 | 1 | Reserved, zero |
| 8 | 8 | Decoded JSON length |
| 16 | 4 | CRC-32 of the decoded JSON |

The frame declares its content size. The reader checks both sizes, the file
budgets and the single-frame boundary before allocating the decoded buffer.
It then verifies the checksum and validates the document. The checksum detects
accidental damage. The container version is independent of the JSON version.

Builds use the system Zstandard library. Install `libzstd-dev` on Debian or
Ubuntu, or `zstd` with Homebrew on macOS. The Linux executable needs
`libzstd.so.1` at runtime.
