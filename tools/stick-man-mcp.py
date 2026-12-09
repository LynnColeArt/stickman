# /// script
# requires-python = ">=3.10"
# dependencies = ["mcp==1.30.0", "pydantic>=2.11,<3"]
# ///
"""Local stdio MCP server for Stick Man."""
import argparse
import asyncio
import base64
from contextlib import contextmanager
import fcntl
import hashlib
import json
import os
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory
from typing import Annotated, Any, Literal

from mcp.server.fastmcp import FastMCP
from mcp.types import ImageContent, TextContent
from pydantic import BaseModel, ConfigDict, Field

PROJECT_SUFFIX = ".stick.json"
PROJECT_LIMIT = 1024 * 1024
PointId = Annotated[int, Field(strict=True, ge=1, le=2**32 - 1)]
Coordinate = Annotated[float, Field(strict=True, ge=-100, le=100)]
Dimension = Annotated[float, Field(strict=True, ge=0.04, le=6)]
Size = Annotated[tuple[Dimension, Dimension, Dimension], Field(description="Width, height, depth in meters")]
Position = Annotated[tuple[Coordinate, Coordinate, Coordinate], Field(description="X, Y, Z in meters, with Y up")]
Endpoints = Annotated[tuple[PointId, PointId], Field(description="The two point IDs, in either order")]
ColorChannel = Annotated[float, Field(strict=True, ge=0, le=1)]
Scale = Annotated[float, Field(strict=True, ge=0.1, le=3)]


class Edit(BaseModel):
    model_config = ConfigDict(extra="forbid")


class AddPoint(Edit):
    op: Literal["add_point"]
    position: Position
    size: Size = (0.4, 0.4, 0.4)


class UpdatePoint(Edit):
    op: Literal["update_point"]
    id: PointId
    position: Position | None = None
    size: Size | None = None
    negative: bool | None = None


class DeletePoint(Edit):
    op: Literal["delete_point"]
    id: PointId


class Connect(Edit):
    op: Literal["connect"]
    endpoints: Endpoints


class SplitBranch(Edit):
    op: Literal["split_branch"]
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
    id: PointId
    rgb: Annotated[tuple[ColorChannel, ColorChannel, ColorChannel], Field(description="sRGB values from 0 to 1")]


class SetSurface(Edit):
    op: Literal["set_surface"]
    mode: Literal["ordinary", "fused"] | None = None
    symmetry: bool | None = None
    blend: Annotated[float, Field(strict=True, ge=0, le=0.5)] | None = None
    cell_size: Annotated[float, Field(strict=True, ge=0.005, le=0.5)] | None = None
    refine: bool | None = None


Operation = Annotated[
    AddPoint | UpdatePoint | DeletePoint | Connect | SplitBranch | UpdateBranch
    | Disconnect | SetObjectColor | SetSurface,
    Field(discriminator="op"),
]
Operations = Annotated[list[Operation], Field(max_length=512)]
Revision = Annotated[str, Field(pattern=r"^[0-9a-f]{64}$")]


class SavedFile(BaseModel):
    path: str


class ModelResult(SavedFile):
    revision: Revision
    model: dict[str, Any]


def default_binary() -> Path:
    root = Path(__file__).resolve().parent.parent
    packaged = root / "stick-man"
    return packaged if packaged.is_file() else root / "zig-out" / "bin" / "stick-man"


def create_server(root: Path, binary: Path) -> FastMCP:
    server = FastMCP(
        "Stick Man",
        instructions=(
            "Create and edit native .stick.json projects. All paths are relative to the server workspace. "
            "Use inspect_model to read point IDs and the current revision before editing. "
            "Use render_preview to see the model and export_glb to save a mesh."
        ),
    )

    def workspace_path(name: str, suffix: str) -> Path:
        relative = Path(name)
        if relative.is_absolute() or ".." in relative.parts or not relative.name.endswith(suffix):
            raise ValueError(f"Expected a workspace-relative path ending in {suffix}.")
        path = (root / relative).resolve()
        if not path.is_relative_to(root) or not path.name.endswith(suffix):
            raise ValueError("Path resolves outside the workspace or has an unexpected extension.")
        if not path.parent.is_dir():
            raise ValueError(f"Output directory does not exist: {relative.parent}")
        return path

    def read_project(path: Path) -> bytes:
        if not path.is_file():
            raise ValueError(f"Project file does not exist: {path.relative_to(root)}")
        with path.open("rb") as source:
            data = source.read(PROJECT_LIMIT + 1)
        if len(data) > PROJECT_LIMIT:
            raise ValueError("Project exceeds the 1 MiB native document limit.")
        return data

    @contextmanager
    def workspace_lock():
        # Lock the directory inode so separate server instances share the publication lock.
        fd = os.open(root, os.O_RDONLY | os.O_DIRECTORY)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX)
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
        request.write_text(json.dumps([
            {operation.op: operation.model_dump(mode="json", exclude={"op"}, exclude_none=True)}
            for operation in operations
        ]), encoding="utf-8")
        output = stage / "model.stick.json"
        run_native("--apply-edits", source if original is not None else "-", request, output)
        return output

    def publish_new(staged: Path, destination: Path) -> None:
        try:
            os.link(staged, destination)
        except FileExistsError as error:
            raise ValueError(f"File already exists: {destination.relative_to(root)}") from error

    @server.tool()
    def create_model(path: str, operations: Operations | None = None) -> ModelResult:
        """Create a new .stick.json project, optionally applying an initial batch of edits.

        New point IDs start at 1 and increase in order. New projects start with symmetry off.
        """
        destination = workspace_path(path, PROJECT_SUFFIX)
        with TemporaryDirectory(dir=destination.parent) as directory:
            output = apply_edits(Path(directory), None, operations or [])
            data = output.read_bytes()
            publish_new(output, destination)
        return model_result(path, data, data)

    @server.tool()
    def inspect_model(path: str) -> ModelResult:
        """Read a .stick.json project's points, branches, surface settings, and revision."""
        original = read_project(workspace_path(path, PROJECT_SUFFIX))
        with TemporaryDirectory() as directory:
            data = apply_edits(Path(directory), original, []).read_bytes()
        return model_result(path, data, original)

    @server.tool()
    def edit_model(path: str, revision: Revision, operations: Operations) -> ModelResult:
        """Apply an ordered batch to a .stick.json project using its latest returned revision.

        All edits must succeed before the file is saved. New IDs start at model.next_id.
        Setting a point or branch negative enables Fused mode.
        """
        project = workspace_path(path, PROJECT_SUFFIX)
        original = read_project(project)
        if hashlib.sha256(original).hexdigest() != revision:
            raise ValueError("The project has changed. Inspect it again before editing.")
        with TemporaryDirectory(dir=project.parent) as directory:
            output = apply_edits(Path(directory), original, operations)
            data = output.read_bytes()
            with workspace_lock():
                if read_project(project) != original:
                    raise ValueError("The project changed during the edit. Inspect it again before retrying.")
                output.chmod(project.stat().st_mode & 0o777)
                output.replace(project)
        return model_result(path, data, data)

    def make_artifact(path: str, output: str, suffix: str, command: str, overwrite: bool) -> bytes:
        original = read_project(workspace_path(path, PROJECT_SUFFIX))
        destination = workspace_path(output, suffix)
        with TemporaryDirectory(dir=destination.parent) as directory:
            source = Path(directory) / "source.stick.json"
            source.write_bytes(original)
            staged = Path(directory) / destination.name
            run_native(command, source, staged)
            preview = staged.read_bytes() if suffix == ".png" else b""
            if overwrite:
                staged.replace(destination)
            else:
                publish_new(staged, destination)
        return preview

    @server.tool(structured_output=False)
    async def render_preview(path: str, output: str, overwrite: bool = False) -> list[TextContent | ImageContent]:
        """Render a .stick.json project with the native headless renderer. Save a .png and return the preview inline."""
        def render() -> list[TextContent | ImageContent]:
            png = make_artifact(path, output, ".png", "--render", overwrite)
            data = base64.b64encode(png).decode("ascii")
            return [
                TextContent(type="text", text=f"Saved preview to {output}"),
                ImageContent(type="image", mimeType="image/png", data=data),
            ]
        return await asyncio.to_thread(render)

    @server.tool()
    async def export_glb(path: str, output: str, overwrite: bool = False) -> SavedFile:
        """Export the generated surface and vertex colors from a .stick.json project to a .glb file."""
        await asyncio.to_thread(make_artifact, path, output, ".glb", "--export", overwrite)
        return SavedFile(path=output)

    return server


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
    create_server(workspace, binary).run(transport="stdio")


if __name__ == "__main__":
    main()
