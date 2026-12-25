# /// script
# requires-python = ">=3.10"
# dependencies = ["mcp==1.30.0"]
# ///
"""Client-side interoperability checks against the native editor and MCP binary."""
import asyncio
import os
from pathlib import Path
import shutil
import subprocess
from tempfile import TemporaryDirectory

from mcp import ClientSession, StdioServerParameters, types
from mcp.client.stdio import stdio_client
from pydantic import AnyUrl

ROOT = Path(__file__).resolve().parent.parent


async def check(workspace: Path, binary: Path) -> None:
    fixture = os.environ.get("STICK_MAN_LIVE_FIXTURE")
    name = "scene.stick" if fixture and fixture.endswith(".stick") else "scene.stick.json"
    shutil.copyfile(fixture or ROOT / "examples/gallery/fish-swimming.stick.json", workspace / name)
    original = (workspace / name).read_bytes()
    notifications = asyncio.Queue()

    async def receive(message):
        if isinstance(message, types.ServerNotification):
            if isinstance(message.root, types.ResourceUpdatedNotification):
                notifications.put_nowait(str(message.root.params.uri))

    spec = StdioServerParameters(command=str(binary), args=["--mcp", "--workspace", str(workspace)])
    async with stdio_client(spec) as (reader, writer), ClientSession(
        reader, writer, message_handler=receive,
    ) as client:
        await client.initialize()

        async def call(tool, **args):
            result = await client.call_tool(tool, args)
            assert not result.isError, (tool, result.content)
            return result.structuredContent

        existing = {m["path"] for m in (await call("sessions"))["models"]}
        env = dict(os.environ, XDG_CONFIG_HOME=str(workspace / "config"), NO_AT_BRIDGE="1")
        (workspace / "config").mkdir()
        with (workspace / "editor.log").open("wb") as log:
            editor = subprocess.Popen([binary, "--share-live"], env=env, stdout=log, stderr=log)
            try:
                for _ in range(70):
                    models = (await call("sessions"))["models"]
                    new = [m for m in models if m["path"] not in existing]
                    if new:
                        assert len(new) == 1, "Multiple new live editors appeared"
                        break
                    assert editor.poll() is None, (workspace / "editor.log").read_text()
                    await asyncio.sleep(0.1)
                else:
                    raise AssertionError("The editor did not publish a live session")
                session = new[0]["path"]
                uri = AnyUrl(new[0]["resource_uri"])
                loaded = await call("project_open", path=session, expected_revision=new[0]["revision"], file_path=name)
                rev = loaded["revision"]
                await client.subscribe_resource(uri)
                actual_resource = await client.read_resource(uri)
                assert actual_resource.contents[0].mimeType == "application/json"

                if fixture:
                    found = await call("objects", path=session, name="Pip Tail")
                    tail = next(item for item in found["objects"] if item["kind"] == "group")
                    group = tail["id"]
                    if tail["name"] == "Pip Tail":
                        await call("set_viewport", path=session, expected_revision=rev, view={"yaw": 54, "pitch": 16, "fit": True})
                        selected = await call("selection_set", path=session, expected_revision=rev, kind="group", id=group)
                        assert selected["selection"] == {"group": group}
                        for _ in range(35):
                            result = await client.call_tool("timeline", dict(path=session, expected_revision=rev, action="seek", frame=138))
                            if not result.isError:
                                assert result.structuredContent["pose_frame"] == 138
                                break
                            assert "generating the surface" in str(result.content), result.content
                            await asyncio.sleep(0.2)
                        else:
                            raise AssertionError("The mesh was still pending")
                        await call("model_preview", path=session, output="side.png", frame=138,
                                   view={"yaw": 90, "pitch": 0}, expected_revision=rev,
                                   operations=[{"op": "set_group_key", "group": group, "frame": 138, "radians": [0, 0.1, 0.9]}])
                        assert (workspace / "side.png").read_bytes().startswith(b"\x89PNG")
                        after_preview = await call("model_info", path=session)
                        assert after_preview["revision"] == rev and after_preview["playhead"] == 138
                        assert after_preview["selection"] == selected["selection"]
                        assert not after_preview["dirty"]
                wait = asyncio.create_task(call("model_wait", path=session, revision=rev, timeout_seconds=5))
                await asyncio.sleep(0.15)
                state = await call("timeline", path=session, action="inspect")
                assert state["revision"] == rev and "model" not in state
                await call("timeline", path=session, action="rest", expected_revision=rev)
                assert (await call("timeline", path=session, action="stop", expected_revision=rev))["revision"] == rev
                edit = dict(path=session, expected_revision=rev, mutation_id="marker-1", operations=[
                    {"op": "add_point", "as": "marker", "position": [2, 2, 2]},
                    {"op": "rename_layer", "point": "@marker", "name": "Test marker"},
                ])
                applied = await call("model_edit", **edit)
                assert not applied["replayed"] and applied["applied_revision"] == applied["revision"]
                replay = await call("model_edit", **edit)
                assert replay["replayed"] and replay["revision"] == applied["revision"]
                conflict = await client.call_tool("model_edit", dict(edit, operations=[]))
                assert conflict.isError and "MutationIdConflict" in str(conflict.content)
                change = await asyncio.wait_for(wait, timeout=6)
                assert change["changed"] and change["model"]["revision"] == applied["revision"]
                assert await asyncio.wait_for(notifications.get(), timeout=4) == str(uri)
                assert (workspace / name).read_bytes() == original
                await client.unsubscribe_resource(uri)
                unchanged = await call("model_wait", path=session, revision=applied["revision"], timeout_seconds=0)
                assert unchanged == {"changed": False}
                await call("model_new", path="flower.stick", operations=[
                    {"op": "add_point", "position": [0, 0, 0]},
                    {"op": "set_position_key", "point": 1, "frame": 15, "position": [0, 1, 0]},
                ])
                composed = await call("model_edit", path=session, expected_revision=applied["revision"], operations=[
                    {"op": "import_project", "source": "flower.stick", "mode": "mesh_and_timeline", "as": "flower"},
                    {"op": "duplicate", "group": "@flower", "offset": [2, 0, 0]},
                    {"op": "import_project", "source": "flower.stick", "mode": "mesh_only"},
                    {"op": "add_point", "position": [3, 2, 0], "as": "marker2"},
                    {"op": "duplicate", "point": "@marker2", "as": "copy"},
                ])
                loaded = await call("model_info", path=session)
                async with stdio_client(spec) as streams, ClientSession(*streams) as peer:
                    await peer.initialize()
                    retry = (await peer.call_tool("model_edit", edit)).structuredContent
                    assert retry["replayed"] and retry["applied_revision"] == applied["revision"]
                    assert retry["revision"] == composed["revision"] and retry["model"] == loaded["model"]
                assert loaded["revision"] == composed["revision"]
                assert len(loaded["model"]["points"]) == len(change["model"]["model"]["points"]) + 5
                assert (workspace / name).read_bytes() == original
            finally:
                editor.terminate()
                await asyncio.to_thread(editor.wait, 8)


if __name__ == "__main__":
    package = ROOT / "stick-man"
    default = package if package.exists() else ROOT / "zig-out/bin/stick-man"
    binary = Path(os.environ.get("STICK_MAN_TEST_BINARY", default)).resolve()
    with TemporaryDirectory() as folder:
        asyncio.run(check(Path(folder), binary))
    print("Native live MCP transport, model waits, subscriptions, and edits passed.")
