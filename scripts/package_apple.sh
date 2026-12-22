#!/bin/bash
set -euo pipefail
platform=$1
version=$(sed -n 's/^version: \([^+]*\).*/\1/p' pubspec.yaml)
core_version=$(sed -n 's/^core.version=//p' dependencies.properties)
test -n "$core_version"
mkdir -p out
if [ "$platform" = macos ]; then
  app='build/macos/Build/Products/Release/Hiddify Karsift.app'
  test -x "$app/Contents/MacOS/Hiddify"
  test -x "$app/Contents/Helpers/Hiddify Core.app/Contents/MacOS/Hiddify"
  test -f "$app/Contents/Frameworks/hiddify-core.dylib"
  test "$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist")" = com.karsift.hiddify
  test "$(plutil -extract HiddifyNetworkExtensionEnabled raw "$app/Contents/Info.plist")" = NO
  test -s "$app/Contents/Resources/Assets.car"
  # Supply the classic icon alongside the Icon Composer assets.
  bash scripts/set_macos_icon.sh "$app"
  test -s "$app/Contents/Resources/AppIcon.icns"
  # Ad-hoc signing permits local testing; this is not Developer ID notarization.
  # Xcode already signs the embedded helper and frameworks.
  codesign --force --sign - --entitlements macos/Runner/Developer.entitlements "$app"
  codesign --verify --deep --strict "$app"
  staging=$(mktemp -d)
  trap 'rm -rf "$staging"' EXIT
  ditto "$app" "$staging/Hiddify Karsift.app"
  ln -s /Applications "$staging/Applications"
  hdiutil create -volname 'Hiddify Karsift' -srcfolder "$staging" -ov -format UDZO "out/Hiddify-Karsift-$version-macOS.dmg"
  (cd out && shasum -a 256 *.dmg > SHA256SUMS-macOS.txt)
  printf 'Source commit: %s\nNative core: v%s\nSigning: ad-hoc; not notarized\n' "$GITHUB_SHA" "$core_version" > out/BUILD-INFO-macOS.txt
elif [ "$platform" = ios ]; then
  app=build/ios/iphoneos/Runner.app
  tunnel="$app/PlugIns/HiddifyPacketTunnel.appex"
  test "$(plutil -extract CFBundleIdentifier raw "$app/Info.plist")" = com.karsift.hiddify
  test "$(plutil -extract CFBundleIdentifier raw "$tunnel/Info.plist")" = com.karsift.hiddify.HiddifyPacketTunnel
  staging=$(mktemp -d)
  trap 'rm -rf "$staging"' EXIT
  mkdir "$staging/Payload"
  ditto "$app" "$staging/Payload/Runner.app"
  ditto -c -k --keepParent "$staging/Payload" "out/Hiddify-Karsift-$version-iOS-unsigned.ipa"
  cp docs/IOS-SIGNING.txt out/IOS-SIGNING.txt
  (cd out && shasum -a 256 *.ipa > SHA256SUMS-iOS.txt)
  printf 'Source commit: %s\nNative core: v%s\nSigning: unsigned; cannot install before signing\n' "$GITHUB_SHA" "$core_version" > out/BUILD-INFO-iOS.txt
else
  echo "Unsupported platform: $platform" >&2
  exit 1
fi
