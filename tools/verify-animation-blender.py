"""Check Stick Man GLB playback through Blender's public importer and depsgraph.

blender -b --factory-startup --python-exit-code 1 \
  --python tools/verify-animation-blender.py -- zig-out/bin/stick-man \
  ../scoundrill-geometry/tools/asset-validation/check.mjs
"""
import json
import math
import subprocess
import sys
import tempfile
from pathlib import Path

import bpy
from mathutils import Vector

FPS = 24
TOLERANCE = 2e-5
PIVOT = (2, 3, 0.5)


def edit(kind, **params):
    return {kind: params}


def fixture(binary, validator, folder, name, edits):
    request = folder / f"{name}-edits.json"
    project = folder / f"{name}.stick.json"
    glb = folder / f"{name}.glb"
    request.write_text(json.dumps([*edits, edit("set_frame_rate", fps=FPS)]))
    subprocess.run([binary, "--apply-edits", "-", request, project], check=True)
    subprocess.run([binary, "--export", project, glb], check=True)
    report = folder / f"{name}-validation.json"
    validation = subprocess.run(["node", validator, glb, report])
    if validation.returncode:
        if report.exists():
            print(json.loads(report.read_text())["issues"], file=sys.stderr)
        validation.check_returncode()

    bpy.ops.wm.read_factory_settings(use_empty=True)
    bpy.context.scene.render.fps = FPS
    bpy.context.scene.render.fps_base = 1
    result = bpy.ops.import_scene.gltf(filepath=str(glb), merge_vertices=False)
    assert result == {"FINISHED"} and bpy.data.actions, f"{name}: missing Blender actions"
    meshes = [obj for obj in bpy.context.scene.objects if obj.type == "MESH"]
    weighted = [obj for obj in meshes if obj.vertex_groups]
    mesh, = weighted or meshes
    return mesh


def gltf_point(point):
    return Vector((point.x, point.z, -point.y))


def sample(obj, frame):
    bpy.context.scene.frame_set(frame)
    evaluated = obj.evaluated_get(bpy.context.evaluated_depsgraph_get())
    mesh = evaluated.to_mesh()
    try:
        return [gltf_point(evaluated.matrix_world @ vertex.co) for vertex in mesh.vertices]
    finally:
        evaluated.to_mesh_clear()


def max_error(actual, expected):
    assert len(actual) == len(expected) and len(expected) > 0
    error = max((a - b).length for a, b in zip(actual, expected))
    assert error <= TOLERANCE, f"position error {error:g} > {TOLERANCE:g}"
    return error


def verify_rig(binary, validator, folder):
    elbow = (2, 4, 0.5)
    edits = [
        *(edit("add_point", position=p, size=(0.4, 0.4, 0.4))
          for p in (PIVOT, elbow, (3, 4.25, 0.5))),
        edit("connect", endpoints=(1, 2)),
        edit("connect", endpoints=(2, 3)),
        edit("set_animation_root", root=1),
        edit("set_bend_key", edge=(1, 2), frame=1, radians=(0, 0, 0)),
        edit("set_bend_key", edge=(1, 2), frame=25, radians=(0, 0, math.pi / 2)),
    ]
    obj = fixture(binary, validator, folder, "tiny-rig", edits)
    armature, = (candidate for candidate in bpy.context.scene.objects if candidate.type == "ARMATURE")
    assert armature.pose.bones["b2.3"].parent == armature.pose.bones["b1.2"]
    rest = [gltf_point(obj.matrix_world @ vertex.co) for vertex in obj.data.vertices]
    pivot = Vector(PIVOT)
    worst = 0
    for frame in (0, 6, 12, 18, 24):
        # A vertical root branch has local Z along world X. Rotating it
        # moves both branches as a rigid body about the translated root.
        angle = frame / FPS * math.pi / 2
        c, s = math.cos(angle), math.sin(angle)

        def rotate(point):
            x, y, z = point - pivot
            return pivot + Vector((x, c * y - s * z, s * y + c * z))

        worst = max(worst, max_error(sample(obj, frame), [rotate(p) for p in rest]))
        child_head = gltf_point(armature.matrix_world @ armature.pose.bones["b2.3"].head)
        worst = max(worst, max_error([child_head], [rotate(Vector(elbow))]))
    print(f"tiny-rig: {len(rest)} vertices and child joint at five times, max error {worst:g}")


def verify_shapes(binary, validator, folder):
    edits = [
        edit("add_point", position=(0, 0, 0), size=(1, 1, 1)),
        edit("update_point", id=1, position=(0.5, 0, 0)),
        edit("capture_shape", name="right"),
        edit("update_point", id=1, position=(0, 0, 0.25)),
        edit("capture_shape", name="forward"),
        edit("update_point", id=1, position=(0, 0, 0)),
        edit("set_weight_key", shape=0, frame=25, weight=0.8),
        edit("set_weight_key", shape=1, frame=13, weight=0.6),
        edit("set_weight_key", shape=1, frame=25, weight=0.2),
    ]
    obj = fixture(binary, validator, folder, "two-shape", edits)
    keys = obj.data.shape_keys.key_blocks
    rest = [gltf_point(obj.matrix_world @ vertex.co) for vertex in obj.data.vertices]
    worst = 0
    for frame, right, forward in ((0, 0, 0), (6, 0.2, 0.3), (12, 0.4, 0.6), (18, 0.6, 0.4), (24, 0.8, 0.2)):
        actual = sample(obj, frame)
        assert abs(keys["right"].value - right) <= TOLERANCE
        assert abs(keys["forward"].value - forward) <= TOLERANCE
        offset = Vector((0.5 * right, 0, 0.25 * forward))
        worst = max(worst, max_error(actual, [vertex + offset for vertex in rest]))
    print(f"two-shape: {len(rest)} vertices and both weights at five times, max error {worst:g}")


def main():
    binary, validator = (Path(arg).resolve() for arg in sys.argv[sys.argv.index("--") + 1:])
    print(f"Blender {bpy.app.version_string} ({bpy.app.build_hash.decode()})")
    with tempfile.TemporaryDirectory(prefix="stickman-animation-") as scratch:
        folder = Path(scratch)
        verify_rig(binary, validator, folder)
        verify_shapes(binary, validator, folder)


if __name__ == "__main__":
    main()
