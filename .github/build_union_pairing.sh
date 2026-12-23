# Builds libUnionPairing.dylib (on-device Remote Pairing, StikDebug's method)
# against StikDebug's idevice FFI static library and copies it into the app.
set -euo pipefail

APP="$1"
STIKDEBUG_COMMIT="a70698fb4d720c8dfcbe98b444e28ebfb8fe2b36"
BASE="https://raw.githubusercontent.com/StikDebug/StikDebug/${STIKDEBUG_COMMIT}/StikDebug/idevice"
WORK="$(mktemp -d)"
mkdir -p "$WORK/idevice"
for f in idevice.h module.modulemap libidevice_ffi.a; do
  curl -fsSL -o "$WORK/idevice/$f" "$BASE/$f"
done
ls -la "$WORK/idevice"

SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
xcrun --sdk iphoneos swiftc \
  -target arm64-apple-ios17.0 \
  -sdk "$SDK" \
  -O \
  -emit-library \
  -module-name UnionPairing \
  -I "$WORK/idevice" \
  -L "$WORK/idevice" \
  -lidevice_ffi \
  -framework Security -framework SystemConfiguration -framework CoreFoundation \
  -Xlinker -dead_strip \
  -Xlinker -install_name -Xlinker @rpath/libUnionPairing.dylib \
  UnionPairingBridge/UnionPairing.swift \
  -o "$WORK/libUnionPairing.dylib"

nm -gU "$WORK/libUnionPairing.dylib" | grep union_pair_run
mkdir -p "$APP/Frameworks"
cp "$WORK/libUnionPairing.dylib" "$APP/Frameworks/"
ls -la "$APP/Frameworks/libUnionPairing.dylib"
codesign -f -s - "$APP/Frameworks/libUnionPairing.dylib"
