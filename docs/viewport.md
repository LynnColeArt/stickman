# Checking a sculpt from more than one angle

The editor uses an orthographic camera. Orbit to check depth, pan to follow a feature, and zoom to inspect the silhouette. Dragging all the way to either pole gives a top or bottom view. The passive control structure is composited at 36% opacity. Selected controls and resize handles stay bright. Use **View → Show control structure** to hide the guides entirely.

During orbit, pan, zoom and playback the software renderer uses one sample per pixel. It restores four samples per pixel when motion stops. A lower sampling rate during movement leaves geometry, picking and exported meshes unchanged.

## Check privately with MCP

Use the editor binary and MCP script from the same build. For a quick depth check, call `render_preview` with each of the following inputs. Replace the path with a shared `live:` ID to check the open model. Use different output filenames or set `overwrite` to true when repeating a check.

```json
{"path":"scene.stick","output":"front.png","view":{"yaw":0,"pitch":0,"fit":true}}
```

```json
{"path":"scene.stick","output":"right.png","view":{"yaw":90,"pitch":0,"fit":true}}
```

```json
{"path":"scene.stick","output":"top.png","view":{"yaw":0,"pitch":90,"fit":true}}
```

Look for gaps between paws and props from the side, then check the spacing of the chairs around the table from above. Sample a particular animation frame to see whether the contact holds through a gesture.

```json
{"path":"scene.stick","output":"reaction.png","frame":138,"guides":true,"view":{"yaw":-35,"pitch":20,"target":[0,0.8,-1.4],"zoom":0.55}}
```

File previews start at the rest pose. Live previews use the camera and displayed pose from a single editor snapshot. The PNG is 1200 × 900, so framing can differ from a wider editor window. Guides are off by default. Preview overrides leave the user's camera and playhead in place.

## Move the shared camera

1. Call `inspect_model` on the shared ID. Keep its `camera` object if you want to restore the view.
2. Call `set_viewport` with that same `path`, the current model `revision`, and a `view` object like the ones above.
3. Call `render_preview` without a view override to inspect the new angle. To restore the original framing, pass the saved camera as `view`.

Yaw and pitch are absolute angles in degrees. Pitch runs from −90 to 90. The target is a world-space point with Y up. Smaller zoom values bring the camera closer, within 0.3 to 100. Omitted fields keep their current values. When `fit` is true the editor fits the model to the chosen angle, then applies any explicit zoom and target.

Camera movement does not dirty the project, add an undo step, change the model revision or notify document subscribers. The editor declines a camera request while a drag or dialog is active. Recheck the document if its revision changed.
