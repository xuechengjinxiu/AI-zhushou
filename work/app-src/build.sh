#!/bin/zsh
set -euo pipefail

SCRIPT_DIR=${0:A:h}
ROOT_DIR=${SCRIPT_DIR:h:h}
BUILD_DIR="$ROOT_DIR/work/build"
OUTPUT_DIR="$ROOT_DIR/outputs"
APP="$OUTPUT_DIR/筑水帮手.app"
DMG="$OUTPUT_DIR/筑水帮手-macOS-arm64.dmg"
SERVER_SOURCE="$ROOT_DIR/work/codex-server/codex-app-server"
CODE_MODE_SOURCE="$ROOT_DIR/work/codex-server/codex-code-mode-host"

if [[ ! -x "$SERVER_SOURCE" ]]; then
  print -u2 "Missing app-server binary: $SERVER_SOURCE"
  exit 1
fi
if [[ ! -x "$CODE_MODE_SOURCE" ]]; then
  print -u2 "Missing code-mode host binary: $CODE_MODE_SOURCE"
  exit 1
fi

mkdir -p "$BUILD_DIR" "$OUTPUT_DIR"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

swiftc -O -target arm64-apple-macosx14.0 \
  -framework AppKit -framework PDFKit \
  "$SCRIPT_DIR/main.swift" \
  -o "$APP/Contents/MacOS/CodexGLM"

cp "$SCRIPT_DIR/Info.plist" "$APP/Contents/Info.plist"
install -m 755 "$SERVER_SOURCE" "$APP/Contents/Resources/codex-app-server"
install -m 755 "$CODE_MODE_SOURCE" "$APP/Contents/Resources/codex-code-mode-host"
cp "$ROOT_DIR/work/LICENSE-CODEX" "$APP/Contents/Resources/LICENSE-CODEX.txt"
cp "$ROOT_DIR/work/CODEX-BINARY-SOURCE.txt" "$APP/Contents/Resources/CODEX-BINARY-SOURCE.txt"

swift "$SCRIPT_DIR/make_icon.swift" "$BUILD_DIR/icon_1024.png"
ICONSET="$BUILD_DIR/AppIcon.iconset"
rm -rf "$ICONSET"
mkdir -p "$ICONSET"
sips -z 16 16 "$BUILD_DIR/icon_1024.png" --out "$ICONSET/icon_16x16.png" >/dev/null
sips -z 32 32 "$BUILD_DIR/icon_1024.png" --out "$ICONSET/icon_16x16@2x.png" >/dev/null
sips -z 32 32 "$BUILD_DIR/icon_1024.png" --out "$ICONSET/icon_32x32.png" >/dev/null
sips -z 64 64 "$BUILD_DIR/icon_1024.png" --out "$ICONSET/icon_32x32@2x.png" >/dev/null
sips -z 128 128 "$BUILD_DIR/icon_1024.png" --out "$ICONSET/icon_128x128.png" >/dev/null
sips -z 256 256 "$BUILD_DIR/icon_1024.png" --out "$ICONSET/icon_128x128@2x.png" >/dev/null
sips -z 256 256 "$BUILD_DIR/icon_1024.png" --out "$ICONSET/icon_256x256.png" >/dev/null
sips -z 512 512 "$BUILD_DIR/icon_1024.png" --out "$ICONSET/icon_256x256@2x.png" >/dev/null
sips -z 512 512 "$BUILD_DIR/icon_1024.png" --out "$ICONSET/icon_512x512.png" >/dev/null
cp "$BUILD_DIR/icon_1024.png" "$ICONSET/icon_512x512@2x.png"
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

# Ad-hoc signing is sufficient for local testing. Public distribution needs
# a Developer ID signature and Apple notarization.
codesign --force --deep --sign - "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"

STAGING="$BUILD_DIR/dmg"
rm -rf "$STAGING"
mkdir -p "$STAGING"
cp -R "$APP" "$STAGING/"
ln -s /Applications "$STAGING/Applications"
rm -f "$DMG"
hdiutil create -volname "筑水帮手" -srcfolder "$STAGING" -ov -format UDZO "$DMG" >/dev/null

print "$APP"
print "$DMG"
