#!/bin/zsh
set -euo pipefail

SCRIPT_DIR=${0:A:h}
ROOT_DIR=${SCRIPT_DIR:h:h}
BUILD_DIR="$ROOT_DIR/work/build"
OUTPUT_DIR="$ROOT_DIR/outputs"
BINARY_SOURCE="$ROOT_DIR/work/CODEX-BINARY-SOURCE.txt"
MAC_ARCH="${MAC_ARCH:-$(uname -m)}"
case "$MAC_ARCH" in
  arm64)
    CODEX_PACKAGE_ARCH="darwin-arm64"
    CODEX_TARGET="aarch64-apple-darwin"
    ;;
  x86_64)
    CODEX_PACKAGE_ARCH="darwin-x64"
    CODEX_TARGET="x86_64-apple-darwin"
    ;;
  *)
    print -u2 "Unsupported Mac architecture: $MAC_ARCH (expected arm64 or x86_64)"
    exit 1
    ;;
esac
APP="$BUILD_DIR/筑手-${MAC_ARCH}.app"
SERVER_SOURCE="$ROOT_DIR/work/codex-server/codex-app-server"
CODE_MODE_SOURCE="$ROOT_DIR/work/codex-server/codex-code-mode-host"
CODEX_PACKAGE_ROOT="$BUILD_DIR/codex-${MAC_ARCH}"
CODEX_PACKAGE_ARCHIVE="$BUILD_DIR/openai-codex-0.154.0-${CODEX_PACKAGE_ARCH}.tgz"

APP_VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$SCRIPT_DIR/Info.plist")
APP_BUILD=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$SCRIPT_DIR/Info.plist")
DMG="$OUTPUT_DIR/筑手-macOS-${MAC_ARCH}-v${APP_VERSION}-build${APP_BUILD}.dmg"
mkdir -p "$BUILD_DIR" "$OUTPUT_DIR"

if ! lipo "$SERVER_SOURCE" -verify_arch "$MAC_ARCH" >/dev/null 2>&1 \
  || ! lipo "$CODE_MODE_SOURCE" -verify_arch "$MAC_ARCH" >/dev/null 2>&1; then
  if [[ ! -f "$CODEX_PACKAGE_ARCHIVE" ]]; then
    npm pack "@openai/codex@0.154.0-${CODEX_PACKAGE_ARCH}" --pack-destination "$BUILD_DIR" >/dev/null
  fi
  mkdir -p "$CODEX_PACKAGE_ROOT"
  tar -xzf "$CODEX_PACKAGE_ARCHIVE" -C "$CODEX_PACKAGE_ROOT"
  PACKAGE_BIN="$CODEX_PACKAGE_ROOT/package/vendor/$CODEX_TARGET/bin"
  SERVER_SOURCE="$PACKAGE_BIN/codex"
  CODE_MODE_SOURCE="$PACKAGE_BIN/codex-code-mode-host"
fi

if [[ ! -x "$SERVER_SOURCE" ]]; then
  print -u2 "Missing app-server binary: $SERVER_SOURCE"
  exit 1
fi
if [[ ! -x "$CODE_MODE_SOURCE" ]]; then
  print -u2 "Missing code-mode host binary: $CODE_MODE_SOURCE"
  exit 1
fi
lipo "$SERVER_SOURCE" -verify_arch "$MAC_ARCH"
lipo "$CODE_MODE_SOURCE" -verify_arch "$MAC_ARCH"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

swiftc -O -target "${MAC_ARCH}-apple-macosx14.0" \
  -framework AppKit -framework PDFKit \
  "$SCRIPT_DIR/main.swift" \
  -o "$APP/Contents/MacOS/CodexGLM"

cp "$ROOT_DIR/work/windows-app/conversation-background.jpg" "$APP/Contents/Resources/"
cp "$SCRIPT_DIR/Info.plist" "$APP/Contents/Info.plist"
install -m 755 "$SERVER_SOURCE" "$APP/Contents/Resources/codex-app-server"
install -m 755 "$CODE_MODE_SOURCE" "$APP/Contents/Resources/codex-code-mode-host"
cp "$ROOT_DIR/work/LICENSE-CODEX" "$APP/Contents/Resources/LICENSE-CODEX.txt"
cp "$BINARY_SOURCE" "$APP/Contents/Resources/CODEX-BINARY-SOURCE.txt"

ICON_PNG="$BUILD_DIR/icon_1024-${MAC_ARCH}.png"
swift "$SCRIPT_DIR/make_icon.swift" "$ICON_PNG"
ICONSET="$BUILD_DIR/${MAC_ARCH}/AppIcon.iconset"
rm -rf "$ICONSET"
mkdir -p "$ICONSET"
sips -z 16 16 "$ICON_PNG" --out "$ICONSET/icon_16x16.png" >/dev/null
sips -z 32 32 "$ICON_PNG" --out "$ICONSET/icon_16x16@2x.png" >/dev/null
sips -z 32 32 "$ICON_PNG" --out "$ICONSET/icon_32x32.png" >/dev/null
sips -z 64 64 "$ICON_PNG" --out "$ICONSET/icon_32x32@2x.png" >/dev/null
sips -z 128 128 "$ICON_PNG" --out "$ICONSET/icon_128x128.png" >/dev/null
sips -z 256 256 "$ICON_PNG" --out "$ICONSET/icon_128x128@2x.png" >/dev/null
sips -z 256 256 "$ICON_PNG" --out "$ICONSET/icon_256x256.png" >/dev/null
sips -z 512 512 "$ICON_PNG" --out "$ICONSET/icon_256x256@2x.png" >/dev/null
sips -z 512 512 "$ICON_PNG" --out "$ICONSET/icon_512x512.png" >/dev/null
cp "$ICON_PNG" "$ICONSET/icon_512x512@2x.png"
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

# Ad-hoc signing is sufficient for local testing. Public distribution needs
# a Developer ID signature and Apple notarization.
codesign --force --deep --sign - "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"

STAGING="$BUILD_DIR/dmg-${MAC_ARCH}"
rm -rf "$STAGING"
mkdir -p "$STAGING"
cp -R "$APP" "$STAGING/筑手.app"
ln -s /Applications "$STAGING/Applications"
rm -f "$DMG"
hdiutil create -volname "筑手" -srcfolder "$STAGING" -ov -format UDZO "$DMG" >/dev/null

print "$APP"
print "$DMG"
