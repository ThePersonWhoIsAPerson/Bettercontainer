#!/bin/bash
# Builds StikJITBridge/LCStikJIT.swift against the StikJIT release XCFramework
# and copies libLCStikJIT.dylib + StikJIT.framework into the app's Frameworks.
#
# Usage: .github/build_stikjit_bridge.sh <path/to/LiveContainer.app>
set -euo pipefail

APP="$1"
STIKJIT_VERSION="2.0.1"
WORK="$(mktemp -d)"

curl -fsSL -o "$WORK/StikJIT.xcframework.zip" \
  "https://github.com/StikDebug/StikJIT/releases/download/${STIKJIT_VERSION}/StikJIT.xcframework.zip"
unzip -q "$WORK/StikJIT.xcframework.zip" -d "$WORK"

SLICE="$(find "$WORK/StikJIT.xcframework" -maxdepth 1 -type d -name 'ios-arm64*' ! -name '*simulator*' | head -1)"
if [ -z "$SLICE" ] || [ ! -d "$SLICE/StikJIT.framework" ]; then
  echo "error: could not find the iOS device slice in StikJIT.xcframework" >&2
  ls -R "$WORK/StikJIT.xcframework" | head -50 >&2
  exit 1
fi
echo "Using StikJIT slice: $SLICE"
otool -L "$SLICE/StikJIT.framework/StikJIT" | head -3

SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
xcrun --sdk iphoneos swiftc \
  -target arm64-apple-ios17.4 \
  -sdk "$SDK" \
  -O \
  -emit-library \
  -module-name LCStikJIT \
  -F "$SLICE" \
  -framework StikJIT \
  -Xlinker -install_name -Xlinker @rpath/libLCStikJIT.dylib \
  -Xlinker -rpath -Xlinker @loader_path \
  -Xlinker -rpath -Xlinker @executable_path/Frameworks \
  StikJITBridge/LCStikJIT.swift \
  -o "$WORK/libLCStikJIT.dylib"

otool -L "$WORK/libLCStikJIT.dylib"
nm -gU "$WORK/libLCStikJIT.dylib" | grep lc_stikjit_

mkdir -p "$APP/Frameworks"
rm -rf "$APP/Frameworks/StikJIT.framework"
cp -R "$SLICE/StikJIT.framework" "$APP/Frameworks/"
cp "$WORK/libLCStikJIT.dylib" "$APP/Frameworks/"
# Strip headers/modules the app doesn't need at runtime.
rm -rf "$APP/Frameworks/StikJIT.framework/Headers" "$APP/Frameworks/StikJIT.framework/Modules"

# Ad-hoc sign so the app is valid before SideStore/Impactor re-sign it.
codesign -f -s - "$APP/Frameworks/StikJIT.framework"
codesign -f -s - "$APP/Frameworks/libLCStikJIT.dylib"
echo "Built-in StikJIT bridge installed into $APP/Frameworks"
