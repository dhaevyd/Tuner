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
FRAMEWORKS_DIR="$CONTENTS/Frameworks"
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
swift build -c "$CONFIGURATION" ${ARCH_ARGS[@]+"${ARCH_ARGS[@]}"}

BIN_DIR="$(swift build -c "$CONFIGURATION" ${ARCH_ARGS[@]+"${ARCH_ARGS[@]}"} --show-bin-path)"
BIN_PATH="$BIN_DIR/$APP_NAME"

if [[ ! -f "$BIN_PATH" ]]; then
  echo "✗ Built binary not found at $BIN_PATH" >&2
  exit 1
fi

echo "▸ Binary architectures:"
lipo -info "$BIN_PATH" || file "$BIN_PATH"

echo "▸ Assembling ${APP_BUNDLE}..."
rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$FRAMEWORKS_DIR" "$RESOURCES_DIR"

cp "$BIN_PATH" "$MACOS_DIR/$APP_NAME"
chmod +x "$MACOS_DIR/$APP_NAME"
cp "$SCRIPT_DIR/Resources/Info.plist" "$CONTENTS/Info.plist"

# Embed VLCKit.framework (required at runtime via @rpath/VLCKit.framework)
VLC_FRAMEWORK=""
for candidate in \
  "$BIN_DIR/VLCKit.framework" \
  "$SCRIPT_DIR/.build/artifacts/"*"/VLCKit/VLCKit.xcframework/macos-arm64_x86_64/VLCKit.framework" \
  "$SCRIPT_DIR/.build/artifacts/"*"/VLCKit/VLCKit.xcframework/macos-x86_64/VLCKit.framework"; do
  if [[ -d "$candidate" ]]; then
    VLC_FRAMEWORK="$candidate"
    break
  fi
done

if [[ -z "$VLC_FRAMEWORK" ]]; then
  VLC_FRAMEWORK="$(find "$SCRIPT_DIR/.build" -path "*macos*" -name "VLCKit.framework" -type d 2>/dev/null | head -n 1 || true)"
fi

if [[ -n "$VLC_FRAMEWORK" && -d "$VLC_FRAMEWORK" ]]; then
  echo "▸ Embedding $(basename "$VLC_FRAMEWORK") from $VLC_FRAMEWORK..."
  cp -R "$VLC_FRAMEWORK" "$FRAMEWORKS_DIR/"
  # Ensure executable searches Contents/Frameworks for VLCKit.framework
  if ! otool -l "$MACOS_DIR/$APP_NAME" | grep -q "@executable_path/../Frameworks"; then
    install_name_tool -add_rpath "@executable_path/../Frameworks" "$MACOS_DIR/$APP_NAME"
  fi
else
  echo "✗ Could not locate VLCKit.framework to embed!" >&2
  exit 1
fi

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
codesign --force --deep --sign - "$FRAMEWORKS_DIR/VLCKit.framework" >/dev/null 2>&1 || true
codesign --force --deep --sign - "$APP_BUNDLE" >/dev/null 2>&1 || true

# Refresh Finder / LaunchServices icon registration
touch "$APP_BUNDLE"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
if [[ -x "$LSREGISTER" ]]; then
  "$LSREGISTER" -f "$APP_BUNDLE" >/dev/null 2>&1 || true
fi

echo "▸ App bundle size:"
du -sh "$APP_BUNDLE"
echo "✓ Done: $APP_BUNDLE"
