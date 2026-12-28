#!/bin/zsh
# Builds dist/Eskeleh.app.
#   --install  also copies it to /Applications and opens it
#   --zip      builds for Apple silicon and Intel, and makes dist/Eskeleh.zip
# VERSION=1.2.3 sets the version.
set -euo pipefail
cd "${0:A:h}/.."

NAME=Eskeleh
ID=io.github.mahtifarahani.eskeleh
VERSION=${VERSION:-0.1.0}
APP=dist/$NAME.app

BUILD=(-c release)
[[ "${1:-}" == "--zip" ]] && BUILD+=(--arch arm64 --arch x86_64 --scratch-path .build-universal)
swift build $BUILD --product $NAME
BIN=$(swift build $BUILD --show-bin-path)/$NAME

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/$NAME"
strip -x "$APP/Contents/MacOS/$NAME"
cp -R Resources/Icons "$APP/Contents/Resources/Icons"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>$NAME</string>
  <key>CFBundleDisplayName</key><string>$NAME</string>
  <key>CFBundleIdentifier</key><string>$ID</string>
  <key>CFBundleExecutable</key><string>$NAME</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
codesign --force --sign - "$APP"
codesign --verify --strict "$APP"
echo "Built $APP"

if [[ "${1:-}" == "--zip" ]]; then
  rm -f "dist/$NAME.zip"
  ditto -c -k --keepParent "$APP" "dist/$NAME.zip"
  echo "Built dist/$NAME.zip"
fi

if [[ "${1:-}" == "--install" ]]; then
  pkill -x $NAME || true
  for _ in {1..50}; do pgrep -xq $NAME || break; sleep 0.1; done
  rm -rf "/Applications/$NAME.app"
  cp -R "$APP" /Applications/
  open "/Applications/$NAME.app"
fi
