#!/bin/bash
# Build the same Rust archive for Xcode, tests, and local packaging.
set -euo pipefail
export PATH="${CARGO_HOME:-$HOME/.cargo}/bin:/opt/homebrew/bin:$PATH"
if ! command -v cargo >/dev/null; then
    echo "error: Install the stable Rust toolchain with Cargo (https://rustup.rs/)." >&2
    exit 1
fi
: "${SRCROOT:?}" "${TARGET_TEMP_DIR:?}"
export CARGO_TARGET_DIR="$TARGET_TEMP_DIR/SurfCore"
# Rust is compiled for the app platform even if the shell is launched via Rosetta.
cargo build --locked --manifest-path "$SRCROOT/rust/core/Cargo.toml" \
    --target aarch64-apple-darwin --release
archive="$CARGO_TARGET_DIR/aarch64-apple-darwin/release/libsurflyrics_core.a"
destination="$TARGET_TEMP_DIR/libsurflyrics_core.a"
if ! cmp -s "$archive" "$destination"; then
    cp "$archive" "$destination"
fi
