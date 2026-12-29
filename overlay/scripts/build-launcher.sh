#!/bin/bash
# Build the Rust launcher static lib for iOS arm64 (cloud macOS).
# Invoked from Xcode pre-build script; installs rustup if absent.
set -euo pipefail
cd "$(dirname "$0")/../launcher"
export PATH="$HOME/.cargo/bin:$PATH"
if ! command -v cargo >/dev/null; then
  curl -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal --default-toolchain stable
  export PATH="$HOME/.cargo/bin:$PATH"
fi
rustup target add aarch64-apple-ios >/dev/null
export IPHONEOS_DEPLOYMENT_TARGET="${IPHONEOS_DEPLOYMENT_TARGET:-17.0}"
cargo build --release --target aarch64-apple-ios
ls -lh target/aarch64-apple-ios/release/libpocketfish_launcher.a
