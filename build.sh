#!/bin/zsh
# Build «Подих.app» into /Applications (menu bar app + root helper inside Resources).
# PODYKH_OUT=<dir> builds there instead and leaves the installed app and the running one alone (used by scripts/package.sh).
# The helper itself is installed separately from the app's menu (asks for the password).
set -e
cd "${0:A:h}"
OUT="${PODYKH_OUT:-/Applications}"
APP="$OUT/Подих.app"
B=build; rm -rf $B; mkdir -p $B
swiftc -O -parse-as-library -swift-version 5 -o $B/Vitrets Shared.swift System.swift App.swift -framework AppKit -framework SwiftUI -framework ServiceManagement -framework UserNotifications 2>&1 | grep -v warning || true
swiftc -O -parse-as-library -swift-version 5 -o $B/VitretsHelper Shared.swift HogGuard.swift Helper.swift 2>&1 | grep -v warning || true
[[ -x $B/Vitrets && -x $B/VitretsHelper ]]
$B/Vitrets --icon $B/icon.png
mkdir $B/icon.iconset
for s in 16 32 128 256 512; do
  sips -z $s $s $B/icon.png --out $B/icon.iconset/icon_${s}x${s}.png >/dev/null
  sips -z $((s*2)) $((s*2)) $B/icon.png --out $B/icon.iconset/icon_${s}x${s}@2x.png >/dev/null
done
iconutil -c icns $B/icon.iconset -o $B/AppIcon.icns
if [[ -z "$PODYKH_OUT" ]]; then
  pkill -x Vitrets 2>/dev/null || true
  rm -rf "/Applications/Вітерець.app"   # old name (renamed to Подих 2026-12-12)
fi
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp $B/Vitrets "$APP/Contents/MacOS/"
cp $B/VitretsHelper $B/AppIcon.icns install-helper.sh uninstall-helper.sh "$APP/Contents/Resources/"
cat > "$APP/Contents/Info.plist" <<'PL'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Подих</string>
  <key>CFBundleDisplayName</key><string>Подих</string>
  <key>CFBundleIdentifier</key><string>ua.slava.vitrets</string>
  <key>CFBundleExecutable</key><string>Vitrets</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.2.1</string>
  <key>CFBundleVersion</key><string>4</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
</dict></plist>
PL
SIGN_ID="-"; security find-identity -v -p codesigning 2>/dev/null | grep -q '"Kadr Dev"' && SIGN_ID="Kadr Dev"
codesign --force --identifier "ua.slava.vitrets.helper" --sign "$SIGN_ID" "$APP/Contents/Resources/VitretsHelper"
codesign --force --identifier "ua.slava.vitrets" --sign "$SIGN_ID" "$APP"
touch "$APP"
echo "OK → $APP"
# Running helper keeps the old binary until reinstalled from the menu.
