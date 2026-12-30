#!/bin/zsh
# Builds Vendor/TinyASR/libtinyasr.dylib and syncs the C headers from dkaraush/tinyasr (Apache-2.0).
# Requires rustc on PATH (or ~/.cargo/bin).
set -euo pipefail
cd "$(dirname "$0")/.."

export PATH="$HOME/.cargo/bin:$PATH"
if ! command -v rustc >/dev/null 2>&1; then
    echo "Error: rustc is required to build libtinyasr.dylib (install via https://rustup.rs)." >&2
    exit 1
fi

SRC_DIR="${1:-}"
TMP_DIR=""
if [ -z "$SRC_DIR" ]; then
    TMP_DIR="$(mktemp -d)"
    trap 'rm -rf "$TMP_DIR"' EXIT
    SRC_DIR="$TMP_DIR/tinyasr"
    git clone --depth 1 --filter=blob:none --sparse https://github.com/dkaraush/tinyasr.git "$SRC_DIR"
    (cd "$SRC_DIR" && git sparse-checkout set src include)
fi

mkdir -p Vendor/TinyASR Sources/CTinyASR/include

echo "Compiling libtinyasr.dylib from $SRC_DIR..."
rustc \
    --crate-type cdylib \
    --edition 2024 \
    -C opt-level=3 \
    -C lto=thin \
    -C panic=abort \
    --cfg 'feature="std"' \
    --cfg 'feature="c-api"' \
    "$SRC_DIR/src/lib.rs" \
    -o Vendor/TinyASR/libtinyasr.dylib

strip -x Vendor/TinyASR/libtinyasr.dylib
install_name_tool -id "@rpath/libtinyasr.dylib" Vendor/TinyASR/libtinyasr.dylib
codesign --force --sign - Vendor/TinyASR/libtinyasr.dylib >/dev/null 2>&1 || true

cp "$SRC_DIR/include/tinyasr.h" Sources/CTinyASR/include/tinyasr.h
cp "$SRC_DIR/include/tinylid.h" Sources/CTinyASR/include/tinylid.h
cp "$SRC_DIR/LICENSE" Vendor/TinyASR/LICENSE

echo "Built Vendor/TinyASR/libtinyasr.dylib:"
ls -lh Vendor/TinyASR/libtinyasr.dylib
otool -L Vendor/TinyASR/libtinyasr.dylib
