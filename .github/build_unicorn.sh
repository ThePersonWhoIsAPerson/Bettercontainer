#!/bin/bash
# Builds Unicorn for iPhone with an x86 guest and the TCI interpreter (no JIT
# needed), as UnionAnisette/Unicorn.xcframework.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/UnionAnisette/Unicorn.xcframework"
COMMIT=a53ddc9ac6d65b24936d4a37917333fcd816cfd0   # github.com/mahee96/unicorn 2.1.4 + TCI
[ -d "$OUT" ] && exit 0

command -v cmake >/dev/null || brew install cmake
WORK="$(mktemp -d)"
git init -q "$WORK/src"
git -C "$WORK/src" fetch -q --depth 1 https://github.com/mahee96/unicorn "$COMMIT"
git -C "$WORK/src" checkout -q FETCH_HEAD

mkdir "$WORK/build"
cd "$WORK/build"
cmake "$WORK/src" \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_C_COMPILER="$(xcrun -sdk iphoneos -find clang)" \
  -DCMAKE_OSX_SYSROOT=iphoneos \
  -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0 \
  -DCMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY \
  -DBUILD_SHARED_LIBS=OFF \
  -DUNICORN_ARCH=x86 \
  -DUNICORN_ENABLE_TCI=ON \
  -DUNICORN_LOGGING=OFF \
  -DUNICORN_BUILD_TESTS=OFF \
  -DUNICORN_INSTALL=OFF > cmake.log 2>&1 || { tail -40 cmake.log; exit 1; }
# iOS has no pthread_jit_write_protect_np.
sed -i '' '/#define HAVE_PTHREAD_JIT_PROTECT/d' config-host.h
cmake --build . --config Release -j"$(sysctl -n hw.ncpu)" > build.log 2>&1 || { grep -m20 "error" build.log; tail -20 build.log; exit 1; }
xcodebuild -create-xcframework -library libunicorn.a -headers "$WORK/src/include" -output "$OUT"
rm -rf "$WORK"
