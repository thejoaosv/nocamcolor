#!/bin/sh
# Builds "NoCam Color.app" (Apple silicon + Intel) from the Xcode project into this folder, then runs the color-math
# self-check. The Xcode project is the one source of settings: open it to change the name, version or bundle ID.
set -e
cd "$(dirname "$0")"
APP="NoCam Color.app"
xcodebuild -project Nocamcolor.xcodeproj -scheme Nocamcolor -configuration Release -destination 'generic/platform=macOS' \
  -derivedDataPath build/xcode -allowProvisioningUpdates -quiet build
rm -rf "$APP" && cp -R "build/xcode/Build/Products/Release/$APP" .
"$APP/Contents/MacOS/NoCam Color" --selftest
echo "built $APP ($(lipo -archs "$APP/Contents/MacOS/NoCam Color")). Install: cp -R \"$APP\" /Applications/"
