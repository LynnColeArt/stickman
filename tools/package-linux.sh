#!/usr/bin/env bash
# Package the current Git commit. The build and both archives use the same snapshot.
set -euo pipefail

version=${1:?Usage: tools/package-linux.sh VERSION}
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "Expected a version like 0.1.0" >&2; exit 1; }
[[ $(uname -sm) == 'Linux x86_64' ]] || { echo "Build this package on x86-64 Linux" >&2; exit 1; }
cd "$(dirname "$0")/.."
commit=$(git rev-parse HEAD)
timestamp=$(git show -s --format=%ct "$commit")
release_dir="$PWD/dist/$version"
mkdir -p "$release_dir"
stage=$(mktemp -d)
trap 'rm -rf -- "$stage"' EXIT

name="stick-man-$version"
source_tree="$name-source"
binary_tree="$name-linux-x86_64"
git archive --format=tar --prefix="$source_tree/" "$commit" > "$stage/source.tar"
tar -xf "$stage/source.tar" -C "$stage"
gzip -n -c "$stage/source.tar" > "$stage/$source_tree.tar.gz"

cd "$stage/$source_tree"
zig build -Dcpu=baseline -Doptimize=ReleaseSafe
mkdir -p "$stage/$binary_tree/vendor/scoundrill-geometry"
strip -o "$stage/$binary_tree/stick-man" zig-out/bin/stick-man
chmod 755 "$stage/$binary_tree/stick-man"
cp -R README.md LICENSE assets examples licenses "$stage/$binary_tree/"
cp vendor/scoundrill-geometry/LICENSE "$stage/$binary_tree/vendor/scoundrill-geometry/"
mkdir -p "$stage/$binary_tree/vendor/mcp-codec"
cp vendor/mcp-codec/LICENSE vendor/mcp-codec/UPSTREAM.txt "$stage/$binary_tree/vendor/mcp-codec/"

cd "$stage"
tar --sort=name --mtime="@$timestamp" --owner=0 --group=0 --numeric-owner \
    -cf - "$binary_tree" | gzip -n > "$binary_tree.tar.gz"
sha256sum "$binary_tree.tar.gz" "$source_tree.tar.gz" > SHA256SUMS
mv "$binary_tree.tar.gz" "$source_tree.tar.gz" SHA256SUMS "$release_dir/"
echo "Packages written to $release_dir"
