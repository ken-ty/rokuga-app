#!/bin/bash
# 会議録画.app を組み立てる。engine/（文字起こし・OBS 操作のスクリプト）はアプリの中に同梱する。
#   app/build.sh            ~/Applications/会議録画.app に置く
#   app/build.sh <出力先>    指定した場所に置く（例: dist/）
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
DEST_DIR="${1:-$HOME/Applications}"
VERSION="$(sed -n 's/^version = "\(.*\)"/\1/p' "$ROOT/engine/pyproject.toml")"
BUILD="$(mktemp -d)"
trap 'rm -rf "$BUILD"' EXIT

APP="$BUILD/会議録画.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/engine"

/usr/bin/swiftc -O -parse-as-library -target arm64-apple-macos14 \
  "$HERE/main.swift" "$HERE/obs.swift" "$HERE/importer.swift" -o "$APP/Contents/MacOS/MeetingRecorder"

for f in process.py merge.py trim.py aec.py setup_obs.py rec-toggle stop-on-request.lua pyproject.toml uv.lock; do
  cp "$ROOT/engine/$f" "$APP/Contents/Resources/engine/"
done
chmod +x "$APP/Contents/Resources/engine/rec-toggle"

/usr/bin/swift "$HERE/make_icon.swift" "$BUILD/icon.png"
ICONSET="$BUILD/AppIcon.iconset"
mkdir -p "$ICONSET"
for s in 16 32 128 256 512; do
  /usr/bin/sips -z $s $s "$BUILD/icon.png" --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  /usr/bin/sips -z $((s * 2)) $((s * 2)) "$BUILD/icon.png" --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
/usr/bin/iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

cat >"$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>会議録画</string>
  <key>CFBundleDisplayName</key><string>会議録画</string>
  <key>CFBundleIdentifier</key><string>io.github.ken-ty.meeting-recorder</string>
  <key>CFBundleExecutable</key><string>MeetingRecorder</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
EOF

/usr/bin/codesign --force --deep --sign - "$APP" >/dev/null 2>&1
mkdir -p "$DEST_DIR"
rm -rf "$DEST_DIR/会議録画.app"
cp -R "$APP" "$DEST_DIR/"
echo "作りました: $DEST_DIR/会議録画.app"
