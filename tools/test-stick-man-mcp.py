# /// script
# requires-python = ">=3.10"
# dependencies = ["mcp==1.30.0"]
# ///
"""End-to-end stdio test against a locally built Stick Man executable."""
import asyncio
import base64
import hashlib
import json
import os
from pathlib import Path
import shutil
import struct
from tempfile import TemporaryDirectory

from mcp import ClientSession, StdioServerParameters
from mcp.client.stdio import stdio_client
from mcp.types import ImageContent

ROOT = Path(__file__).resolve().parent.parent


async def check(workspace: Path) -> None:
    legacy = workspace / "legacy.stick.json"
    shutil.copyfile(ROOT / "examples" / "figure.stick.json", legacy)
    before = legacy.read_bytes()
    animated = workspace / "animated.stick.json"
    shutil.copyfile(ROOT / "examples" / "gallery" / "fish-swimming.stick.json", animated)
    animated_before = animated.read_bytes()
    animation = json.loads(animated_before)["animation"]
    packaged = ROOT / "stick-man"
    default = packaged if packaged.exists() else ROOT / "zig-out" / "bin" / "stick-man"
    binary = Path(os.environ.get("STICK_MAN_TEST_BINARY", default)).resolve()
    server = StdioServerParameters(command=str(binary), args=[
        "--mcp", "--workspace", str(workspace),
    ], env={"DISPLAY": "", "WAYLAND_DISPLAY": ""})

    async with stdio_client(server) as (reader, writer), ClientSession(reader, writer) as client:
        initialized = await client.initialize()
        assert initialized.capabilities.resources.subscribe
        assert {tool.name for tool in (await client.list_tools()).tools} == {
            "modeling_guide", "model_stats", "surface_sample",
            "model_new", "model_info", "model_edit", "model_preview", "model_export",
            "sessions", "model_wait", "set_viewport",
            "objects", "selection_set", "timeline",
            "project_save", "project_save_as", "project_new", "project_open",
        }

        async def call(tool: str, /, expected_error: str | None = None, **arguments):
            result = await client.call_tool(tool, arguments)
            if expected_error:
                assert result.isError and expected_error in str(result.content), result
            else:
                assert not result.isError, result
            return result

        assert "modeling_guide" in initialized.instructions
        guide = (await call("modeling_guide")).content[0].text
        resource = (await client.list_resources()).resources[0]
        assert guide in (await client.read_resource(resource.uri)).contents[0].text
        schema = (await call("modeling_guide", tool="model_preview")).structuredContent
        assert schema["inputSchema"] == next(t.inputSchema for t in (await client.list_tools()).tools
                                             if t.name == "model_preview")
        await call("modeling_guide", "Choose", topic="bad")
        for line in guide.split("```")[1].strip().splitlines():
            tool, arguments = line.split(" ", 1)
            result = await call(tool, **json.loads(arguments))
            if tool == "model_stats":
                stats = result.structuredContent
                assert (stats["points"], stats["edges"], stats["objects"]) == (2, 1, 1)
        # Spline edits are revision-guarded and preserve the attached rest pose.
        patch = "terrain.stick"
        net = [[u - 1, 0, v - 1] for v in range(4) for u in range(4)]
        built = (await call("model_new", path=patch, operations=[
            {"op":"surface_create", "columns":4, "rows":4, "controls":net, "as":"floor"},
            {"op":"add_point", "position":[0,0,0], "as":"root"},
            {"op":"create_group", "points":["@root"], "name":"Fern", "as":"plant"},
            {"op":"surface_attach", "point":"@floor", "group":"@plant", "uv":[0.5,0.5]},
        ])).structuredContent
        assert built["model"]["version"] == 8
        guard = dict(path=patch, expected_revision=built["revision"])
        sample = (await call("surface_sample", point=1, uv=[0,1], **guard)).structuredContent
        assert sample["sample"]["position"] == [0,0,1]
        assert sample["sample"]["normal"] == [0,1,0]
        await call("model_edit", "InvalidLattice", operations=[
            {"op":"surface_update","point":1,"controls":net[:-1]}], **guard)
        assert (await call("model_info",path=patch)).structuredContent == built
        raised = (await call("model_edit", operations=[
            {"op":"surface_update","point":1,"controls":[[x,1,z] for x,_,z in net]},
        ], **guard)).structuredContent
        assert raised["model"]["points"][1]["position"] == [0.5,1,0.5]
        await call("model_preview", path=patch, view={"fit":True})
        await call("model_export", path=patch, output="terrain.glb")
        moving = (await call("model_edit", path=patch, expected_revision=raised["revision"], operations=[
            {"op":"surface_key", "point":1, "frame":9, "controls":[[x,x,z] for x,_,z in net]},
            {"op":"surface_key", "point":1, "frame":1, "controls":net},
            {"op":"surface_attach", "point":1, "group":1, "uv":[0.5,0.5], "align_normal":True},
        ])).structuredContent
        assert moving["model"]["version"] == 9
        assert (await call("model_stats", path=patch)).structuredContent["keys"] == 2
        halfway = (await call("surface_sample", path=patch, point=1, uv=[0.5,0.5], frame=5)).structuredContent
        assert halfway["sample"]["position"] == [0.5,0.25,0.5]
        await call("model_export", "AnimatedSurfaceRequiresProject", path=patch, output="moving.glb")
        copied = (await call("model_new",path="garden-surface.stick",operations=[
            {"op":"add_point","position":[1,0,2]},
            {"op":"import_project","source":patch,"mode":"mesh_and_timeline","offset":[1,0,0]},
        ])).structuredContent["model"]
        assert copied["surfaces"][0]["point"] == 2
        assert [k["frame"] for k in copied["surfaces"][0]["keys"]] == [1,9]
        assert copied["animation"]["hierarchy"]["groups"][1]["attachment"]["point"] == 2

        inspected = await call("model_info", path=legacy.name)
        assert (await call("inspect_model", path=legacy.name)).structuredContent == inspected.structuredContent
        legacy_result = inspected.structuredContent
        assert legacy_result["model"]["version"] == 6 and legacy.read_bytes() == before
        await call("model_edit", path=legacy.name, revision=legacy_result["revision"], operations=[
            {"op": "update_point", "id": 6, "position": [-1.1, 0.5, 0]},
        ])
        migrated = json.loads(legacy.read_bytes())
        assert migrated["version"] == 6
        partner = next(point for point in migrated["points"] if point["id"] == 9)
        assert abs(partner["position"][0] - 1.1) < 1e-6

        path = "model.stick.json"
        created = await call("model_new", path=path, operations=[
            {"op": "add_point", "position": [0, 0, 0], "size": [0.5, 0.4, 0.6]},
            {"op": "add_point", "position": [0, 0.8, 0]},
            {"op": "add_point", "position": [0.5, 1.1, 0]},
            {"op": "connect", "endpoints": [1, 2]},
            {"op": "connect", "endpoints": [2, 3]},
        ])
        original_revision = created.structuredContent["revision"]
        assert created.structuredContent["model"]["next_id"] == 4
        assert created.structuredContent["model"]["version"] == 6
        await call("model_new", "already exists", path=path)
        await call("model_new", "workspace-relative", path="../outside.stick.json")
        file = workspace / path
        before = file.read_bytes()
        await call("model_edit", "Edit 2 (connect): InvalidEdge", path=path, expected_revision=original_revision, operations=[
            {"op": "update_point", "id": 2, "size": [0.5, 0.6, 0.4]},
            {"op": "connect", "endpoints": [2, 99]},
        ])
        assert file.read_bytes() == before
        updated = await call("model_edit", path=path, expected_revision=original_revision, operations=[
            {"op": "split_branch", "endpoints": [2, 1]},
            {"op": "update_branch", "endpoints": [4, 2], "scale": [0.8, 0.7]},
            {"op": "disconnect", "endpoints": [2, 3]},
            {"op": "delete_point", "id": 3},
            {"op": "set_object_color", "id": 1, "rgb": [0.2, 0.5, 0.9]},
            {"op": "set_surface", "mode": "fused", "cell_size": 0.06},
            {"op": "add_point", "position": [0, 0.45, 0]},
            {"op": "update_point", "id": 5, "size": [0.14, 0.14, 0.9], "negative": True},
        ])
        model = updated.structuredContent["model"]
        assert model["version"] == 6 and "animation" not in model
        assert [point["id"] for point in model["points"]] == [1, 2, 4, 5]
        assert model["points"][-1]["negative"] and model["generation"]["mode"] == "fused"
        await call("model_edit", "project has changed", path=path, expected_revision=original_revision, operations=[])
        inspected = await call("model_info", path=path)
        assert inspected.structuredContent == updated.structuredContent

        preview = await call("model_preview", path=path, output="preview.png")
        image = next(item for item in preview.content if isinstance(item, ImageContent))
        png = (workspace / "preview.png").read_bytes()
        assert image.mimeType == "image/png" and base64.b64decode(image.data) == png
        await call("model_preview", path=path, revision=None)
        files = set(workspace.iterdir())
        inline = await call("model_preview", path=path, expected_revision=inspected.structuredContent["revision"])
        assert next(i for i in inline.content if isinstance(i, ImageContent)).data == image.data
        assert set(workspace.iterdir()) == files
        assert png.startswith(b"\x89PNG\r\n\x1a\n")
        assert struct.unpack_from(">II", png, 16) == (1200, 900)
        await call("model_preview", path=path, output="right.png", view={"yaw": 90, "pitch": 0, "fit": True})
        await call("model_preview", path=path, output="guides.png", guides=True)
        assert (workspace / "right.png").read_bytes() != png
        assert (workspace / "guides.png").read_bytes() != png
        await call("model_preview", "validation error", path=path, output="invalid.png", view={"pitch": 91})
        assert not (workspace / "invalid.png").exists()
        await call("set_viewport", "live: ID", path=path, expected_revision=original_revision, view={"yaw": 90})
        revision = inspected.structuredContent["revision"]
        proposed = [
            {"op": "add_point", "as": "base", "position": [1.5, 0, 0]},
            {"op": "add_point", "as": "tip", "position": [1.5, 0.7, 0]},
            {"op": "connect", "endpoints": ["@base", "@tip"]},
            {"op": "rename_layer", "point": "@base", "name": "New prop"},
            {"op": "create_group", "as": "prop", "name": "New prop rig", "points": ["@base"]},
            {"op": "set_group_key", "group": "@prop", "frame": 5, "position": [0, 0, 0.5]},
        ]
        stats = (await call("model_stats", path=path, expected_revision=revision, operations=proposed)).structuredContent
        assert stats["proposed"] and stats["points"] == 6 and stats["groups"] == 1
        assert stats["point_bounds"]["max"][0] >= 1.5 and stats["revision"] == revision
        await call("model_stats", "changed", path=path, expected_revision="0" * 64)
        await call("model_export", "changed", path=path, expected_revision="0" * 64, output="stale.glb")
        assert not (workspace / "stale.glb").exists()
        await call("model_edit", "only one", path=path, revision=revision, expected_revision=revision, operations=[])
        await call("model_edit", "live:", path=path, expected_revision=revision, mutation_id="x", operations=[])
        original_bytes = file.read_bytes()
        await call("model_preview", path=path, output="proposal.png", expected_revision=revision, operations=proposed)
        assert (workspace / "proposal.png").read_bytes() != png
        assert file.read_bytes() == original_bytes
        await call("model_preview", "changed", path=path, output="invalid.png", expected_revision="0" * 64, operations=proposed)
        await call("model_edit", "UnknownReference", path=path, expected_revision=revision, operations=[
            *proposed, {"op": "delete_point", "id": "@missing"},
        ])
        assert file.read_bytes() == original_bytes
        await call("model_edit", "WrongReferenceKind", path=path, expected_revision=revision, operations=[
            *proposed, {"op": "delete_point", "id": "@prop"},
        ])
        assert file.read_bytes() == original_bytes
        named = await call("model_new", path="named.stick", operations=proposed)
        found = (await call("objects", path="named.stick", name="NEW PROP")).structuredContent
        assert found["revision"] == named.structuredContent["revision"]
        prop, obj = found["objects"]
        assert prop["kind"] == "group" and prop["keyframes"] == [1, 5]
        assert obj["kind"] == "point" and obj["group_path"] == ["New prop rig"]
        source_bytes = (workspace / "named.stick").read_bytes()
        scene = "garden.stick"
        composed = (await call("model_new", path=scene, operations=[
            {"op": "import_project", "source": "named.stick", "mode": "mesh_and_timeline", "as": "plant"},
            {"op": "duplicate", "group": "@plant", "as": "copy", "offset": [2, 0, 0]},
            {"op": "update_group", "group": "@copy", "name": "Second flower"},
            {"op": "import_project", "source": "named.stick", "mode": "mesh_only"},
            {"op": "duplicate", "point": 1, "as": "leaf"},
            {"op": "rename_layer", "point": "@leaf", "name": "New leaf"},
        ])).structuredContent
        hierarchy = composed["model"]["animation"]["hierarchy"]
        assert len(hierarchy["groups"]) == 6 and len(hierarchy["keys"]) == 4
        assert (await call("model_info", path=scene)).structuredContent == composed
        assert (workspace / "named.stick").read_bytes() == source_bytes
        await call("model_edit", "InvalidProjectPath", path=scene, expected_revision=composed["revision"], operations=[
            {"op": "duplicate", "point": 1},
            {"op": "import_project", "source": "../named.stick", "mode": "mesh_only"},
        ])
        assert (await call("model_info", path=scene)).structuredContent == composed
        await call("model_export", path=path, output="model.glb")
        glb = (workspace / "model.glb").read_bytes()
        assert struct.unpack_from("<4sII", glb) == (b"glTF", 2, len(glb))
        chunk_len = struct.unpack_from("<I", glb, 12)[0]
        asset = json.loads(glb[20:20 + chunk_len])
        assert "COLOR_0" in asset["meshes"][0]["primitives"][0]["attributes"]
        await call("model_export", "already exists", path=path, output="model.glb")
        assert (workspace / "model.glb").read_bytes() == glb
        await call("model_export", path=path, output="model.glb", overwrite=True)
        assert (workspace / "model.glb").read_bytes() == glb

        inspected = (await call("model_info", path=animated.name)).structuredContent
        assert inspected["model"]["version"] == 7
        assert inspected["model"]["animation"] == animation
        assert animated.read_bytes() == animated_before
        updated = (await call("model_edit", path=animated.name, expected_revision=inspected["revision"], operations=[
            {"op": "set_object_color", "id": 1, "rgb": [0.25, 0.5, 0.75]},
        ])).structuredContent
        assert updated["revision"] != inspected["revision"]
        saved = json.loads(animated.read_bytes())
        assert saved == updated["model"]
        assert saved["version"] == 7 and saved["animation"] == animation
        assert saved["points"][0]["color"] == [0.25, 0.5, 0.75]
        reopened = (await call("model_info", path=animated.name)).structuredContent
        assert reopened == updated
        await call("model_preview", path=animated.name, output="posed.png", frame=10)
        await call("model_preview", path=animated.name, output="animated.png")
        assert (workspace / "animated.png").read_bytes() != (workspace / "posed.png").read_bytes()
        assert (workspace / "animated.png").read_bytes().startswith(b"\x89PNG\r\n\x1a\n")
        await call("model_export", path=animated.name, output="animated.glb")
        glb = (workspace / "animated.glb").read_bytes()
        chunk_len = struct.unpack_from("<I", glb, 12)[0]
        asset = json.loads(glb[20:20 + chunk_len])
        assert asset["animations"][0]["channels"] and asset["animations"][0]["samplers"]

        # Author a timeline from scratch and check the saved native tracks.
        clip = "timeline.stick.json"
        keyed = (await call("model_new", path=clip, operations=[
            {"op": "add_point", "position": [0, 0, 0]},
            {"op": "add_point", "position": [0, 1, 0]},
            {"op": "connect", "endpoints": [1, 2]},
            {"op": "set_animation_root", "root": 1},
            {"op": "set_frame_rate", "fps": 24},
            {"op": "set_loop", "loop": {"first": 1, "last": 60}},
            {"op": "set_export_range", "range": {"first": 5, "last": 55}},
            {"op": "set_position_key", "point": 2, "frame": 60, "position": [1, 0, 0]},
            {"op": "set_bend_key", "edge": [1, 2], "frame": 5, "radians": [0, 0, 0.5]},
            {"op": "capture_shape", "name": "test"},
            {"op": "set_weight_key", "shape": 0, "frame": 5, "weight": 0.75},
            {"op": "rename_layer", "point": 2, "name": "Blue bell"},
            {"op": "rename_layer", "edge": [2, 1], "name": "Curl"},
            {"op": "rename_layer", "shape": 0, "name": "Pulsation"},
        ])).structuredContent
        assert keyed == (await call("model_info", path=clip)).structuredContent
        data = keyed["model"]["animation"]
        assert data["fps"] == 24 and data["loop"] == {"first": 1, "last": 60}
        assert data["export_range"] == {"first": 5, "last": 55}
        assert data["object_names"] == [{"point": 1, "name": "Blue bell"}]
        assert [t.get("label") for t in data["tracks"]] == [None, "Curl", "Pulsation"]
        tracks = {t["kind"]: t["keys"] for t in data["tracks"]}
        assert [k["frame"] for k in tracks["position"]] == [1, 60]
        assert tracks["bend"][0]["radians"] == [0, 0, 0.5]
        assert tracks["weight"][-1]["weight"] == 0.75
        await call("model_edit", "InvalidSelection", path=clip, expected_revision=keyed["revision"], operations=[
            {"op": "remove_position_key", "point": 1, "frame": 60},
            {"op": "set_position_key", "point": 99, "frame": 5, "position": [1, 0, 0]},
        ])
        assert keyed == (await call("model_info", path=clip)).structuredContent
        cleared = (await call("model_edit", path=clip, expected_revision=keyed["revision"], operations=[
            {"op": "remove_position_key", "point": 1, "frame": 60},
            {"op": "remove_position_key", "point": 2, "frame": 1},
            {"op": "remove_bend_key", "edge": [1, 2], "frame": 5},
            {"op": "remove_weight_key", "shape": 0, "frame": 5},
            {"op": "delete_shape", "index": 0},
            {"op": "set_animation_root", "root": None},
            {"op": "set_loop", "loop": None},
            {"op": "set_export_range", "range": None},
        ])).structuredContent
        data = cleared["model"]["animation"]
        assert data["export_full"] and "loop" not in data and "root" not in data
        assert data["tracks"] == [] and data["shapes"] == []

        grouped = (await call("model_edit", path=clip, expected_revision=cleared["revision"], operations=[
            {"op": "create_group", "name": "Hat", "points": [2]},
            {"op": "create_group", "name": "Kat", "groups": [1]},
            {"op": "set_group_key", "group": 2, "frame": 90, "scale": 1.25,
             "position": [0, 2, 0], "radians": [0, 0, 1]},
            {"op": "update_group", "group": 1, "name": "Top hat", "locked": True},
        ])).structuredContent
        hierarchy = grouped["model"]["animation"]["hierarchy"]
        assert hierarchy["members"] == [{"point": 1, "link": {"parent": 1}}]
        assert hierarchy["groups"][0]["link"]["parent"] == 2
        assert [key["frame"] for key in hierarchy["keys"]] == [1, 90]
        await call("model_edit", "GroupLocked", path=clip, expected_revision=grouped["revision"],
                   operations=[{"op": "update_point", "id": 1, "position": [1, 0, 0]}])
        await call("model_edit", "GroupCycle", path=clip, expected_revision=grouped["revision"], operations=[
            {"op": "update_group", "group": 1, "locked": False},
            {"op": "reparent", "groups": [2], "parent": 1},
        ])
        assert grouped == (await call("model_info", path=clip)).structuredContent
        moved = (await call("model_edit", path=clip, expected_revision=grouped["revision"], operations=[
            {"op": "update_group", "group": 1, "locked": False},
            {"op": "reparent", "points": [1], "parent": 2, "frame": 30},
            {"op": "ungroup", "group": 1, "frame": 30},
            {"op": "remove_group_key", "group": 2, "frame": 90},
        ])).structuredContent
        hierarchy = moved["model"]["animation"]["hierarchy"]
        assert len(hierarchy["groups"]) == len(hierarchy["keys"]) == 1
        assert hierarchy["members"][0]["link"]["parent"] == 2

        # Compressed snapshots expose the same structured data as JSON.
        native = "moon.stick"
        shot = (await call("model_new", path=native, operations=[
            {"op": "add_point", "position": [0, 0, 0]},
            *({"op": "capture_shape", "name": f"Blink {i}"} for i in range(10)),
            {"op": "set_weight_key", "shape": 9, "frame": 11, "weight": 1},
        ])).structuredContent
        raw = (workspace / native).read_bytes()
        assert raw.startswith(b"STICK") and shot["revision"] == hashlib.sha256(raw).hexdigest()
        assert shot == (await call("model_info", path=native)).structuredContent
        assert shot["model"]["animation"]["tracks"][0]["shape"] == "Blink 9"
        await call("model_new", "already exists", path=native)
        await call("model_new", "workspace-relative", path="../escaped.stick")
        await call("model_edit", "InvalidSelection", path=native, expected_revision=shot["revision"],
                   operations=[{"op": "delete_point", "id": 999}])
        assert (workspace / native).read_bytes() == raw
        result = (await call("model_edit", path=native, expected_revision=shot["revision"], operations=[
            {"op": "delete_shape", "index": 8},
            *({"op": "create_group", "name": f"Group {i}"} for i in range(40)),
            {"op": "reparent", "points": [1], "parent": 40},
            *({"op": "set_group_key", "group": 40, "frame": frame, "position": [0, 0.1, 0]}
              for frame in range(1, 601)),
        ])).structuredContent
        assert result == (await call("model_info", path=native)).structuredContent
        assert (workspace / native).read_bytes().startswith(b"STICK")
        assert len(result["model"]["animation"]["hierarchy"]["groups"]) == 40
        assert len(result["model"]["animation"]["hierarchy"]["keys"]) == 600
        await call("model_edit", "project has changed", path=native, expected_revision=shot["revision"], operations=[])
        await call("model_preview", path=native, output="moon.png")
        await call("model_export", path=native, output="moon.glb")
        assert (workspace / "moon.glb").read_bytes()[:4] == b"glTF"
        (workspace / "truncated.stick").write_bytes(raw[:-1])
        await call("model_info", "InvalidStickFile", path="truncated.stick")

        # Cross the old point boundary with independent tracks and a long first track.
        dense = (await call("model_new", path="many.stick.json", operations=[
            *({"op": "add_point", "position": [i / 4, 0, 0]} for i in range(160)),
            *({"op": "set_position_key", "point": i, "frame": 9, "position": [0, 1, 0]}
              for i in range(1, 161)),
            *({"op": "set_position_key", "point": 1, "frame": f, "position": [0, 2, 0]}
              for f in range(10, 180)),
        ])).structuredContent
        tracks = dense["model"]["animation"]["tracks"]
        assert len(dense["model"]["points"]) == len(tracks) == 160
        assert tracks[-1]["point"] == 160 and len(tracks[0]["keys"]) == 172
        assert dense == (await call("model_info", path="many.stick.json")).structuredContent


if __name__ == "__main__":
    with TemporaryDirectory() as directory:
        asyncio.run(check(Path(directory)))
    print("Stick Man MCP integration passed.")
