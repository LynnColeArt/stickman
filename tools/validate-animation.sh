#!/usr/bin/env bash
# Development-only release gate. No Node or validator dependency at runtime.
set -euo pipefail
if [[ $# -ne 2 ]]; then
    printf 'Usage: %s STICK_MAN_BINARY SCOUNDRILL_VALIDATOR_CHECK_MJS\n' "$0" >&2
    exit 2
fi
binary=$(realpath "$1")
validator=$(realpath "$2")
if [[ ! -x "$binary" || ! -f "$validator" ]]; then
    printf 'A built Stick Man executable and the existing Khronos validator wrapper are required.\n' >&2
    exit 2
fi
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
"$binary" --anim-demo "$scratch"
failed=0
for name in stickman-walking fish-swimming tree-swaying; do
    printf '%s: ' "$name"
    if ! node "$validator" "$scratch/$name.glb" "$scratch/$name.report.json"; then
        failed=1
        if [[ -f "$scratch/$name.report.json" ]]; then
            node -e 'const r=require(process.argv[1]); for (const e of r.issues.messages) if(e.severity===0) console.error(e.code,e.pointer,e.message)' "$scratch/$name.report.json"
        fi
    fi
done
exit "$failed"
