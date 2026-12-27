#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
prefix="$(brew --prefix zstd)"
clang -O3 -I"$prefix/include" -c Reader.c -o "$tmp/test.o"
sed '/^@main struct TokenPulse/,$d' App.swift > "$tmp/AppQA.swift"
# Load the current HTML and intercept only the system save dialog in the test binary.
sed -e 's/if let file = Bundle.main.url(forResource: "Dashboard", withExtension: "html"),/if let file = Optional(URL(fileURLWithPath: "Dashboard.html")),/' \
    -e '/let fxLabel =/,/^    }$/c\
        QA.validate(filtered, columns, format, code, fx)\
    }
' Insights.swift > "$tmp/WindowQA.swift"
cat tests/WebChecks.swift >> "$tmp/WindowQA.swift"
swiftc -import-objc-header Reader.h Quota.swift Meter.swift Prices.swift Stream.swift Analytics.swift Sources.swift LocalNames.swift "$tmp/WindowQA.swift" "$tmp/AppQA.swift" "$tmp/test.o" "$prefix/lib/libzstd.a" -o "$tmp/uiQA"
for n in 2000 2001 100000; do "$tmp/uiQA" "$n"; done
