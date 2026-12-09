# Stick Man

Stick Man is a 3D modeler for Linux and Apple silicon Macs. Build figures from points and branches. Pose a limb by dragging its joints, give it a broad shoulder or a pointed tip, then export the colored surface as a GLB mesh.

![Stick Man’s viewport with two colored objects, height and width handles on the selected point, and the Point inspector](assets/editor.png)

## Run on Linux

Download and extract the Linux x86-64 archive from [Releases](https://github.com/LynnColeArt/stickman/releases). The executable uses the system GTK 3 and Cairo libraries. Launch Stick Man from the extracted directory.

```sh
./stick-man
```

### Build from source

Install Zig **0.16.0**, `pkg-config`, and the GTK 3 development headers. On Debian and Ubuntu, the development packages are `pkg-config` and `libgtk-3-dev`. The source archive includes the geometry library. Once the toolchain and system packages are installed, you can build offline from this directory.

```sh
zig build -Doptimize=ReleaseSafe
./zig-out/bin/stick-man
```

## Run on macOS

The Apple silicon build requires macOS 26 Tahoe. Download the macOS archive from [Releases](https://github.com/LynnColeArt/stickman/releases), extract it, and install the runtime dependencies using Homebrew.

```sh
brew install gtk+3 librsvg shared-mime-info
```

Open **Stick Man.app** from the extracted folder. The File, Edit, and View menus are in the macOS menu bar. Use Command in place of Ctrl for the File and Edit shortcuts below.

To package a source checkout on Apple silicon, install Zig **0.16.0**, `pkgconf`, and the dependencies above, then run `tools/package-macos.sh VERSION`. The script builds the current Git commit.

## Make a figure

1. Click **Add isolated point** to place the first joint. Press **E** to extend a limb or **B** to grow a branch. To try an existing model, choose **File → Open** and select [the example figure](examples/figure.stick.json).
2. Drag a joint to pose it. Use the **Point** inspector to set its width, height and depth in meters. In the viewport, the purple diamonds adjust height, the green squares adjust width, and the blue squares adjust depth. For a pointed tip, make the last joint smaller than its neighbor.
3. Drag the shaded body to move the whole connected figure. On a thin limb, **Shift-drag** any point or branch to pick up the whole figure. Add another isolated point to start a separate object.
4. Choose **File → Save** to keep an editable `.stick.json` project. Choose **File → Export GLB** to write the surface mesh with its vertex colors.

### Viewport controls

| Gesture | Action |
| --- | --- |
| Drag a branch line | Move both endpoints together |
| Drag empty space | Orbit the camera |
| Right-drag · scroll · **F** | Pan · zoom · frame the figure |
| **Esc** during a drag | Cancel the edit |
| **Ctrl+Z** · **Ctrl+Shift+Z** | Undo · redo |

Use **Branch → Split branch** to insert a joint halfway along a limb. **Mirror Copy X** and **Mirror Copy Y** add a reflection to the same project and keep the original. Turn on **Mirror edits X** to edit paired limbs together.

### Surface modes

**Regular** wraps the connected branches in a continuous surface. Separate objects can cross and retain their own shapes. The [bend example](examples/regular-bend.stick.json) has a wide elbow and a narrow tip.

**Fused** joins overlapping volumes. Mark a point or branch negative to carve an opening, and adjust **Blend** to soften the rim. Open the [carved form](examples/carved-form.stick.json) to try it. Switch modes in the **Surface** inspector.

## Command line

From the binary package, render a preview or export a model without opening the editor.

```sh
./stick-man --render examples/regular-bend.stick.json bend.png
./stick-man --export examples/regular-bend.stick.json bend.glb
```

In a source checkout, the executable is `./zig-out/bin/stick-man`. Run `zig build test` to check the document, surface generators, and GLB exporter.

## MCP server

Stick Man includes a local stdio MCP server for creating and editing `.stick.json` models, rendering PNG previews, and exporting GLB meshes. Install [uv](https://docs.astral.sh/uv/getting-started/installation/) to run it. A source checkout needs the build described above. In the Linux archive, the server uses the included executable.

Add this entry to an MCP client's server configuration. Use absolute paths to the server script and an existing workspace directory.

```json
{
  "mcpServers": {
    "stick-man": {
      "command": "uv",
      "args": [
        "run", "/path/to/stickman/tools/stick-man-mcp.py",
        "--workspace", "/path/to/model-workspace"
      ]
    }
  }
}
```

Use `--binary /path/to/stick-man` to select a different build that includes MCP support. The first launch uses uv to install the server's Python dependencies. Model and output paths in tool calls are relative to the workspace, and their parent directories must already exist.

| Tool | What it does |
| --- | --- |
| `create_model` | Save a new project, optionally applying an initial batch of operations |
| `inspect_model` | Read a project's points, branches, surface settings, and revision |
| `edit_model` | Apply an ordered batch using the latest revision returned for that project |
| `render_preview` | Save a PNG and return the image inline |
| `export_glb` | Save a GLB with vertex colors |

For example, call `create_model` with the following arguments to make a tapered limb.

```json
{
  "path": "limb.stick.json",
  "operations": [
    {"op": "add_point", "position": [0, 0, 0], "size": [0.5, 0.4, 0.4]},
    {"op": "add_point", "position": [0.3, 0.8, 0], "size": [0.18, 0.22, 0.18]},
    {"op": "connect", "endpoints": [1, 2]}
  ]
}
```

Call `render_preview` with `{"path": "limb.stick.json", "output": "limb.png"}` or `export_glb` with `{"path": "limb.stick.json", "output": "limb.glb"}`. Pass `"overwrite": true` to replace an existing PNG or GLB.

Positions are XYZ in meters with Y up. Point sizes are width, height, and depth. New models start with symmetry off and point IDs start at 1. In an existing project, added points are assigned IDs from the returned `model.next_id`. Branch operations identify branches by their two endpoint IDs. Tool discovery exposes the accepted operations and their fields. An invalid edit leaves the project untouched. If a revision is stale, inspect the project again before retrying. The desktop editor can open the same project files.

Run `uv run tools/test-stick-man-mcp.py` after building to verify the MCP workflow over stdio.

### MCP gallery

These models were built, colored, and rendered through the MCP server. Click a preview for the full-size PNG or open the linked model in Stick Man.

| Lantern Jelly | Luna Moth | Orrery |
| :---: | :---: | :---: |
| [![Turquoise jellyfish with six ribbon-like tentacles and floating bubbles](assets/gallery/lantern-jelly.png)](assets/gallery/lantern-jelly.png) | [![Green luna moth with gold eyespots and long hindwing tails](assets/gallery/luna-moth.png)](assets/gallery/luna-moth.png) | [![Three colored orbital rings and moons around an orange sun](assets/gallery/orrery.png)](assets/gallery/orrery.png) |
| [Editable model](examples/gallery/lantern-jelly.stick.json) | [Editable model](examples/gallery/luna-moth.stick.json) | [Editable model](examples/gallery/orrery.stick.json) |

## License

Stick Man is released under the [MIT License](LICENSE). The distribution includes the notices for the [geometry library](vendor/scoundrill-geometry/LICENSE) and the [Zig runtime](licenses/zig.txt).
