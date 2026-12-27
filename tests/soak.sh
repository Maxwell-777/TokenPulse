#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
prefix="$(brew --prefix zstd)"
clang -O3 -I"$prefix/include" -c Reader.c -o "$tmp/test.o"
sed '/^@main struct TokenPulse/,$d' App.swift > "$tmp/AppQA.swift"
sed 's/if let file = Bundle.main.url(forResource: "Dashboard", withExtension: "html"),/if let file = Optional(URL(fileURLWithPath: "Dashboard.html")),/' Insights.swift > "$tmp/WindowQA.swift"
cat tests/Soak.swift >> "$tmp/WindowQA.swift"
swiftc -O -import-objc-header Reader.h Quota.swift Meter.swift Prices.swift Stream.swift Analytics.swift Sources.swift LocalNames.swift "$tmp/WindowQA.swift" "$tmp/AppQA.swift" "$tmp/test.o" "$prefix/lib/libzstd.a" -o "$tmp/soak"
"$tmp/soak" 100000 "${1:-600}"
