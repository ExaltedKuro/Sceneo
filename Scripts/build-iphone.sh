#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
: "${RUNNER_TEMP:?}" "${GITHUB_SHA:?}" "${GITHUB_RUN_NUMBER:?}" "${GITHUB_OUTPUT:?}"
output=$(mktemp -d "$RUNNER_TEMP/iphone.XXXXXX")
derived="$output/DerivedData"
export COPYFILE_DISABLE=1
xcodebuild -project Sceneo.xcodeproj -scheme Sceneo -configuration Release \
  -sdk iphoneos -destination 'generic/platform=iOS' -derivedDataPath "$derived" \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CURRENT_PROJECT_VERSION="$GITHUB_RUN_NUMBER" \
  ARCHS=arm64 ONLY_ACTIVE_ARCH=NO build
app="$derived/Build/Products/Release-iphoneos/Sceneo.app"
plist="$app/Info.plist"
framework="Frameworks/AMSMB2.framework/AMSMB2"
test -d "$app"
plutil -lint "$plist"
test -s "$app/Assets.car"
test "$(plutil -extract CFBundleIcons.CFBundlePrimaryIcon.CFBundleIconName raw "$plist")" = AppIcon
test "$(plutil -extract CADisableMinimumFrameDurationOnPhone raw "$plist")" = true
test "$(plutil -extract CFBundleSupportedPlatforms.0 raw "$plist")" = iPhoneOS
test "$(plutil -extract CFBundleIdentifier raw "$plist")" = local.sceneo.development
test "$(plutil -extract CFBundleVersion raw "$plist")" = "$GITHUB_RUN_NUMBER"
for binary in Sceneo "$framework" Frameworks/VLCKit.framework/VLCKit; do
  test -x "$app/$binary"
  echo "Verifying $binary"
  xcrun lipo "$app/$binary" -verify_arch arm64
  xcrun vtool -show-build "$app/$binary" | tee "$output/platform.txt"
  grep -Ei 'platform[[:space:]]+IOS[[:space:]]*$' "$output/platform.txt"
done
otool -L "$app/Sceneo" | grep -F '@rpath/AMSMB2.framework/AMSMB2'
otool -L "$app/Sceneo" | grep -F '@rpath/VLCKit.framework/VLCKit'
if find "$app" \( -name '*.mobileprovision' -o -name '*.p12' -o -name '*.mp4' -o -name '*.mkv' -o -name '*.p8' -o -name '*.key' -o -name '*.debug.dylib' \) | grep .; then
  echo 'Unexpected provisioning data, private keys, test media or debug files'
  exit 1
fi
mkdir "$output/Payload"
ditto --norsrc --noextattr "$app" "$output/Payload/Sceneo.app"
(cd "$output" && /usr/bin/zip -qyr Sceneo.ipa Payload)
ipa="$output/Sceneo.ipa"
unzip -tq "$ipa"
digest=$(shasum -a 256 "$ipa" | awk '{print $1}')
echo "SCENEO_IPA_SHA256=$digest"
echo "Unsigned iPhone Release build $GITHUB_RUN_NUMBER from $GITHUB_SHA" >> "$GITHUB_STEP_SUMMARY"
echo "SHA-256: $digest" >> "$GITHUB_STEP_SUMMARY"
ssl="$(brew --prefix openssl@3)/bin/openssl"
"$ssl" x509 -in Scripts/device-recipient.crt -checkend 0 -noout
"$ssl" cms -encrypt -binary -aes-256-cbc -in "$ipa" -outform DER \
  -out "$output/Sceneo.ipa.cms" Scripts/device-recipient.crt
echo "package=$output/Sceneo.ipa.cms" >> "$GITHUB_OUTPUT"
