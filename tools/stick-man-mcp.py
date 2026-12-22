# /// script
# requires-python = ">=3.10"
# dependencies = ["anyio>=4.5,<5", "mcp==1.30.0", "pydantic>=2.11,<3"]
# ///
"""Local stdio MCP server for Stick Man."""
import argparse
import asyncio
import base64
from contextlib import asynccontextmanager, contextmanager, suppress
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import subprocess
from tempfile import TemporaryDirectory
from typing import Annotated, Any, Literal

from anyio import BrokenResourceError, ClosedResourceError
from mcp.server.fastmcp import FastMCP
from mcp.server.stdio import stdio_server
from mcp.types import ImageContent, TextContent
from pydantic import AnyUrl, BaseModel, ConfigDict, Field

PROJECT_SUFFIX = (".stick", ".stick.json")
PROJECT_LIMIT = 64 * 1024 * 1024
COMPRESSED_LIMIT = 32 * 1024 * 1024
PointId = Annotated[int, Field(strict=True, ge=1, le=2**32 - 1)]
ReferenceName = Annotated[str, Field(pattern=r"^[A-Za-z_][A-Za-z0-9_-]{0,63}$")]
BatchReference = Annotated[str, Field(pattern=r"^@[A-Za-z_][A-Za-z0-9_-]{0,63}$")]
EditId = PointId | BatchReference
Coordinate = Annotated[float, Field(strict=True, ge=-100, le=100)]
Dimension = Annotated[float, Field(strict=True, ge=0.04, le=6)]
Size = Annotated[tuple[Dimension, Dimension, Dimension], Field(description="Width, height, depth in meters")]
Position = Annotated[tuple[Coordinate, Coordinate, Coordinate], Field(description="X, Y, Z in meters, with Y up")]
Endpoints = Annotated[tuple[EditId, EditId], Field(description="The two point IDs, in either order")]
ColorChannel = Annotated[float, Field(strict=True, ge=0, le=1)]
Scale = Annotated[float, Field(strict=True, ge=0.1, le=3)]
Frame = Annotated[int, Field(strict=True, ge=1, le=2**32 - 1)]
Angle = Annotated[float, Field(strict=True, ge=-16, le=16)]
Offset = Annotated[float, Field(strict=True, allow_inf_nan=False)]
ShapeIndex = Annotated[int, Field(strict=True, ge=0, description="Zero-based index in animation.shapes")]


class Edit(BaseModel):
    model_config = ConfigDict(extra="forbid")


class AddPoint(Edit):
    op: Literal["add_point"]
    bind: ReferenceName | None = Field(None, alias="as", description="Reference this new ID later in this batch as @name")
    position: Position
    size: Size = (0.4, 0.4, 0.4)


class UpdatePoint(Edit):
    op: Literal["update_point"]
    id: EditId
    position: Position | None = None
    size: Size | None = None
    negative: bool | None = None


class DeletePoint(Edit):
    op: Literal["delete_point"]
    id: EditId


class Connect(Edit):
    op: Literal["connect"]
    endpoints: Endpoints


class SplitBranch(Edit):
    op: Literal["split_branch"]
    bind: ReferenceName | None = Field(None, alias="as", description="Reference this new ID later in this batch as @name")
    endpoints: Endpoints


class UpdateBranch(Edit):
    op: Literal["update_branch"]
    endpoints: Endpoints
    scale: Annotated[tuple[Scale, Scale], Field(description="Width and depth multipliers")] | None = None
    negative: bool | None = None


class Disconnect(Edit):
    op: Literal["disconnect"]
    endpoints: Endpoints


class SetObjectColor(Edit):
    op: Literal["set_object_color"]
    id: EditId
    rgb: Annotated[tuple[ColorChannel, ColorChannel, ColorChannel], Field(description="sRGB values from 0 to 1")]


class SetSurface(Edit):
    op: Literal["set_surface"]
    mode: Literal["ordinary", "fused"] | None = None
    symmetry: bool | None = None
    blend: Annotated[float, Field(strict=True, ge=0, le=0.5)] | None = None
    cell_size: Annotated[float, Field(strict=True, ge=0.005, le=0.5)] | None = None
    refine: bool | None = None


class FrameRange(BaseModel):
    model_config = ConfigDict(extra="forbid")
    first: Frame
    last: Frame


class CreateGroup(Edit):
    """Group whole connected objects or groups. Use hierarchy.next_id for the next ID."""
    op: Literal["create_group"]
    bind: ReferenceName | None = Field(None, alias="as", description="Reference this new ID later in this batch as @name")
    name: str
    points: list[EditId] = Field(default_factory=list)
    groups: list[EditId] = Field(default_factory=list)
    parent: EditId | None = None
    pivot: Position | None = None
    frame: Frame = 1


class UpdateGroup(Edit):
    op: Literal["update_group"]
    group: EditId
    name: str | None = None
    pivot: Position | None = None
    hidden: bool | None = None
    locked: bool | None = None


class Reparent(Edit):
    """Move objects/groups under parent (null for root), preserving the specified frame."""
    op: Literal["reparent"]
    points: list[EditId] = Field(default_factory=list)
    groups: list[EditId] = Field(default_factory=list)
    parent: EditId | None = None
    frame: Frame = 1


class Ungroup(Edit):
    """Dissolve one group at frame, keeping its children's own animation."""
    op: Literal["ungroup"]
    group: EditId
    frame: Frame = 1


class SetGroupKey(Edit):
    """One local transform key. XYZ Euler radians, uniform scale, relative translation."""
    op: Literal["set_group_key"]
    group: EditId
    frame: Frame
    position: tuple[Offset, Offset, Offset] | None = None
    radians: tuple[Offset, Offset, Offset] | None = None
    scale: float | None = Field(default=None, ge=0.001, le=1000)


class RemoveGroupKey(Edit):
    op: Literal["remove_group_key"]
    group: EditId
    frame: Frame


class RenameLayer(Edit):
    op: Literal["rename_layer"]
    name: str = Field(description="Timeline label, up to 64 UTF-8 bytes. Empty restores the default.")
    point: EditId | None = Field(default=None, description="Any point in the object to name")
    edge: Endpoints | None = Field(default=None, description="Existing bend row")
    shape: ShapeIndex | None = None


class SetFrameRate(Edit):
    op: Literal["set_frame_rate"]
    fps: int = Field(strict=True, ge=1, le=240)


class SetLoop(Edit):
    op: Literal["set_loop"]
    loop: FrameRange | None = Field(description="Inclusive playback range, or null to disable looping")


class SetExportRange(Edit):
    op: Literal["set_export_range"]
    range: FrameRange | None = Field(description="Inclusive export range, or null for the whole clip")


class SetPositionKey(Edit):
    op: Literal["set_position_key"]
    point: EditId
    frame: Frame
    position: tuple[Offset, Offset, Offset] = Field(description="Object offset from its rest position in meters, XYZ")


class RemovePositionKey(Edit):
    op: Literal["remove_position_key"]
    point: EditId
    frame: Frame


class SetAnimationRoot(Edit):
    op: Literal["set_animation_root"]
    root: EditId | None = Field(description="Root point ID, or null for automatic selection")


class SetBendKey(Edit):
    op: Literal["set_bend_key"]
    edge: Endpoints
    frame: Frame
    radians: tuple[Angle, Angle, Angle]


class RemoveBendKey(Edit):
    op: Literal["remove_bend_key"]
    edge: Endpoints
    frame: Frame


class CaptureShape(Edit):
    op: Literal["capture_shape"]
    name: str = Field(min_length=1, max_length=48)


class DeleteShape(Edit):
    op: Literal["delete_shape"]
    index: ShapeIndex


class SetWeightKey(Edit):
    op: Literal["set_weight_key"]
    shape: ShapeIndex
    frame: Frame
    weight: float = Field(strict=True, ge=0, le=1)


class RemoveWeightKey(Edit):
    op: Literal["remove_weight_key"]
    shape: ShapeIndex
    frame: Frame


Operation = Annotated[
    AddPoint | UpdatePoint | DeletePoint | Connect | SplitBranch | UpdateBranch
    | Disconnect | SetObjectColor | SetSurface | RenameLayer | SetFrameRate | SetLoop | SetExportRange
    | CreateGroup | UpdateGroup | Reparent | Ungroup | SetGroupKey | RemoveGroupKey
    | SetPositionKey | RemovePositionKey | SetAnimationRoot | SetBendKey | RemoveBendKey
    | CaptureShape | DeleteShape | SetWeightKey | RemoveWeightKey,
    Field(discriminator="op"),
]
Operations = list[Operation]
Revision = Annotated[str, Field(pattern=r"^[0-9a-f]{64}$")]
SESSION_ID = r"[0-9A-Za-z]{6}"
LIVE_PATH = re.compile(rf"live:({SESSION_ID})")
LIVE_URI = re.compile(rf"stickman://live/({SESSION_ID})")
LIVE_DIRECTORY_PREFIX = f"stick-man-live-{os.getuid()}-"


class SavedFile(BaseModel):
    path: str


class View(BaseModel):
    """Orthographic camera in degrees. Front 0/0, right 90/0, back 180/0, top 0/90."""

    model_config = ConfigDict(extra="forbid")
    yaw: float | None = Field(None, strict=True, ge=-360000, le=360000)
    pitch: float | None = Field(None, strict=True, ge=-90, le=90)
    zoom: float | None = Field(None, strict=True, ge=0.3, le=100, description="Smaller values zoom in")
    target: tuple[Offset, Offset, Offset] | None = Field(None, description="World-space center, Y up")
    fit: bool = Field(False, description="Center and frame the model before explicit zoom and target")


class ViewportResult(SavedFile):
    revision: Revision
    camera: View


class EditorState(SavedFile):
    revision: Revision
    playhead: Frame | None = None
    playing: bool | None = None
    selection: dict[str, int | dict] | None = None
    pose_frame: float | None = None


class NamedObject(BaseModel):
    kind: Literal["point", "group"]
    id: PointId
    name: str
    group_path: list[str]
    pivot: tuple[float, float, float]
    keyframes: list[Frame]


class NamedObjects(BaseModel):
    revision: Revision
    objects: list[NamedObject]


class ModelResult(EditorState):
    camera: View | None = None
    model: dict[str, Any]
    file_path: str | None = None
    dirty: bool | None = None


class LiveModel(SavedFile):
    file_path: str | None = None
    dirty: bool | None = None
    revision: Revision
    resource_uri: str


class LiveModels(BaseModel):
    models: list[LiveModel]


class LiveChange(BaseModel):
    changed: bool
    model: ModelResult | None = None


class LiveUnavailable(ValueError):
    pass


def live_socket(session_id: str) -> Path:
    if not re.fullmatch(SESSION_ID, session_id):
        raise ValueError("Invalid live model ID.")
    directory = Path("/tmp") / f"{LIVE_DIRECTORY_PREFIX}{session_id}"
    path = directory / "editor.sock"
    try:
        directory_stat, socket_stat = directory.lstat(), path.lstat()
    except OSError as error:
        raise LiveUnavailable("The editor is no longer sharing this model.") from error
    if (
        not stat.S_ISDIR(directory_stat.st_mode)
        or stat.S_IMODE(directory_stat.st_mode) != 0o700
        or not stat.S_ISSOCK(socket_stat.st_mode)
        or directory_stat.st_uid != os.getuid()
        or socket_stat.st_uid != os.getuid()
    ):
        raise LiveUnavailable("The editor's live socket is unavailable.")
    return path


def native_operations(operations: list[Edit]) -> list[dict]:
    batch = []
    for operation in operations:
        payload = operation.model_dump(mode="json", by_alias=True, exclude={"op"})
        if payload.get("as") is None:
            payload.pop("as", None)
        batch.append({operation.op: payload})
    return batch


def uses_batch_references(payload: dict) -> bool:
    if "as" in payload:
        return True
    for field in ("id", "point", "root", "points", "endpoints", "edge", "group", "parent", "groups"):
        value = payload.get(field)
        values = value if isinstance(value, list) else [value]
        if any(isinstance(item, str) for item in values):
            return True
    return False


def default_binary() -> Path:
    root = Path(__file__).resolve().parent.parent
    packaged = root / "stick-man"
    return packaged if packaged.is_file() else root / "zig-out" / "bin" / "stick-man"


def create_server(root: Path, binary: Path) -> FastMCP:
    subscriptions: dict[str, asyncio.Task] = {}

    @asynccontextmanager
    async def lifespan(_server):
        try:
            yield
        finally:
            for task in subscriptions.values():
                task.cancel()
            await asyncio.gather(*subscriptions.values(), return_exceptions=True)

    server = FastMCP(
        "Stick Man",
        lifespan=lifespan,
        instructions=(
            "Create and edit compressed .stick and legacy .stick.json projects. All paths are relative to the server workspace. "
            "For unsaved edits in the desktop editor, use list_live_models and pass its live: ID as path. "
            "Use inspect_model to read point IDs and the current revision before editing. "
            "Check the silhouette and depth with render_preview from different angles. "
            "Use set_viewport and set_timeline to guide the shared editor, find_objects and select_object "
            "to identify and highlight named objects, and export_glb to save a mesh."
        ),
    )

    async def live_request(session_id: str, action: str = "inspect", **params) -> dict:
        socket = live_socket(session_id)

        async def exchange() -> dict:
            reader, writer = await asyncio.open_unix_connection(socket)
            try:
                message = json.dumps({"action": action, "workspace": str(root), **params}, separators=(",", ":")).encode() + b"\n"
                if len(message) > 256 * 1024:
                    raise ValueError("Live requests must fit in 256 KiB. Split the edits into smaller batches.")
                writer.write(message)
                await writer.drain()
                # The editor closes the connection after the response.
                data = bytearray()
                while chunk := await reader.read(65536):
                    data.extend(chunk)
                    if len(data) > 2 * PROJECT_LIMIT:
                        raise ValueError("The live model response exceeds its size limit.")
                return json.loads(data)
            finally:
                writer.close()
                with suppress(OSError):
                    await writer.wait_closed()

        try:
            result = await asyncio.wait_for(exchange(), timeout=30)
        except asyncio.TimeoutError as error:
            raise ValueError("The editor did not answer. Try again when it is responsive.") from error
        except (OSError, json.JSONDecodeError) as error:
            raise LiveUnavailable("The editor is no longer sharing this model.") from error
        status = result["status"]
        if status == "unavailable":
            raise LiveUnavailable("The shared model is outside this MCP workspace.")
        if status == "conflict":
            raise ValueError(f"The live model changed to revision {result['revision']}. Inspect it again before editing.")
        if status in {"invalid", "busy"}:
            message = result["message"]
            raise ValueError({
                "SurfacePending": "The editor is generating the surface. Retry when it finishes.",
                "NoAnimation": "Add animation keys before starting playback.",
                "UntitledProject": "Use save_project_as to give this project a filename.",
                "UnsavedChanges": "Save the current project's unsaved changes before switching projects.",
                "PathAlreadyExists": "That project already exists. Choose a new filename.",
                "ProjectChangedOnDisk": "The file changed on disk. Save a copy with save_project_as.",
            }.get(message, message))
        return result

    def live_model_result(path: str, result: dict) -> ModelResult:
        return ModelResult(path=path, revision=result["revision"], model=json.loads(result["model"]),
                           file_path=result.get("file_path"), dirty=result.get("dirty"),
                           camera=result.get("camera"), pose_frame=result.get("pose_frame"),
                           playhead=result.get("playhead"), playing=result.get("playing"),
                           selection=result.get("selection"))

    @server.tool()
    async def list_live_models() -> LiveModels:
        """Find editor documents shared through File → Share Live with MCP.

        Use the returned live: ID as path for inspect_model, edit_model, render_preview,
        and export_glb. Untitled shared documents have no file_path.
        """
        async def describe(session_id: str) -> LiveModel | None:
            try:
                result = await live_request(session_id)
            except ValueError:
                return None
            return LiveModel(
                path=f"live:{session_id}", file_path=result.get("file_path"),
                revision=result["revision"], resource_uri=f"stickman://live/{session_id}", dirty=result.get("dirty"),
            )

        candidates = [
            entry.name.removeprefix(LIVE_DIRECTORY_PREFIX)
            for entry in Path("/tmp").glob(f"{LIVE_DIRECTORY_PREFIX}??????")
        ]
        models = await asyncio.gather(*(describe(session_id) for session_id in sorted(candidates)))
        return LiveModels(models=[model for model in models if model is not None])

    @server.tool()
    async def wait_for_model_change(
        path: str, revision: Revision, timeout_seconds: Annotated[float, Field(ge=0, le=30)] = 20,
    ) -> LiveChange:
        """Wait for a shared editor model to change. Return its latest snapshot or a timeout."""
        match = LIVE_PATH.fullmatch(path)
        if not match:
            raise ValueError("Use a live: ID returned by list_live_models.")
        clock = asyncio.get_running_loop().time
        deadline = clock() + timeout_seconds
        while True:
            result = await live_request(match[1], revision=revision)
            if result["status"] != "unchanged":
                return LiveChange(changed=True, model=live_model_result(path, result))
            remaining = deadline - clock()
            if remaining <= 0:
                return LiveChange(changed=False)
            await asyncio.sleep(min(0.1, remaining))

    @server.resource("stickman://live/{session_id}", mime_type="application/json")
    async def live_resource(session_id: str) -> str:
        """Read the current revision and in-memory model from a shared Stick Man editor."""
        result = await live_request(session_id)
        return live_model_result(f"live:{session_id}", result).model_dump_json()

    # FastMCP 1.30 exposes resource templates but registers subscriptions through its low-level server.
    protocol = server._mcp_server

    @protocol.subscribe_resource()
    async def subscribe_live(uri: AnyUrl) -> None:
        match = LIVE_URI.fullmatch(str(uri))
        if not match:
            raise ValueError("Subscribe to a resource returned by list_live_models.")
        session_id = match[1]
        revision = (await live_request(session_id))["revision"]
        session = protocol.request_context.session
        key = str(uri)
        current = subscriptions.get(key)
        if current is not None and not current.done():
            return

        async def watch() -> None:
            last_revision = revision
            try:
                while True:
                    await asyncio.sleep(0.1)
                    try:
                        result = await live_request(session_id, revision=last_revision)
                    except LiveUnavailable:
                        await session.send_resource_updated(uri)
                        return
                    except ValueError:
                        continue
                    if result["status"] != "unchanged":
                        last_revision = result["revision"]
                        await session.send_resource_updated(uri)
            except (BrokenResourceError, ClosedResourceError):
                return

        subscriptions[key] = asyncio.create_task(watch())

    @protocol.unsubscribe_resource()
    async def unsubscribe_live(uri: AnyUrl) -> None:
        task = subscriptions.pop(str(uri), None)
        if task is not None:
            task.cancel()
            await asyncio.gather(task, return_exceptions=True)

    def workspace_path(name: str, suffix: str | tuple[str, ...]) -> Path:
        relative = Path(name)
        if relative.is_absolute() or ".." in relative.parts or not relative.name.endswith(suffix):
            expected = suffix if isinstance(suffix, str) else " or ".join(suffix)
            raise ValueError(f"Expected a workspace-relative path ending in {expected}.")
        path = (root / relative).resolve()
        if not path.is_relative_to(root) or not path.name.endswith(suffix):
            raise ValueError("Path resolves outside the workspace or has an unexpected extension.")
        if not path.parent.is_dir():
            raise ValueError(f"Output directory does not exist: {relative.parent}")
        return path

    def read_project(path: Path) -> bytes:
        if not path.is_file():
            raise ValueError(f"Project file does not exist: {path.relative_to(root)}")
        limit = COMPRESSED_LIMIT if path.suffix == ".stick" else PROJECT_LIMIT
        with path.open("rb") as source:
            data = source.read(limit + 1)
        if len(data) > limit:
            raise ValueError(f"Project exceeds the {limit // (1024 * 1024)} MiB file limit.")
        return data

    @contextmanager
    def workspace_lock(*, blocking: bool = True):
        # Lock the directory inode so separate server instances share the publication lock.
        fd = os.open(root, os.O_RDONLY | os.O_DIRECTORY)
        try:
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | (0 if blocking else fcntl.LOCK_NB))
            except BlockingIOError as error:
                raise ValueError("Another project write is in progress. Try again.") from error
            yield
        finally:
            os.close(fd)

    def run_native(*args: str | Path) -> None:
        try:
            result = subprocess.run(
                [binary, *args], cwd=root, capture_output=True, text=True, timeout=120,
            )
        except subprocess.TimeoutExpired as error:
            raise ValueError("Stick Man timed out after 120 seconds.") from error
        if result.returncode:
            lines = result.stderr.strip().splitlines()
            detail = lines[0] if lines else f"exit status {result.returncode}"
            raise ValueError(f"Stick Man could not complete the operation ({detail}).")

    def model_result(name: str, data: bytes, saved: bytes) -> ModelResult:
        return ModelResult(path=name, revision=hashlib.sha256(saved).hexdigest(), model=json.loads(data))

    def apply_edits(stage: Path, original: bytes | None, operations: list[Edit]) -> Path:
        source = stage / "source.stick.json"
        if original is not None:
            source.write_bytes(original)
        request = stage / "operations.json"
        request.write_text(json.dumps(native_operations(operations)), encoding="utf-8")
        output = stage / "model.stick.json"
        run_native("--apply-edits", source if original is not None else "-", request, output)
        return output

    def stage_project(output: Path, destination: Path) -> tuple[Path, bytes, bytes]:
        # The editor owns the file codec. MCP returns JSON and hashes the
        # exact bytes that will be published for optimistic concurrency.
        data = output.read_bytes()
        if destination.suffix != ".stick":
            return output, data, data
        compressed = output.with_suffix("")
        request = output.parent / "pack.json"
        request.write_text("[]", encoding="utf-8")
        run_native("--apply-edits", output, request, compressed)
        saved = compressed.read_bytes()
        if not saved.startswith(b"STICK"):
            raise ValueError("This Stick Man executable does not support compressed projects.")
        return compressed, data, saved

    def publish_new(staged: Path, destination: Path) -> None:
        try:
            os.link(staged, destination)
        except FileExistsError as error:
            raise ValueError(f"File already exists: {destination.relative_to(root)}") from error

    @server.tool()
    def create_model(path: str, operations: Operations | None = None) -> ModelResult:
        """Create a new .stick or .stick.json project, optionally applying an initial batch of edits.

        New point IDs start at 1 and increase in order. New projects start with symmetry off.
        """
        destination = workspace_path(path, PROJECT_SUFFIX)
        with TemporaryDirectory(dir=destination.parent) as directory:
            output = apply_edits(Path(directory), None, operations or [])
            output, data, saved = stage_project(output, destination)
            publish_new(output, destination)
        return model_result(path, data, saved)

    def inspect_file(path: str) -> ModelResult:
        original = read_project(workspace_path(path, PROJECT_SUFFIX))
        with TemporaryDirectory() as directory:
            data = apply_edits(Path(directory), original, []).read_bytes()
        return model_result(path, data, original)

    def edit_file(path: str, revision: str, operations: list[Edit]) -> ModelResult:
        project = workspace_path(path, PROJECT_SUFFIX)
        original = read_project(project)
        if hashlib.sha256(original).hexdigest() != revision:
            raise ValueError("The project has changed. Inspect it again before editing.")
        with TemporaryDirectory(dir=project.parent) as directory:
            output = apply_edits(Path(directory), original, operations)
            output, data, saved = stage_project(output, project)
            with workspace_lock():
                if read_project(project) != original:
                    raise ValueError("The project changed during the edit. Inspect it again before retrying.")
                output.chmod(project.stat().st_mode & 0o777)
                output.replace(project)
        return model_result(path, data, saved)

    @server.tool()
    async def inspect_model(path: str) -> ModelResult:
        """Read a .stick or .stick.json file or shared live: model, including its current revision."""
        if match := LIVE_PATH.fullmatch(path):
            return live_model_result(path, await live_request(match[1]))
        return await asyncio.to_thread(inspect_file, path)

    @server.tool()
    async def set_viewport(path: str, revision: Revision, view: View) -> ViewportResult:
        """Move a shared live: camera without editing the project or adding an undo step.

        Use inspect_model for the current camera and revision. Omitted fields stay unchanged.
        Use render_preview for a private view instead of moving the user's camera.
        """
        match = LIVE_PATH.fullmatch(path)
        if not match:
            raise ValueError("Use a live: ID returned by list_live_models.")
        result = await live_request(match[1], "set_viewport", revision=revision,
                                    view=view.model_dump(exclude_none=True))
        return ViewportResult(path=path, revision=result["revision"], camera=result["camera"])

    async def editor_command(path: str, revision: str, action: str, **params) -> EditorState:
        match = LIVE_PATH.fullmatch(path)
        if not match:
            raise ValueError("Use a live: ID returned by list_live_models.")
        result = await live_request(match[1], action, revision=revision, **params)
        return EditorState(path=path, **result)

    @server.tool()
    async def set_timeline(
        path: str, revision: Revision, action: Literal["seek", "play", "pause"],
        frame: Frame | None = None,
    ) -> EditorState:
        """Seek, play or pause the shared editor timeline. Seeking pauses and reveals the frame."""
        if (action == "seek") != (frame is not None):
            raise ValueError("Supply frame exactly when action is seek.")
        transport = {"seek": frame} if action == "seek" else {action: {}}
        return await editor_command(path, revision, "set_timeline", transport=transport)

    @server.tool()
    async def select_object(
        path: str, revision: Revision, kind: Literal["point", "group", "clear"],
        id: PointId | None = None,
    ) -> EditorState:
        """Highlight a group or connected object by ID in the viewport and reveal its timeline row."""
        if (kind == "clear") != (id is None):
            raise ValueError("Supply id for a point or group. Omit it to clear selection.")
        selection = {"clear": {}} if kind == "clear" else {kind: id}
        return await editor_command(path, revision, "select_object", selection=selection)

    @server.tool()
    async def find_objects(
        path: str, name: str,
    ) -> NamedObjects:
        """Find named groups and objects by case-insensitive substring. Return IDs, parents, pivots and keys."""
        if not (query := name.strip().casefold()):
            raise ValueError("Supply part or all of an object or group name.")
        snapshot = await inspect_model(path)
        model = snapshot.model
        animation = model.get("animation", {})
        hierarchy = animation.get("hierarchy", {})
        groups = {g["id"]: g for g in hierarchy.get("groups", [])}
        parents = {m["point"]: m["link"].get("parent") for m in hierarchy.get("members", [])}
        positions = {p["id"]: p["position"] for p in model["points"]}
        group_keys: dict[int, set[int]] = {}
        for key in hierarchy.get("keys", []):
            group_keys.setdefault(key["group"], set()).add(key["frame"])

        def ancestors(parent: int | None) -> list[str]:
            names = []
            while parent in groups:
                group = groups[parent]
                names.append(group["name"])
                parent = group["link"].get("parent")
            return names[::-1]

        matches = []
        for id, group in groups.items():
            if query in group["name"].casefold():
                matches.append(NamedObject(kind="group", id=id, name=group["name"],
                                           group_path=ancestors(group["link"].get("parent")),
                                           pivot=group["pivot"], keyframes=sorted(group_keys.get(id, ()))))
        named_points = [item for item in animation.get("object_names", []) if query in item["name"].casefold()]
        # Position and bend tracks can be stored on non-root members.
        components = {id: id for id in positions}

        def root(id: int) -> int:
            while components[id] != id:
                components[id] = components[components[id]]
                id = components[id]
            return id

        for edge in model.get("edges", []):
            components[root(edge["a"])] = root(edge["b"])
        object_keys: dict[int, set[int]] = {}
        for track in animation.get("tracks", []):
            point = track.get("point") if track.get("kind") == "position" else (
                track["edge"][0] if track.get("kind") == "bend" else None
            )
            if point in components:
                object_keys.setdefault(root(point), set()).update(key["frame"] for key in track["keys"])
        for item in named_points:
            id = item["point"]
            matches.append(NamedObject(kind="point", id=id, name=item["name"],
                                       group_path=ancestors(parents.get(id)), pivot=positions[id],
                                       keyframes=sorted(object_keys.get(root(id), ()))))
        return NamedObjects(revision=snapshot.revision, objects=matches)

    async def project_command(path: str, revision: str, action: str, file_path: str | None = None) -> ModelResult:
        match = LIVE_PATH.fullmatch(path)
        if not match:
            raise ValueError("Use a live: ID returned by list_live_models.")
        if file_path is not None:
            target = workspace_path(file_path, PROJECT_SUFFIX)
            if action == "open_project" and not target.is_file():
                raise ValueError(f"Project file does not exist: {file_path}")
            if action == "save_project_as" and os.path.lexists(root / file_path):
                raise ValueError(f"File already exists: {file_path}")
            file_path = str(target.relative_to(root))
        result = await live_request(match[1], action, revision=revision, file_path=file_path)
        return live_model_result(path, result)

    @server.tool()
    async def save_project(path: str, revision: Revision) -> ModelResult:
        """Save a shared editor project to its current file and mark it clean."""
        with workspace_lock(blocking=False):
            return await project_command(path, revision, "save_project")

    @server.tool()
    async def save_project_as(path: str, revision: Revision, file_path: str) -> ModelResult:
        """Save the shared project under a new workspace-relative .stick or .stick.json filename."""
        return await project_command(path, revision, "save_project_as", file_path)

    @server.tool()
    async def new_project(path: str, revision: Revision) -> ModelResult:
        """Start a blank untitled document in this live session. Save unsaved edits first."""
        return await project_command(path, revision, "new_project")

    @server.tool()
    async def open_project(path: str, revision: Revision, file_path: str) -> ModelResult:
        """Open a workspace-relative .stick or .stick.json in this live session. Save unsaved edits first."""
        return await project_command(path, revision, "open_project", file_path)

    @server.tool()
    async def edit_model(path: str, revision: Revision, operations: Operations) -> ModelResult:
        """Apply one batch to a .stick or .stick.json file or shared live: model at its latest revision.

        A live batch is one undo step and leaves saving to the editor. New point IDs start at
        model.next_id. Use "as" on a new point, split or group to refer to its ID as
        "@name" in later operations in the same batch. Setting a point or branch negative enables Fused mode.
        Frames start at 1. Position keys translate the connected object relative to rest.
        Bend keys use XYZ radians. Shape indices start at 0. Playback stays in the editor.
        For rename_layer specify exactly one of point, edge or shape.
        Group IDs start at 1 and are separate from point IDs. See animation.hierarchy.
        Supply any point per connected object to create_group or reparent.
        update_group changes the label, pivot, lock or visibility. set_group_key stores
        a relative translation, XYZ rotation in radians and uniform scale. Pass the
        current frame to reparent or ungroup to preserve that pose.
        """
        if match := LIVE_PATH.fullmatch(path):
            batch = native_operations(operations)
            # Every symbolic reference requires a creation binding in this batch.
            # Route unknown references there too so the native parser can report them by operation.
            named = any(uses_batch_references(payload) for operation in batch for payload in operation.values())
            request = {"named_operations" if named else "operations": batch}
            result = await live_request(match[1], "edit", revision=revision, **request)
            return live_model_result(path, result)
        return await asyncio.to_thread(edit_file, path, revision, operations)

    async def read_model(path: str) -> bytes:
        if match := LIVE_PATH.fullmatch(path):
            return (await live_request(match[1]))["model"].encode()
        return read_project(workspace_path(path, PROJECT_SUFFIX))

    def make_artifact(original: bytes, output: str, suffix: str, command: str, overwrite: bool, *options: str,
                      operations: Operations | None = None) -> bytes:
        destination = workspace_path(output, suffix)
        with TemporaryDirectory(dir=destination.parent) as directory:
            source = Path(directory) / "source.stick.json"
            if operations:
                scratch = Path(directory) / "edit"
                scratch.mkdir()
                source = apply_edits(scratch, original, operations)
            else:
                source.write_bytes(original)
            staged = Path(directory) / destination.name
            run_native(command, source, staged, *options)
            preview = staged.read_bytes() if suffix == ".png" else b""
            if overwrite:
                staged.replace(destination)
            else:
                publish_new(staged, destination)
        return preview

    @server.tool(structured_output=False)
    async def render_preview(
        path: str, output: str, overwrite: bool = False, view: View | None = None,
        guides: bool = False, frame: Frame | None = None,
        operations: Operations | None = None, revision: Revision | None = None,
    ) -> list[TextContent | ImageContent]:
        """Render a PNG privately. A live: preview starts at the editor's camera and pose.

        Override view with absolute yaw/pitch degrees, zoom, target or fit. Files start at
        the rest pose. Use frame to sample animation, and guides to show the skeleton.
        Supply operations to preview tentative edits on a scratch copy. Repeat with a
        different view or frame. Supply revision to ensure each preview uses the same base.
        """
        options = {"guides": guides, "view": view.model_dump(exclude_none=True) if view else {}}
        if match := LIVE_PATH.fullmatch(path):
            snapshot = await live_request(match[1])
            original = snapshot["model"].encode()
            base_revision = snapshot["revision"]
            options["camera"] = snapshot.get("camera", {})
            options["frame"] = frame if frame is not None else snapshot.get("pose_frame")
        else:
            original = await asyncio.to_thread(read_project, workspace_path(path, PROJECT_SUFFIX))
            base_revision = hashlib.sha256(original).hexdigest()
            options["frame"] = frame
        if revision is not None and base_revision != revision:
            raise ValueError("The model changed. Inspect its latest revision before previewing.")

        def render() -> list[TextContent | ImageContent]:
            png = make_artifact(original, output, ".png", "--render-view", overwrite,
                                json.dumps(options), operations=operations)
            data = base64.b64encode(png).decode("ascii")
            return [
                TextContent(type="text", text=f"Saved preview to {output} (model revision {base_revision})"),
                ImageContent(type="image", mimeType="image/png", data=data),
            ]
        return await asyncio.to_thread(render)

    @server.tool()
    async def export_glb(path: str, output: str, overwrite: bool = False) -> SavedFile:
        """Export the surface and vertex colors from a .stick or .stick.json file or shared live: model to GLB."""
        original = await read_model(path)
        await asyncio.to_thread(make_artifact, original, output, ".glb", "--export", overwrite)
        return SavedFile(path=output)

    return server


async def run_stdio(server: FastMCP) -> None:
    protocol = server._mcp_server
    options = protocol.create_initialization_options()
    # The 1.30 SDK defaults this to false even with subscription handlers registered.
    options.capabilities.resources.subscribe = True
    async with stdio_server() as (reader, writer):
        await protocol.run(reader, writer, options)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--workspace", type=Path, required=True, help="Directory for projects and output files")
    parser.add_argument("--binary", type=Path, default=default_binary(), help="Path to the Stick Man executable")
    args = parser.parse_args()
    workspace = args.workspace.resolve()
    binary = args.binary.resolve()
    if not workspace.is_dir():
        parser.error(f"Workspace does not exist: {workspace}")
    if not binary.is_file() or not os.access(binary, os.X_OK):
        parser.error(f"Stick Man executable not found: {binary}. Build it or pass --binary.")
    asyncio.run(run_stdio(create_server(workspace, binary)))


if __name__ == "__main__":
    main()
