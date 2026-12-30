#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
# Reuse the native SwiftTerm and Rust artifacts from the macOS build.
products="${SWIFT_PRODUCTS_DIR:-apps/macos/.build/out/Products/Release}"
core="${OPENUU_CORE_DIR:-target/release}"
if [[ ! -f "$products/SwiftTerm.o" || ! -f "$core/libopenuu_core.a" ]]; then
    echo "Build OpenUU for macOS first, or specify SWIFT_PRODUCTS_DIR and OPENUU_CORE_DIR." >&2
    exit 1
fi
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
find apps/macos/Sources/OpenUUApp -name '*.swift' ! -name main.swift > "$tmp/sources"
echo apps/macos/Tests/ProxyMouseReleaseTests.swift >> "$tmp/sources"
swiftc -target "$(uname -m)-apple-macosx14.0" -j 6 -swift-version 6 -parse-as-library -module-name OpenUUApp \
    -I "$products" -I apps/macos/Sources/COpenUUCore @"$tmp/sources" "$products/SwiftTerm.o" \
    -L"$core" -lopenuu_core -framework Security -framework SystemConfiguration -framework IOKit \
    -o "$tmp/test-proxy-mouse-release"
"$tmp/test-proxy-mouse-release"
