#!/bin/bash
set -eu
cd "$(dirname "$0")"
dest="${1:-./build}"
bundle_id="${TOKENPULSE_BUNDLE_ID:-local.tokenpulse.TokenPulse}"
mkdir -p "$dest"
bundle="$dest/TokenPulse.app/Contents"
rm -rf "$dest/TokenPulse.app"
mkdir -p "$bundle"/{MacOS,Resources}
cp Dashboard.html Zstd-LICENSE.txt "$bundle/Resources"
cp Info.plist "$bundle/"
if [ "$bundle_id" != "local.tokenpulse.TokenPulse" ]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $bundle_id" "$bundle/Info.plist"
fi
swift Icon.swift "$dest/Pulse.iconset"
iconutil -c icns "$dest/Pulse.iconset" -o "$bundle/Resources/Pulse.icns"
prefix="$(brew --prefix zstd)"
clang -O3 -I"$prefix/include" -c Reader.c -o "$dest/Reader.o"
swiftc -O -whole-module-optimization -import-objc-header Reader.h \
    Quota.swift Meter.swift Prices.swift Stream.swift Analytics.swift Sources.swift LocalNames.swift Insights.swift App.swift \
    "$dest/Reader.o" "$prefix/lib/libzstd.a" -o "$bundle/MacOS/TokenPulse"
codesign --force --sign - --identifier "$bundle_id" "$dest/TokenPulse.app"
codesign --verify --strict --verbose "$dest/TokenPulse.app"
