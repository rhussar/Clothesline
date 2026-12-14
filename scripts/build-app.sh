#!/bin/bash
# Builds Clothesline.app into ./build without needing Xcode.
# Usage: scripts/build-app.sh [debug|release]
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${1:-release}"
DESTINATION="build/Clothesline.app"
VERSION="1.0.1"

# Builds one architecture and prints the binary's path.
# The Command Line Tools for macOS 27 ship an SDK whose SwiftUI needs a macro
# plugin they do not include. If the default SDK fails, fall back to the
# newest macOS 26 SDK installed alongside it.
build_arch() {
  local triple="$1-apple-macosx14.0"
  if [ -z "${SDKROOT:-}" ] && ! swift build -c "$CONFIG" --triple "$triple" >&2; then
    FALLBACK="$(ls -d /Library/Developer/CommandLineTools/SDKs/MacOSX26*.sdk 2>/dev/null | sort -V | tail -1)"
    if [ -z "$FALLBACK" ]; then exit 1; fi
    echo "Retrying with $FALLBACK" >&2
    export SDKROOT="$FALLBACK"
  fi
  if [ -n "${SDKROOT:-}" ]; then swift build -c "$CONFIG" --triple "$triple" >&2; fi
  cp "$(swift build -c "$CONFIG" --triple "$triple" --show-bin-path)/Clothesline" "$OUT/Clothesline-$1"
}

# A universal binary, so it runs on Apple silicon and on Intel Macs, from
# macOS 14 Sonoma onwards.
case "${ARCHS:-arm64 x86_64}" in
  "arm64 x86_64") ARCHITECTURES=(arm64 x86_64) ;;
  arm64) ARCHITECTURES=(arm64) ;;
  x86_64) ARCHITECTURES=(x86_64) ;;
  *) echo 'Set ARCHS to "arm64 x86_64", "arm64", or "x86_64".' >&2; exit 2 ;;
esac

OUT="$(mktemp -d)"
trap 'rm -rf "$OUT"' EXIT
APP="$OUT/Clothesline.app"
BINARIES=()
for arch in "${ARCHITECTURES[@]}"; do
  build_arch "$arch"
  BINARIES+=("$OUT/Clothesline-$arch")
done
lipo -create "${BINARIES[@]}" -output "$OUT/Clothesline"
BIN="$OUT/Clothesline"

mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Clothesline"
cp -X LICENSE "$APP/Contents/Resources/LICENSE.txt"

SPARKLE_ARTIFACT=".build/artifacts/$(basename "$PWD" | tr '[:upper:]' '[:lower:]')/Sparkle"
SPARKLE="$APP/Contents/Frameworks/Sparkle.framework"
ditto --norsrc --noextattr "$SPARKLE_ARTIFACT/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework" "$SPARKLE"
cp -X "$SPARKLE_ARTIFACT/LICENSE" "$APP/Contents/Resources/Sparkle-LICENSE.txt"

# Icon
WORK="$OUT"
swift scripts/make-icon.swift "$WORK/icon.png"
ICONSET="$WORK/Clothesline.iconset"
mkdir -p "$ICONSET"
for s in 16 32 128 256 512; do
  sips -z $s $s "$WORK/icon.png" --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  sips -z $((s*2)) $((s*2)) "$WORK/icon.png" --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/Clothesline.icns"

# Translations: one folder per language, listed in Info.plist so macOS knows
# which languages the app speaks.
LANGUAGES=""
for dir in Sources/Clothesline/Resources/*.lproj; do
  cp -RX "$dir" "$APP/Contents/Resources/"
  LANGUAGES="$LANGUAGES<string>$(basename "$dir" .lproj)</string>"
done

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Clothesline</string>
  <key>CFBundleDisplayName</key><string>Clothesline</string>
  <key>CFBundleIdentifier</key><string>com.ronanhussar.clothesline</string>
  <key>CFBundleExecutable</key><string>Clothesline</string>
  <key>CFBundleIconFile</key><string>Clothesline</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${VERSION}</string>
  <key>CFBundleVersion</key><string>${VERSION}</string>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleLocalizations</key><array>${LANGUAGES}</array>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>SUFeedURL</key><string>https://github.com/rhussar/Clothesline/releases/latest/download/appcast.xml</string>
  <key>SUPublicEDKey</key><string>fAmKD9cVr/cNdUem0uPkGZUME3E43nTNf8XCMqymUsE=</string>
  <key>SUEnableAutomaticChecks</key><true/>
  <key>SUVerifyUpdateBeforeExtraction</key><true/>
  <key>SURequireSignedFeed</key><true/>
  <key>SURequireFeedBundleIdentifier</key><true/>
  <key>SUAllowsPackageUpdates</key><false/>
  <key>NSDesktopFolderUsageDescription</key>
  <string>Clothesline watches the folder where macOS saves your screenshots so it can hang them on the line.</string>
  <key>NSDocumentsFolderUsageDescription</key>
  <string>Clothesline watches the folder you chose so it can hang new images on the line.</string>
  <key>NSDownloadsFolderUsageDescription</key>
  <string>Clothesline watches the folder you chose so it can hang new images on the line.</string>
  <key>NSServices</key>
  <array>
    <dict>
      <key>NSMenuItem</key><dict><key>default</key><string>Hang on Clothesline</string></dict>
      <key>NSMessage</key><string>hangOnLine</string>
      <key>NSPortName</key><string>Clothesline</string>
      <key>NSRequiredContext</key><dict/>
      <key>NSSendFileTypes</key><array><string>public.image</string><string>public.plain-text</string><string>public.rtf</string></array>
    </dict>
  </array>
</dict>
</plist>
PLIST

# Sign with a Developer ID when one is in the keychain (or SIGN_IDENTITY is
# set), with the hardened runtime and a secure timestamp that notarization
# requires. Without one, sign ad hoc so the app still runs locally.
IDENTITY="${SIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Developer ID Application/{print $2; exit}')}"
SIGN_FLAGS=(--force --sign "${IDENTITY:--}")
if [ -n "$IDENTITY" ] && [ "$IDENTITY" != "-" ]; then
  SIGN_FLAGS+=(--options runtime --timestamp)
fi
codesign "${SIGN_FLAGS[@]}" "$SPARKLE/Versions/B/XPCServices/Installer.xpc"
codesign "${SIGN_FLAGS[@]}" --preserve-metadata=entitlements "$SPARKLE/Versions/B/XPCServices/Downloader.xpc"
codesign "${SIGN_FLAGS[@]}" "$SPARKLE/Versions/B/Autoupdate"
codesign "${SIGN_FLAGS[@]}" "$SPARKLE/Versions/B/Updater.app"
codesign "${SIGN_FLAGS[@]}" "$SPARKLE"
codesign "${SIGN_FLAGS[@]}" "$APP"
codesign --verify --deep --strict "$APP"
mkdir -p build
rm -rf "$DESTINATION"
ditto --norsrc --noextattr "$APP" "$DESTINATION"
echo "Built $DESTINATION"
