#!/bin/sh
set -eu
cd "$(dirname "$0")"

app="build/咖啡因.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp Info.plist "$app/Contents/Info.plist"
cp Resources/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
xcrun clang -arch arm64 -mmacosx-version-min=26.0 -fobjc-arc -Wall -Werror -O2 \
    -framework Cocoa -framework IOKit -framework SystemConfiguration \
    main.m Monitor.m Hardware.m -o "$app/Contents/MacOS/CaffeineBar"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
