#!/bin/zsh
# Builds SadeDisplay.app signed with a Developer ID certificate and packs it into
# dist/SadeDisplay-<version>-<arch>.dmg, with an Applications shortcut next to it.
#
#   SIGN_IDENTITY   "Developer ID Application: Name (TEAMID)". Defaults to the
#                   first Developer ID Application identity in the keychain.
#   NOTARY_PROFILE  notarytool keychain profile (create one with
#                   `xcrun notarytool store-credentials <name>`). Without it the
#                   image is signed but not notarized.
set -euo pipefail
cd "${0:A:h}"

identity="${SIGN_IDENTITY:-$(security find-identity -v -p codesigning | grep -o '"Developer ID Application: [^"]*"' | head -1 | tr -d '"' || true)}"
if [[ -z "$identity" ]]; then
  echo "error: no Developer ID Application certificate found; set SIGN_IDENTITY" >&2
  exit 1
fi

SIGN_IDENTITY="$identity" ./build.sh

app="build/SadeDisplay.app"
version=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" Info.plist)
dmg="dist/SadeDisplay-$version-$(uname -m).dmg"

stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
ditto "$app" "$stage/SadeDisplay.app"
ln -s /Applications "$stage/Applications"

mkdir -p dist
rm -f "$dmg"
hdiutil create -quiet -volname "SadeDisplay" -srcfolder "$stage" -ov -format UDZO -fs HFS+ "$dmg"
codesign --force --timestamp --sign "$identity" "$dmg"

if [[ -n "${NOTARY_PROFILE:-}" ]]; then
  xcrun notarytool submit "$dmg" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$dmg"
  echo "Built $dmg (signed and notarized)"
else
  echo "Built $dmg (signed, not notarized: set NOTARY_PROFILE to notarize)"
fi
