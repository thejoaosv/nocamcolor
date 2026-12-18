#!/bin/sh
# Builds NoCamColor.dmg to share: Developer ID signed, hardened runtime, notarized by Apple and stapled, so it opens
# on any Mac without a Gatekeeper warning.
#
# Once per Mac:
#   1. A "Developer ID Application" certificate in your keychain:
#      Xcode > Settings > Accounts > your team > Manage Certificates > + > Developer ID Application
#   2. Notary credentials (asks for an app-specific password from account.apple.com):
#      xcrun notarytool store-credentials nocamcolor --apple-id <your Apple ID> --team-id <your team ID>
#
# SIGN_ID="Apple Development: …" (or SIGN_ID=-) ./release.sh makes an un-notarized DMG for your own Macs instead.
set -e
cd "$(dirname "$0")"
PROFILE="${NOTARY_PROFILE:-nocamcolor}"
ID="${SIGN_ID:-$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application:[^"]*\)".*/\1/p' | head -n 1)}"
[ -n "$ID" ] || { echo "No Developer ID Application certificate in your keychain. See the top of release.sh."; exit 1; }

./build.sh
APP="NoCam Color.app" DMG=NoCamColor.dmg
codesign --force --options runtime --timestamp --sign "$ID" "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"

# the Finder window: compact, app beside Applications with an arrow between (layout in design/dmg.py)
rm -f "$DMG"
uvx dmgbuild -s design/dmg.py -D app="$APP" "NoCam Color" "$DMG"
codesign --timestamp --sign "$ID" "$DMG"

case "$ID" in "Developer ID Application"*) ;; *) echo "built $DMG (signed with \"$ID\", not notarized: for your own Macs)"; exit 0;; esac
xcrun notarytool submit "$DMG" --keychain-profile "$PROFILE" --wait | tee build/notary.txt
grep -q "status: Accepted" build/notary.txt || { echo "Notarization failed. Log: xcrun notarytool log <id> --keychain-profile $PROFILE"; exit 1; }
xcrun stapler staple "$DMG"
spctl --assess --type open --context context:primary-signature --verbose "$DMG"
echo "built $DMG: signed, notarized and stapled, ready to share"
