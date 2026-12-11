#!/usr/bin/env bash
set -euo pipefail
app="$PWD/build/ios/iphoneos/Runner.app"
plist="$app/Info.plist"
test -d "$app"
test -s "$plist"
executable=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$plist")
test -n "$(/usr/libexec/PlistBuddy -c 'Print :NSPhotoLibraryUsageDescription' "$plist")"
test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$plist")" = 'app.pnglossless.ios'
xcrun lipo "$app/$executable" -verify_arch arm64
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
mkdir -p "$stage/Payload" "$PWD/dist"
ditto "$app" "$stage/Payload/Runner.app"
ref=${GITHUB_REF_NAME:-local}
ref=$(printf '%s' "$ref" | LC_ALL=C tr -c 'A-Za-z0-9._-' -)
name="PNG-Lossless-${ref:-local}-unsigned.ipa"
destination="$PWD/dist/$name"
(cd "$stage" && zip -qry "$destination" Payload)
unzip -tq "$destination"
unzip -p "$destination" Payload/Runner.app/Info.plist > "$stage/Info.plist"
plutil -lint "$stage/Info.plist"
(cd dist && shasum -a 256 "$name" > "$name.sha256")
