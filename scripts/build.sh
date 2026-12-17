#!/bin/bash
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
origin=${QUEUE_ORIGIN:-http://127.0.0.1:8765}
images=${ENABLE_IMAGES:-NO}
case "$images" in YES|NO) ;; *) echo "Use ENABLE_IMAGES=YES or NO" >&2; exit 1 ;; esac
export MACOSX_DEPLOYMENT_TARGET=14.0
mkdir -p .build
stage=$(mktemp -d .build/stage.XXXXXXXX)
trap 'rm -rf "$stage"' EXIT
app="$stage/Crave Studio Mac.app"
resources="$app/Contents/Resources"
mkdir -p "$resources" "$app/Contents/MacOS" "$stage/Studio.iconset"
cp Sources/Info.plist "$app/Contents/"
cp Sources/Editorial.json "$resources/"
plutil -insert QueueOrigin -string "$origin" "$app/Contents/Info.plist"
plutil -insert EnableImages -bool "$images" "$app/Contents/Info.plist"
plutil -lint "$app/Contents/Info.plist"
swiftc -swift-version 5 Sources/{Keychain,Settings,Transport,Worker}.swift tests/main.swift -o "$stage/tests"
"$stage/tests" "$origin"
swiftc -swift-version 5 -O Sources/*.swift -o "$app/Contents/MacOS/CraveStudioMac"
swift scripts/icon.swift "$stage/Studio.iconset"
iconutil --convert icns -o "$resources/Studio.icns" "$stage/Studio.iconset"
codesign --force --sign - --options runtime --identifier io.github.seivaofficial.cravestudiomac "$app"
codesign --verify --strict "$app"
target=".build/Crave Studio Mac.app"
if [ -e "$target" ]; then mv "$target" "$stage/previous.app"; fi
mv "$app" "$target"
echo "Готово: $target  |  $origin  |  изображения: $images"
