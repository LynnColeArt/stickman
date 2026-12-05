#!/usr/bin/env bash
set -euo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")"
zig build -Doptimize=ReleaseSafe
exec ./zig-out/bin/stick-man "$@"
