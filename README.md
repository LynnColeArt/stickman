# Stick Man

Stick Man is a 3D modeler and animation editor for Linux and Apple silicon Macs. Build a figure from points and branches, pose it on the timeline, and export an animated GLB.

[![Milo tips his top hat under the moon at frame 63, with the Point inspector on the right and the full timeline below](assets/timeline.png)](assets/timeline.png)

*The markers show keyframes. The orange bar sets the export range, here from frame 1 to 97.*

Stick Man 0.6.0 adds an embedded MCP modeling guide, private edit previews without files, and retry protection for shared edits. You can also duplicate groups and import editable projects. To work alongside a local MCP agent in the same editor, turn on **File → Share Live with MCP**. [Live editing setup](#edit-alongside-the-agent)

## Spline surfaces (source build)

Create, sculpt and key B-spline patches in the Surface inspector. Attach groups by UV and offset with optional normal alignment. The same operations are available over MCP. Animated surfaces use v9 projects and export to GLB as animated morph targets with skeletal attachment motion. [Editor and MCP example](docs/spline-surfaces.md)

## MCP gallery

These models were built, colored, and rendered through the MCP server. Click a preview for the full-size PNG or open the linked model in Stick Man.

| Lantern Jelly | Luna Moth | Orrery |
| :---: | :---: | :---: |
| [![Turquoise jellyfish with six ribbon-like tentacles and floating bubbles](assets/gallery/lantern-jelly.png)](assets/gallery/lantern-jelly.png) | [![Green luna moth with gold eyespots and long hindwing tails](assets/gallery/luna-moth.png)](assets/gallery/luna-moth.png) | [![Three colored orbital rings and moons around an orange sun](assets/gallery/orrery.png)](assets/gallery/orrery.png) |
| [Editable model](examples/gallery/lantern-jelly.stick.json) | [Editable model](examples/gallery/luna-moth.stick.json) | [Editable model](examples/gallery/orrery.stick.json) |

| Kettle for Two | Midnight Bonsai | Pocket Rocket |
| :---: | :---: | :---: |
| [![Jade teapot with gold inlay beside a steaming cup](assets/gallery/kettle-for-two.png)](assets/gallery/kettle-for-two.png) | [![A twisting bonsai with green foliage and peach blossoms under an amber moon](assets/gallery/midnight-bonsai.png)](assets/gallery/midnight-bonsai.png) | [![Retro cream and red rocket with a golden flame among stars](assets/gallery/pocket-rocket.png)](assets/gallery/pocket-rocket.png) |
| [Editable model](examples/gallery/kettle-for-two.stick.json) | [Editable model](examples/gallery/midnight-bonsai.stick.json) | [Editable model](examples/gallery/pocket-rocket.stick.json) |

## Animation gallery

Open an editable project and press Play to see the motion. Move the playhead to another frame and pose the figure to add a key. The orange bar selects the range for animated GLB export. To regenerate all three examples, run `stick-man --anim-demo DIR`.

| Walking Stickman | Swimming Fish | Swaying Tree |
| :---: | :---: | :---: |
| [![A stick figure mid-stride with swung arms and open legs](assets/gallery/stickman-walking.png)](assets/gallery/stickman-walking.png) | [![A fish with a raised dorsal fin at mid-wave](assets/gallery/fish-swimming.png)](assets/gallery/fish-swimming.png) | [![A young tree bending in the wind](assets/gallery/tree-swaying.png)](assets/gallery/tree-swaying.png) |
| [Editable model](examples/gallery/stickman-walking.stick.json) | [Editable model](examples/gallery/fish-swimming.stick.json) | [Editable model](examples/gallery/tree-swaying.stick.json) |
| [Animated GLB](examples/gallery/stickman-walking.glb) | [Animated GLB](examples/gallery/fish-swimming.glb) | [Animated GLB](examples/gallery/tree-swaying.glb) |

## Run on Linux

### Ubuntu 24.04 LTS (amd64)

Add the signed Kinetic Actor APT archive once per system. [Kinetic Actor APT archive](https://packages.kinetic.actor/)

```sh
sudo apt update
sudo apt install ca-certificates curl
sudo install -d -m 0755 /etc/apt/keyrings
sudo curl -fsSL https://packages.kinetic.actor/kinetic-actor-archive-keyring.gpg \
  -o /etc/apt/keyrings/kinetic-actor.gpg
sudo chmod 0644 /etc/apt/keyrings/kinetic-actor.gpg
printf '%s\n' 'deb [arch=amd64 signed-by=/etc/apt/keyrings/kinetic-actor.gpg] https://packages.kinetic.actor/ ./' \
  | sudo tee /etc/apt/sources.list.d/kinetic-actor.list >/dev/null
```

```sh
sudo apt update
sudo apt install stick-man
stick-man
```

You can also open **Stick Man** from the desktop application menu. Example projects are in `/usr/share/stick-man/examples`.

### Linux x86-64 archive

Download `stick-man-0.6.0-linux-x86_64.tar.gz` and `SHA256SUMS`. Verify the archive before extracting it. The executable uses the system GTK 3, Cairo and Zstandard libraries. [Stick Man v0.6.0 release](https://github.com/LynnColeArt/stickman/releases/tag/v0.6.0)

```sh
sha256sum --ignore-missing -c SHA256SUMS
```

Launch Stick Man from the extracted directory.

```sh
./stick-man
```

### Build from source

Install Zig **0.16.0**, `pkg-config`, and the GTK 3 and Zstandard development headers. On Debian and Ubuntu, install `pkg-config`, `libgtk-3-dev` and `libzstd-dev`. The source archive includes the geometry library. Once the toolchain and system packages are installed, you can build offline from this directory.

```sh
zig build -Doptimize=ReleaseSafe
./zig-out/bin/stick-man
```

## Run on macOS

Stick Man requires an Apple silicon Mac running macOS 26 Tahoe or later. The File, Edit, View, and Help menus are in the macOS menu bar. Use Command in place of Ctrl for the File and Edit shortcuts below.

### Apple silicon ZIP

Download `stick-man-0.6.0-macos-arm64.zip` and `SHA256SUMS-macos`. In the download directory, verify the ZIP and install the runtime libraries with Homebrew. [Stick Man v0.6.0 release](https://github.com/LynnColeArt/stickman/releases/tag/v0.6.0)

```sh
shasum -a 256 -c SHA256SUMS-macos
brew install gtk+3 librsvg shared-mime-info zstd
```

Extract the ZIP and open **Stick Man.app**. The app is ad hoc signed and has no Apple notarization. [Apple’s first-launch guidance](https://support.apple.com/en-us/102445)

### Homebrew

The formula builds Stick Man from the release source archive with Zig 0.16.0 and installs its runtime dependencies. For an existing installation, run `brew update && brew upgrade lynncoleart/tools/stick-man`. [Lynn Cole Art tap](https://github.com/LynnColeArt/homebrew-tools)

```sh
brew install lynncoleart/tools/stick-man
stick-man
```

If Homebrew reports that the Xcode Command Line Tools are missing, run `xcode-select --install`. The formula also installs an app bundle that you can open with `open "$(brew --prefix stick-man)/libexec/Stick Man.app"`. Examples are under `share/stick-man/examples` in the formula’s prefix.

### Package from source

To package a source checkout on Apple silicon, install Zig **0.16.0**, `pkgconf`, and the dependencies above, then run `tools/package-macos.sh VERSION`. The script builds the current Git commit.

## Make a figure

[![Milo before animation, with control points along his limbs, tail and cane and a point selected on his head](assets/editor.png)](assets/editor.png)

1. Start with the point in the viewport. Click **Create isolated point** to add another object. Press **E** to extend a limb or **B** to grow a branch. To try an existing model, choose **File → Open** and select [the example figure](examples/figure.stick.json).
2. Drag a joint to pose it. Use the **Point** inspector to set its width, height and depth in meters. In the viewport, the purple diamonds adjust height, the green squares adjust width, and the blue squares adjust depth. For a pointed tip, make the last joint smaller than its neighbor.
3. Drag the shaded body to move the whole connected figure. On a thin limb, **Shift-drag** any point or branch to pick up the whole figure. Add another isolated point to start a separate object.
4. Choose **File → Save** to keep an editable, compressed `.stick` project. Use **Save As** with a `.stick.json` filename for plain JSON. Choose **File → Export GLB** to write the surface mesh with its vertex colors.

GLB exports from the editor, CLI and MCP stream through a 64 KiB buffer
to a temporary file in the destination directory. The final name appears
only after the write succeeds. The mesh and animation data still occupy
memory during export. The GLB profile limits each file to 128 MiB.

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

For APT or Homebrew installations, use `stick-man` on your PATH and point it at an installed example or your own project file. In a source checkout, the executable is `./zig-out/bin/stick-man`. Run `zig build test` to check the document, surface generators, and GLB exporter.

## MCP server

Stick Man includes a native local MCP server in the editor executable. The editor, CLI, and MCP server run without Python, uv, a separate server download, or an initial dependency install.

Use the absolute path to the installed executable and an existing workspace directory in your MCP client configuration.

```json
{
  "mcpServers": {
    "stick-man": {
      "command": "/absolute/path/to/stick-man",
      "args": ["--mcp", "--workspace", "/absolute/path/to/model-workspace"]
    }
  }
}
```

For a package-manager install, `command -v stick-man` prints the executable path. The Apple silicon archive includes a `stick-man` link next to the app bundle. In a source checkout, use `zig-out/bin/stick-man` after building. Replace older `uv run .../stick-man-mcp.py` entries with this command.

Model and output paths are relative to the workspace. Parent directories must exist.

Start with `modeling_guide {}` for a runnable exercise. Ask for `{"topic":"workflow"}`, `{"topic":"timeline"}` or `{"tool":"model_edit"}` for the exact schema of a tool. The [guide](src/modeling.md) is also available at `stickman://guide/modeling`.

The catalog follows Underpaint Studio naming. Model calls correspond to Studio canvas calls, and shared controls use names such as `sessions`, `selection_set` and `timeline`. Earlier names such as `inspect_model` and `edit_model` and the old `revision` guard still work in direct calls. Clients that restrict calls to listed tools should use the names below.

| Tool | What it does |
| --- | --- |
| `modeling_guide` | Read the first exercise, a chapter or a tool schema |
| `model_stats` | Measure rest point bounds and count objects, points, edges, groups and keys, optionally after a proposed edit |
| `objects` | Find named objects and groups by substring |
| `selection_set` | Select a point or group, or clear the shared selection |
| `set_viewport` | Move the shared camera |
| `timeline` | Inspect, seek, play, pause, stop or return to rest in the shared editor |
| `model_new` | Save a new project, optionally applying an initial batch of operations |
| `model_info` | Read a project's points, branches, surface settings, and revision |
| `model_edit` | Apply an ordered batch using the latest revision returned for that project |
| `model_preview` | Return an inline PNG and optionally save it to `output` |
| `model_export` | Save a GLB with vertex colors |
| `project_new` | Start a new project in a shared editor |
| `project_open` | Open an existing project in a shared editor |
| `project_save` | Save the current shared project |
| `project_save_as` | Save to a new path or convert between project formats |
| `sessions` | Find documents that the editor is sharing |
| `model_wait` | Wait for a newer revision of a shared document |

### Edit alongside the agent

In Stick Man, turn on **File → Share Live with MCP** for the current document. Sharing is local to your user account. Ask the agent to call `sessions` and use the returned `live:` ID as the `path` for inspect, edit, preview, and export. A shared document can be untitled. Saved projects must be inside the server's workspace.

Changes from the agent appear in the viewport as one undo step per batch and stay in the editor until you save. The agent can read your changes as soon as you finish the gesture. It can subscribe to the returned resource URI in clients that support MCP subscriptions, or use `model_wait` with its last revision.

If you edit the document after the agent reads it, Stick Man refuses the stale batch. The agent can inspect again and decide what to reapply. Replacing the project invalidates prior revisions and retry receipts.

Pass the returned `revision` as `expected_revision` when changing a model or controlling the editor. Use the same guard on `model_stats`, `model_preview` and `model_export` to check the source snapshot. For `model_wait`, `revision` is the starting cursor.

For a live `model_edit`, supply a unique `mutation_id` of 1–96 UTF-8 bytes. After a lost reply, resend identical arguments including the original guard and field order. The editor remembers the last 128 successful keyed batches across client reconnects. A replay reports `replayed: true`, the original `applied_revision` and the current model and revision. Reusing a retained ID with different arguments fails. After eviction, document replacement or closing the shared session, inspect before retrying.

### Create a model with MCP

For example, call `model_new` with the following arguments to make a tapered limb.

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

Call `model_preview` with `{"path": "limb.stick.json", "output": "limb.png"}` or `model_export` with `{"path": "limb.stick.json", "output": "limb.glb"}`. Pass `"overwrite": true` to replace an existing PNG or GLB.

Positions are XYZ in meters with Y up. Point sizes are width, height, and depth. New models start with symmetry off and point IDs start at 1. In an existing project, added points are assigned IDs from the returned `model.next_id`. Branch operations identify branches by their two endpoint IDs. Tool discovery exposes the accepted operations and their fields. An invalid edit leaves the project untouched. If a revision is stale, inspect the project again before retrying. The desktop editor can open the same project files.

The interoperability tests use the Python MCP SDK as an independent client. They are development tools. Run `uv run tools/test-stick-man-mcp.py` for project operations and `xvfb-run -a uv run tools/test-stick-man-live-mcp.py` on Linux for the shared editor.

## License

Stick Man is released under the [MIT License](LICENSE). The distribution includes the notices for the [geometry library](vendor/scoundrill-geometry/LICENSE) and the [Zig runtime](licenses/zig.txt).
