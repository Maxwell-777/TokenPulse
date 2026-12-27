#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
prefix="$(brew --prefix zstd)"
clang -O3 -I"$prefix/include" -c Reader.c -o "$tmp/Reader.o"
swiftc -O -import-objc-header Reader.h \
  Quota.swift Meter.swift Prices.swift Stream.swift Analytics.swift Sources.swift \
  Checks.swift "$tmp/Reader.o" "$prefix/lib/libzstd.a" -o "$tmp/checks"
"$tmp/checks"
