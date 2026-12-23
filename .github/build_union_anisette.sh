#!/bin/bash
# Builds UnionAnisette (on-device anisette: Apple's Mac CoreADI under
# Unicorn) as a dynamic framework and copies it into the app.
# Optional: if this fails, Union still works with server anisette.
#
# Usage: .github/build_union_anisette.sh <path/to/LiveContainer.app>
set -uo pipefail

APP="$(cd "$1" && pwd)"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DD="$(mktemp -d)"

if ! "$ROOT/.github/build_unicorn.sh"; then
  echo "warning: Unicorn did not build; on-device anisette will be unavailable" >&2
  exit 0
fi

cd "$ROOT/UnionAnisette"
if ! xcodebuild -scheme UnionAnisette -destination 'generic/platform=iOS' \
     -derivedDataPath "$DD" -configuration Release -skipPackagePluginValidation \
     CODE_SIGNING_ALLOWED=NO -quiet build; then
  echo "warning: UnionAnisette did not build; on-device anisette will be unavailable" >&2
  exit 0
fi

PRODUCTS="$DD/Build/Products/Release-iphoneos"
find "$PRODUCTS" -maxdepth 3 -name '*.framework' | head -20
FW="$(find "$PRODUCTS" -maxdepth 3 -type d -name 'UnionAnisette.framework' | head -1)"
if [ -z "$FW" ]; then
  echo "warning: UnionAnisette.framework not found; on-device anisette will be unavailable" >&2
  exit 0
fi
cp -R "$FW" "$APP/Frameworks/"
otool -L "$APP/Frameworks/UnionAnisette.framework/UnionAnisette" | head -12
codesign -f -s - "$APP/Frameworks/UnionAnisette.framework"
exit 0
