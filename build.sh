#!/usr/bin/env bash
set -euo pipefail

# Build Tuner.app for macOS using Swift Package Manager.
# Run on macOS 14+ with Xcode Command Line Tools installed.

CONFIGURATION="${1:-release}"
ARCH_MODE="${2:-x86_64}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_NAME="Tuner"
DIST_DIR="$SCRIPT_DIR/dist"
APP_BUNDLE="$DIST_DIR/${APP_NAME}.app"
CONTENTS="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS/MacOS"
RESOURCES_DIR="$CONTENTS/Resources"

ARCH_ARGS=()
if [[ "$ARCH_MODE" == "universal" ]]; then
  ARCH_ARGS=(--arch arm64 --arch x86_64)
  echo "▸ Building ${APP_NAME} (${CONFIGURATION}, universal arm64 + x86_64)..."
elif [[ "$ARCH_MODE" == "x86_64" ]]; then
  ARCH_ARGS=(--arch x86_64)
  echo "▸ Building ${APP_NAME} (${CONFIGURATION}, Intel x86_64)..."
else
  echo "▸ Building ${APP_NAME} (${CONFIGURATION}, native arch)..."
fi

cd "$SCRIPT_DIR"
swift build -c "$CONFIGURATION" "${ARCH_ARGS[@]}"

BIN_DIR="$(swift build -c "$CONFIGURATION" "${ARCH_ARGS[@]}" --show-bin-path)"
BIN_PATH="$BIN_DIR/$APP_NAME"

if [[ ! -f "$BIN_PATH" ]]; then
  echo "✗ Built binary not found at $BIN_PATH" >&2
  exit 1
fi

echo "▸ Binary architectures:"
lipo -info "$BIN_PATH" || file "$BIN_PATH"

echo "▸ Assembling ${APP_BUNDLE}..."
rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

cp "$BIN_PATH" "$MACOS_DIR/$APP_NAME"
chmod +x "$MACOS_DIR/$APP_NAME"
cp "$SCRIPT_DIR/Resources/Info.plist" "$CONTENTS/Info.plist"

if [[ -f "$SCRIPT_DIR/Resources/AppIcon.png" ]]; then
  ICONSET="$DIST_DIR/${APP_NAME}.iconset"
  rm -rf "$ICONSET"
  mkdir -p "$ICONSET"
  sips -z 16 16     "$SCRIPT_DIR/Resources/AppIcon.png" --out "$ICONSET/icon_16x16.png" >/dev/null
  sips -z 32 32     "$SCRIPT_DIR/Resources/AppIcon.png" --out "$ICONSET/icon_16x16@2x.png" >/dev/null
  sips -z 32 32     "$SCRIPT_DIR/Resources/AppIcon.png" --out "$ICONSET/icon_32x32.png" >/dev/null
  sips -z 64 64     "$SCRIPT_DIR/Resources/AppIcon.png" --out "$ICONSET/icon_32x32@2x.png" >/dev/null
  sips -z 128 128   "$SCRIPT_DIR/Resources/AppIcon.png" --out "$ICONSET/icon_128x128.png" >/dev/null
  sips -z 256 256   "$SCRIPT_DIR/Resources/AppIcon.png" --out "$ICONSET/icon_128x128@2x.png" >/dev/null
  sips -z 256 256   "$SCRIPT_DIR/Resources/AppIcon.png" --out "$ICONSET/icon_256x256.png" >/dev/null
  sips -z 512 512   "$SCRIPT_DIR/Resources/AppIcon.png" --out "$ICONSET/icon_256x256@2x.png" >/dev/null
  sips -z 512 512   "$SCRIPT_DIR/Resources/AppIcon.png" --out "$ICONSET/icon_512x512.png" >/dev/null
  cp "$SCRIPT_DIR/Resources/AppIcon.png" "$ICONSET/icon_512x512@2x.png"
  iconutil -c icns "$ICONSET" -o "$RESOURCES_DIR/${APP_NAME}.icns"
  rm -rf "$ICONSET"
fi

echo "▸ Ad-hoc signing ${APP_BUNDLE}..."
codesign --force --deep --sign - "$APP_BUNDLE" >/dev/null 2>&1 || true

echo "✓ Done: $APP_BUNDLE"
