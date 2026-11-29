#!/bin/zsh
# Builds YAF in release mode and wraps it into build/YAF.app (ad-hoc signed).
set -euo pipefail
cd "$(dirname "$0")/.."
swift build -c release --product YAF
APP=build/YAF.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp .build/release/YAF "$APP/Contents/MacOS/YAF"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>dev.qluto.yaf</string>
  <key>CFBundleName</key><string>YAF</string>
  <key>CFBundleDisplayName</key><string>YAF</string>
  <key>CFBundleExecutable</key><string>YAF</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>26.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
</dict></plist>
PLIST
codesign --force --sign - "$APP"
echo "built $APP"
