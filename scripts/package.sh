#!/bin/zsh
# Packs Podykh.dmg and Podykh.zip into dist/ (built with the same build.sh, signed like the installed app).
# Does not touch /Applications or the running app.
set -e
cd "${0:A:h}/.."
rm -rf dist; mkdir -p dist/stage
PODYKH_OUT="$PWD/dist/stage" ./build.sh
APP="dist/stage/Подих.app"
VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")
mkdir dist/dmg && cp -R "$APP" dist/dmg/ && ln -s /Applications dist/dmg/Applications
hdiutil create -quiet -volname "Подих $VERSION" -srcfolder dist/dmg -ov -format UDZO dist/Podykh.dmg
ditto -c -k --keepParent "$APP" dist/Podykh.zip
rm -rf dist/stage dist/dmg
ls -la dist
echo "OK: dist/Podykh.dmg + dist/Podykh.zip (version $VERSION)"
