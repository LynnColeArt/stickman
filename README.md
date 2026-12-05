# Stick Man

Stick Man is a native Linux 3D modeler for building figures from points and branches. Pose a limb by dragging its joints, give it a broad shoulder or a pointed tip, then export the colored surface as a GLB mesh.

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

## License

Stick Man is released under the [MIT License](LICENSE). The distribution includes the notices for the [geometry library](vendor/scoundrill-geometry/LICENSE) and the [Zig runtime](licenses/zig.txt).
