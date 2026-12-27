#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MACOS_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
REPO_ROOT="$(cd "$MACOS_DIR/.." && pwd)"

APP_NAME="DormCast"
EXECUTABLE_NAME="DormCastApp"
BUILD_ROOT="$MACOS_DIR/build"
APP_BUNDLE="$BUILD_ROOT/$APP_NAME.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_BIN_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
INFO_PLIST="$MACOS_DIR/Resources/Info.plist"
WWWROOT_SRC="$MACOS_DIR/Resources/wwwroot"

ICON_SRC="$REPO_ROOT/src/DormCast/wwwroot/icon-512.png"
if [[ ! -f "$ICON_SRC" ]]; then
    ICON_SRC="$MACOS_DIR/Resources/wwwroot/icon-512.png"
fi

echo "==> Building $EXECUTABLE_NAME (release)..."
cd "$MACOS_DIR"
swift build -c release --product "$EXECUTABLE_NAME"

BIN_DIR="$(swift build -c release --show-bin-path)"
BUILT_EXECUTABLE="$BIN_DIR/$EXECUTABLE_NAME"
if [[ ! -f "$BUILT_EXECUTABLE" ]]; then
    echo "ERROR: Built executable not found at $BUILT_EXECUTABLE" >&2
    exit 1
fi

echo "==> Verifying dynamic library linkage (zero Homebrew dylibs)..."
OTOOL_OUT="$(otool -L "$BUILT_EXECUTABLE")"
echo "$OTOOL_OUT"
if echo "$OTOOL_OUT" | grep -q "/opt/homebrew"; then
    echo "ERROR: Found dynamic /opt/homebrew dependency in $BUILT_EXECUTABLE" >&2
    exit 1
fi

echo "==> Assembling $APP_BUNDLE..."
rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_BIN_DIR" "$RESOURCES_DIR"

cp "$BUILT_EXECUTABLE" "$MACOS_BIN_DIR/$EXECUTABLE_NAME"
chmod +x "$MACOS_BIN_DIR/$EXECUTABLE_NAME"
cp "$INFO_PLIST" "$CONTENTS_DIR/Info.plist"

# SwiftPM copies a relative wwwroot symlink for tests. Its destination does not
# exist inside a standalone app. DormCastResources looks here first in the app.
test -s "$WWWROOT_SRC/index.html"
cp -RL "$WWWROOT_SRC" "$RESOURCES_DIR/wwwroot"
if [[ -n "${DORMCAST_DEPS:-}" ]]; then
    cp -R "$DORMCAST_DEPS/licenses" "$RESOURCES_DIR/Licenses"
fi
cp "$REPO_ROOT/LICENSE" "$RESOURCES_DIR/LICENSE"
test -s "$RESOURCES_DIR/wwwroot/app.js"
plutil -lint "$CONTENTS_DIR/Info.plist"

if [[ -f "$ICON_SRC" ]]; then
    echo "==> Generating AppIcon.icns from $ICON_SRC..."
    ICONSET_DIR="$BUILD_ROOT/AppIcon.iconset"
    rm -rf "$ICONSET_DIR"
    mkdir -p "$ICONSET_DIR"

    sips -z 16 16     "$ICON_SRC" --out "$ICONSET_DIR/icon_16x16.png"      >/dev/null
    sips -z 32 32     "$ICON_SRC" --out "$ICONSET_DIR/icon_16x16@2x.png"   >/dev/null
    sips -z 32 32     "$ICON_SRC" --out "$ICONSET_DIR/icon_32x32.png"      >/dev/null
    sips -z 64 64     "$ICON_SRC" --out "$ICONSET_DIR/icon_32x32@2x.png"   >/dev/null
    sips -z 128 128   "$ICON_SRC" --out "$ICONSET_DIR/icon_128x128.png"    >/dev/null
    sips -z 256 256   "$ICON_SRC" --out "$ICONSET_DIR/icon_128x128@2x.png" >/dev/null
    sips -z 256 256   "$ICON_SRC" --out "$ICONSET_DIR/icon_256x256.png"    >/dev/null
    sips -z 512 512   "$ICON_SRC" --out "$ICONSET_DIR/icon_256x256@2x.png" >/dev/null
    sips -z 512 512   "$ICON_SRC" --out "$ICONSET_DIR/icon_512x512.png"    >/dev/null
    cp "$ICON_SRC"    "$ICONSET_DIR/icon_512x512@2x.png"

    iconutil -c icns "$ICONSET_DIR" -o "$RESOURCES_DIR/AppIcon.icns"
    rm -rf "$ICONSET_DIR"
else
    echo "WARNING: Icon source not found, skipping AppIcon.icns generation."
fi

echo "==> Ad-hoc code signing $APP_BUNDLE..."
codesign --verbose=3 --force --sign - --timestamp=none "$APP_BUNDLE"
codesign --verify --deep --strict "$APP_BUNDLE"

echo "==> Done: $APP_BUNDLE"
