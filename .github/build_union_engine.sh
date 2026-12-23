#!/bin/bash
# Builds Union Engine (UnionEngine/, Rust + isideload) for iOS and copies
# libUnionEngine.dylib into the app's Frameworks.
#
# Usage: .github/build_union_engine.sh <path/to/LiveContainer.app>
set -euo pipefail

APP="$(cd "$1" && pwd)"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"

# Use rustup's toolchain (needed to add the iOS target), installing it if missing.
export PATH="$HOME/.cargo/bin:$PATH"
if ! command -v rustup >/dev/null 2>&1; then
  curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal --no-modify-path
fi
rustup toolchain install stable --profile minimal
rustup default stable
rustup target add aarch64-apple-ios
cargo --version

export IPHONEOS_DEPLOYMENT_TARGET=15.0
export SDKROOT="$(xcrun --sdk iphoneos --show-sdk-path)"
export CARGO_TARGET_AARCH64_APPLE_IOS_LINKER="$(xcrun --sdk iphoneos -f clang)"
export CC_aarch64_apple_ios="$(xcrun --sdk iphoneos -f clang)"

cd "$ROOT/UnionEngine"
cargo build --release --locked --target aarch64-apple-ios 2>&1 | tail -40
LIB="$ROOT/UnionEngine/target/aarch64-apple-ios/release/libunion_engine.dylib"
cp "$LIB" "$APP/Frameworks/libUnionEngine.dylib"
install_name_tool -id @rpath/libUnionEngine.dylib "$APP/Frameworks/libUnionEngine.dylib"
ls -la "$APP/Frameworks/libUnionEngine.dylib"
codesign -f -s - "$APP/Frameworks/libUnionEngine.dylib"
