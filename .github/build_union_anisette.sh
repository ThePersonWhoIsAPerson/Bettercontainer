#!/bin/bash
# Builds UnionAnisette (on-device anisette, AnisetteKit) as a dynamic framework
# and copies it, with the Unicorn framework it needs, into the app.
# Optional: if this fails, Union still works with server anisette.
#
# Usage: .github/build_union_anisette.sh <path/to/LiveContainer.app>
set -uo pipefail

APP="$(cd "$1" && pwd)"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DD="$(mktemp -d)"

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
UNICORN="$(find "$PRODUCTS" "$DD/SourcePackages/artifacts" -type d -name 'Unicorn.framework' -path '*ios-arm64*' ! -path '*simulator*' 2>/dev/null | head -1)"
[ -z "$UNICORN" ] && UNICORN="$(find "$PRODUCTS" -maxdepth 3 -type d -name 'Unicorn.framework' | head -1)"
if [ -n "$UNICORN" ] && file "$UNICORN"/Unicorn 2>/dev/null | grep -q "dynamically linked"; then
  cp -R "$UNICORN" "$APP/Frameworks/"
fi
otool -L "$APP/Frameworks/UnionAnisette.framework/UnionAnisette" | head -12
for f in "$APP/Frameworks/Unicorn.framework" "$APP/Frameworks/UnionAnisette.framework"; do
  [ -d "$f" ] && codesign -f -s - "$f"
done
exit 0
