#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
# Reuse the native SwiftTerm and Rust artifacts from the macOS build.
host_arch="$(uname -m)"
products="${SWIFT_PRODUCTS_DIR:-apps/macos/.build/out/Products/Release}"
if [[ -f "$products/SwiftTerm.o" ]] && ! lipo -archs "$products/SwiftTerm.o" 2>/dev/null | grep -qw "$host_arch"; then
    if [[ -z "${SWIFT_PRODUCTS_DIR:-}" && -f "apps/macos/.build/out/Products/Debug/SwiftTerm.o" ]] && \
       lipo -archs "apps/macos/.build/out/Products/Debug/SwiftTerm.o" 2>/dev/null | grep -qw "$host_arch"; then
        products="apps/macos/.build/out/Products/Debug"
    fi
fi
core="${OPENUU_CORE_DIR:-target/release}"
if [[ ! -f "$core/libopenuu_core.a" ]] || ! lipo -archs "$core/libopenuu_core.a" 2>/dev/null | grep -qw "$host_arch"; then
    rust_triple=$([[ "$host_arch" == "arm64" ]] && echo "aarch64-apple-darwin" || echo "x86_64-apple-darwin")
    if [[ -z "${OPENUU_CORE_DIR:-}" && -f "target/$rust_triple/release/libopenuu_core.a" ]]; then
        core="target/$rust_triple/release"
    fi
fi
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
