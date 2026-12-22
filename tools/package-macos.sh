#!/bin/bash
# Build and package the current Git commit for Apple silicon.
set -euo pipefail

version=${1:?Usage: tools/package-macos.sh VERSION}
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "Expected a version like 0.2.1" >&2; exit 1; }
[[ $(uname -sm) == 'Darwin arm64' ]] || { echo "Build this package on an Apple silicon Mac" >&2; exit 1; }
cd "$(dirname "$0")/.."

commit=$(git rev-parse HEAD)
name="stick-man-$version-macos-arm64"
release_dir="$PWD/dist/$version"
stage=$(mktemp -d)
trap 'rm -rf -- "$stage"' EXIT
mkdir -p "$stage/source" "$release_dir"
git archive "$commit" | tar -xf - -C "$stage/source"

tree="$stage/$name"
app="$tree/Stick Man.app"
mkdir -p "$app/Contents/MacOS" "$tree/vendor/scoundrill-geometry"
cd "$stage/source"
zig build -Dtarget=aarch64-macos.26.0 -Dcpu=apple_m1 -Doptimize=ReleaseSafe
install -m 755 zig-out/bin/stick-man "$app/Contents/MacOS/stick-man"
ln -s 'Stick Man.app/Contents/MacOS/stick-man' "$tree/stick-man"
cp -R README.md LICENSE assets examples licenses "$tree/"
cp vendor/scoundrill-geometry/LICENSE "$tree/vendor/scoundrill-geometry/"
mkdir -p "$tree/vendor/mcp-codec"
cp vendor/mcp-codec/LICENSE vendor/mcp-codec/UPSTREAM.txt "$tree/vendor/mcp-codec/"

cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleDisplayName</key><string>Stick Man</string>
  <key>CFBundleExecutable</key><string>stick-man</string>
  <key>CFBundleIdentifier</key><string>com.lynncoleart.stickman</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>Stick Man</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$version</string>
  <key>CFBundleVersion</key><string>$version</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.graphics-design</string>
  <key>LSMinimumSystemVersion</key><string>26.0</string>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST

cat > "$tree/START HERE - macOS.txt" <<NOTES
Stick Man $version for Apple silicon

Built from commit $commit. Requires macOS 26 Tahoe or later.

Install the runtime dependencies with Homebrew:
    brew install gtk+3 librsvg shared-mime-info zstd

Open Stick Man.app. File, Edit, View, and Help are in the macOS menu bar.
Try File > Open and choose examples/gallery/luna-moth.stick.json.

You can run ./stick-man for command-line rendering and GLB export.
Run ./stick-man --mcp --workspace DIRECTORY for the local MCP server.

This build is ad hoc signed and has no Apple notarization.
See https://support.apple.com/en-us/102445 for first-launch alerts.
NOTES

plutil -lint "$app/Contents/Info.plist"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
ditto -c -k --keepParent "$tree" "$stage/$name.zip"
cd "$stage"
shasum -a 256 "$name.zip" > SHA256SUMS-macos
mv "$name.zip" SHA256SUMS-macos "$release_dir/"
echo "Package written to $release_dir/$name.zip"
