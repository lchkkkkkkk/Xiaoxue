#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p build
out=$(mktemp -d "$PWD/build/pair.XXXXXX")
xcrun swiftc -O *.swift -o "$out/VideoPet"
xcrun clang -fobjc-arc -framework Foundation RefreshNotificationIcon.m -o "$out/RefreshNotificationIcon"
for skin in xiaoxue tingting; do
    app="$out/$skin/小雪.app"
    mkdir -p "$app/Contents"/{MacOS,Helpers}
    cp -R "$skin/Resources" "$skin/Info.plist" "$app/Contents/"
    cp "$out/VideoPet" "$app/Contents/MacOS/"
    cp "$out/RefreshNotificationIcon" "$app/Contents/Helpers/"
    codesign --force --sign - "$app"
    codesign --verify --strict "$app"
done
echo "$out"
