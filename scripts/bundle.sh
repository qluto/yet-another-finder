#!/bin/zsh
# Builds YAF in release mode and wraps it into build/YAF.app.
# Signing: $YAF_SIGN_IDENTITY if set, else the first "Developer ID Application" identity in the
# keychain (hardened runtime + secure timestamp, notarization-ready), else ad-hoc as a fallback.
# A stable Developer ID keeps the app's code identity across rebuilds, so macOS privacy grants
# (folder access etc.) survive updates.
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
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleIconName</key><string>AppIcon</string>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleLocalizations</key><array><string>en</string><string>ja</string></array>
  <key>CFBundleURLTypes</key>
  <array><dict>
    <key>CFBundleURLName</key><string>dev.qluto.yaf</string>
    <key>CFBundleURLSchemes</key><array><string>yaf</string></array>
  </dict></array>
</dict></plist>
PLIST
# App icon: Resources/AppIcon.icon (Icon Composer; layered SVGs → Liquid Glass) compiled by actool
# into Assets.car (default/dark/tinted/clear renditions) plus an AppIcon.icns fallback.
mkdir -p "$APP/Contents/Resources" build/actool
xcrun actool Resources/AppIcon.icon --compile "$APP/Contents/Resources" --platform macosx --target-device mac \
  --minimum-deployment-target 26.0 --app-icon AppIcon --output-partial-info-plist build/actool/partial.plist \
  --errors --warnings --output-format human-readable-text >/dev/null
# Command-line launcher, shipped inside the app so it always matches this build.
mkdir -p "$APP/Contents/Resources"
cp scripts/yaf "$APP/Contents/Resources/yaf"
chmod +x "$APP/Contents/Resources/yaf"
IDENTITY="${YAF_SIGN_IDENTITY:-$(security find-identity -v -p codesigning | sed -nE 's/.*"(Developer ID Application:[^"]*)".*/\1/p' | head -1)}"
if [[ -n "$IDENTITY" ]]; then
  codesign --force --options runtime --timestamp --sign "$IDENTITY" "$APP"
  echo "signed with: $IDENTITY"
else
  echo "warning: no Developer ID identity found; signing ad-hoc" >&2
  codesign --force --sign - "$APP"
fi
codesign --verify --strict "$APP"
echo "built $APP"
