#!/bin/bash
# Build the universal app first with scripts/build-app.sh.
# Usage: scripts/prepare-release.sh <notary-keychain-profile> <release-notes.md>
set -euo pipefail

if [ "$#" -ne 2 ]; then
  echo "Usage: $0 <notary-keychain-profile> <release-notes.md>" >&2
  exit 2
fi

PROFILE="$1"
NOTES="$(cd "$(dirname "$2")" && pwd)/$(basename "$2")"
test -s "$NOTES"
cd "$(dirname "$0")/.."

APP="$PWD/build/Clothesline.app"
INFO="$APP/Contents/Info.plist"
VERSION="$(plutil -extract CFBundleShortVersionString raw "$INFO")"
BUNDLE_ID="$(plutil -extract CFBundleIdentifier raw "$INFO")"
SPARKLE_TOOLS="$PWD/.build/artifacts/$(basename "$PWD" | tr '[:upper:]' '[:lower:]')/Sparkle/bin"
RELEASE_URL="https://github.com/rhussar/Clothesline/releases/tag/v$VERSION"

if [ "$("$SPARKLE_TOOLS/generate_keys" --account "$BUNDLE_ID" -p)" != "$(plutil -extract SUPublicEDKey raw "$INFO")" ]; then
  echo "The Sparkle key in the Keychain does not match this build." >&2
  exit 1
fi

IDENTITY="${SIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Developer ID Application/{print $2; exit}')}"
if [ -z "$IDENTITY" ] || [ "$IDENTITY" = "-" ]; then
  echo "A Developer ID Application signing identity is required." >&2
  exit 1
fi

RESULT="$(mktemp -d "$PWD/build/release-$VERSION.XXXXXX")"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/image" "$WORK/assets" "$WORK/appcast"
# Stage outside the checkout so a file sync client can't add metadata to
# the app bundle while it is being packaged.
ditto --norsrc --noextattr "$APP" "$WORK/image/Clothesline.app"
codesign --verify --deep --strict "$WORK/image/Clothesline.app"
ln -s /Applications "$WORK/image/Applications"

DMG="$WORK/assets/Clothesline.dmg"
ZIP="$WORK/appcast/Clothesline.zip"
hdiutil create -volname Clothesline -srcfolder "$WORK/image" -fs APFS -format ULFO "$DMG"
codesign --sign "$IDENTITY" --timestamp "$DMG"
xcrun notarytool submit "$DMG" --keychain-profile "$PROFILE" --wait --timeout 15m --output-format json | tee "$RESULT/notary.json"
if [ "$(plutil -extract status raw -expect string "$RESULT/notary.json")" != Accepted ]; then
  echo "Apple did not accept the DMG. See the submission ID in $RESULT/notary.json." >&2
  exit 1
fi

# Apple issues tickets for the DMG and the app inside it. Use the app's
# ticket in the ZIP so it can also be verified offline.
xcrun stapler staple "$DMG"
xcrun stapler staple "$WORK/image/Clothesline.app"
xcrun stapler validate "$DMG"
xcrun stapler validate "$WORK/image/Clothesline.app"
codesign --verify --deep --strict "$WORK/image/Clothesline.app"
ditto -c -k --sequesterRsrc --keepParent "$WORK/image/Clothesline.app" "$ZIP"

cp "$NOTES" "$WORK/appcast/Clothesline.md"
"$SPARKLE_TOOLS/generate_appcast" --account "$BUNDLE_ID" \
  --download-url-prefix "https://github.com/rhussar/Clothesline/releases/download/v$VERSION/" \
  --link "$RELEASE_URL" --embed-release-notes --maximum-deltas 0 \
  -o "$WORK/assets/appcast.xml" "$WORK/appcast"
"$SPARKLE_TOOLS/sign_update" --account "$BUNDLE_ID" --verify "$WORK/assets/appcast.xml"
SIGNATURE="$(xmllint --xpath 'string(//enclosure/@*[local-name()="edSignature"])' "$WORK/assets/appcast.xml")"
"$SPARKLE_TOOLS/sign_update" --account "$BUNDLE_ID" --verify "$ZIP" "$SIGNATURE"
mv "$ZIP" "$WORK/assets/"
ditto "$WORK/assets" "$RESULT/assets"
echo "Prepared $RESULT/assets"
