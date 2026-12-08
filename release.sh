#!/bin/zsh
# Builds distributable archives in dist/: a .dmg (drag to Applications), a .zip, and SHA256SUMS.txt.
#
#   ./release.sh
#   SIGN_ID="Developer ID Application: Name (TEAMID)" NOTARY_PROFILE=leeway ./release.sh
#   SIGN_ID=<identity> NOTARY_KEY=AuthKey.p8 NOTARY_KEY_ID=<key id> NOTARY_ISSUER=<issuer id> ./release.sh
#
# Without SIGN_ID the app is ad-hoc signed: it runs, but macOS blocks the first launch until the user clicks
# Open Anyway in System Settings > Privacy & Security.
# With SIGN_ID and notary credentials (a profile saved once with `xcrun notarytool store-credentials`, or an
# App Store Connect API key) the app and the disk image are notarized and stapled, and open normally on any Mac.
# CI (.github/workflows/release.yml) runs this on a tag, with the API key from repository secrets.
set -e
cd "$(dirname "$0")"
[ -f .local.env ] && source ./.local.env
VERSION="$(cat VERSION)"
SIGN_ID="${SIGN_ID:--}"
APP="dist/Leeway.app"
ZIP="dist/Leeway-$VERSION.zip"
DMG="dist/Leeway-$VERSION.dmg"
rm -rf dist && mkdir dist

# A release never carries a machine's private identifier: .local.env may supply SIGN_ID and NOTARY_PROFILE,
# but the bundle id is the public default unless RELEASE_BUNDLE_ID says otherwise.
export SIGN_ID
NO_LOCAL_ENV=1 BUNDLE_ID="${RELEASE_BUNDLE_ID:-ai.cynaptix.leeway}" APP="$APP" LAUNCH=0 ./build.sh
"$APP/Contents/MacOS/Leeway" --selftest

# No extended attributes or resource forks in an archive: nothing from the build machine travels with it.
pack_zip() { rm -f "$ZIP"; ditto -c -k --norsrc --noextattr --keepParent "$APP" "$ZIP"; }
NOTARIZE=0
if [ "$SIGN_ID" != "-" ] && { [ -n "$NOTARY_PROFILE" ] || [ -n "$NOTARY_KEY" ]; }; then NOTARIZE=1; fi
# Submits a file and waits. notarytool can exit 0 for a rejected submission, so the status is checked here and
# Apple's log printed on failure.
notarize() {
  local auth out
  if [ -n "$NOTARY_KEY" ]; then auth=(--key "$NOTARY_KEY" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER")
  else auth=(--keychain-profile "$NOTARY_PROFILE"); fi
  out="$(mktemp)"
  xcrun notarytool submit "$1" "${auth[@]}" --wait --output-format json > "$out" || true
  local sub_status="$(plutil -extract status raw -o - "$out" 2>/dev/null)" sub_id="$(plutil -extract id raw -o - "$out" 2>/dev/null)"
  rm -f "$out"
  echo "Notarization of $1: ${sub_status:-no reply}"
  if [ "$sub_status" != "Accepted" ]; then
    [ -n "$sub_id" ] && xcrun notarytool log "$sub_id" "${auth[@]}"
    return 1
  fi
}

pack_zip
if [ "$NOTARIZE" = 1 ]; then
  notarize "$ZIP"
  xcrun stapler staple "$APP"
  pack_zip
fi

STAGE="$(mktemp -d)"
ditto --norsrc --noextattr "$APP" "$STAGE/Leeway.app"
ln -s /Applications "$STAGE/Applications"
hdiutil create -quiet -volname "Leeway $VERSION" -srcfolder "$STAGE" -fs HFS+ -format UDZO -ov "$DMG"
rm -rf "$STAGE"
if [ "$SIGN_ID" != "-" ]; then
  codesign --force --timestamp --sign "$SIGN_ID" "$DMG"
  if [ "$NOTARIZE" = 1 ]; then
    notarize "$DMG"
    xcrun stapler staple "$DMG"
  fi
fi
# A notarized release must pass the same check macOS makes on a downloaded copy, or it doesn't ship.
if [ "$NOTARIZE" = 1 ]; then
  xcrun stapler validate "$APP" && xcrun stapler validate "$DMG"
  spctl --assess --type execute -vv "$APP"
  spctl --assess --type open --context context:primary-signature -vv "$DMG"
fi

./check-secrets.sh
(cd dist && shasum -a 256 Leeway-$VERSION.dmg Leeway-$VERSION.zip > SHA256SUMS.txt && cat SHA256SUMS.txt)
