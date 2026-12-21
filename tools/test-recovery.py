"""Linux integration test. Run xvfb-run -a python3 tools/test-recovery.py after zig build."""
from contextlib import contextmanager
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
BINARY = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else ROOT / "zig-out/bin/stick-man"


def editor_socket(pid):
    """Only connect to the listener owned by this test's subprocess."""
    sockets = set()
    for fd in Path(f"/proc/{pid}/fd").glob("*"):
        try:
            sockets.add(os.readlink(fd))
        except FileNotFoundError:
            continue
    for line in Path("/proc/net/unix").read_text().splitlines():
        fields = line.split()
        if len(fields) == 8 and f"socket:[{fields[6]}]" in sockets:
            if fields[7].endswith("/editor.sock"):
                return Path(fields[7])
    return None


@contextmanager
def editor(root):
    process = subprocess.Popen(
        [BINARY, "--share-live"],
        env={**os.environ, "NO_AT_BRIDGE": "1", "XDG_CONFIG_HOME": str(root / "config")},
    )
    path = None
    try:
        for _ in range(100):
            assert process.poll() is None, process.returncode
            path = editor_socket(process.pid)
            if path:
                break
            time.sleep(0.05)
        assert path, "No live editor socket"

        def request(action="inspect", **params):
            payload = json.dumps(dict(action=action, workspace=str(root), **params))
            with socket.socket(socket.AF_UNIX) as client:
                client.settimeout(10)
                client.connect(str(path))
                client.sendall(payload.encode() + b"\n")
                with client.makefile("rb") as stream:
                    result = json.load(stream)
            assert result["status"] == "ok", result.get("message")
            return result

        yield request
    finally:
        if process.poll() is None:
            process.kill()
        process.wait()
        if path and path.exists():
            path.unlink()
            path.parent.rmdir()


def check(root):
    with editor(root) as first:
        source = first("save_project_as", file_path="original.stick.json", revision=first()["revision"])
        original = (root / "original.stick.json").read_bytes()
        changed = first("edit", revision=source["revision"], operations=[
            {"create_group": {"name": "Hat", "points": [1]}},
            {"set_group_key": {"group": 1, "frame": 5, "position": [0, 1, 0]}},
        ])
        assert changed["dirty"]
        slots = list((root / "config/stick-man/recovery").glob("*.stick"))
        assert len(slots) == 1 and slots[0].read_bytes().startswith(b"STICK")
        with editor(root) as second:
            assert not second()["dirty"], "A running editor's recovery file was claimed"

    with editor(root) as reopened:
        recovered = reopened()
        assert recovered["dirty"] and not recovered.get("file_path")
        assert recovered["model"] == changed["model"]
        saved = reopened("save_project_as", revision=recovered["revision"], file_path="copy.stick.json")
        assert not saved["dirty"]
        assert (root / "original.stick.json").read_bytes() == original
        assert json.loads((root / "copy.stick.json").read_bytes()) == json.loads(changed["model"])

    with editor(root) as fresh:
        assert not fresh()["dirty"], "A saved copy was offered for recovery again"
        packed = fresh("save_project_as", revision=fresh()["revision"], file_path="fresh.stick")
        assert not packed["dirty"] and (root / "fresh.stick").read_bytes().startswith(b"STICK")
        edited = fresh("edit", revision=packed["revision"], operations=[
            {"add_point": {"position": [1, 0, 0], "size": [.4, .4, .4]}},
        ])
        saved = fresh("save_project", revision=edited["revision"])
        assert not saved["dirty"]
        blank = fresh("new_project", revision=saved["revision"])
        again = fresh("open_project", revision=blank["revision"], file_path="fresh.stick")
        assert not again["dirty"] and again["model"] == edited["model"]

    slot = root / "config/stick-man/recovery/old.stick.json"
    slot.write_bytes(original)
    with editor(root) as legacy:
        assert legacy()["dirty"] and json.loads(legacy()["model"]) == json.loads(original)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as folder:
        check(Path(folder).resolve())
    print("Crash recovery and live window isolation passed.")
