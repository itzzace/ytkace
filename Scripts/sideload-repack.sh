#!/usr/bin/env bash
set -euo pipefail

if [[ $# -lt 2 || $# -gt 3 ]]; then
  echo "usage: sideload-repack.sh input.ipa YTKACE.dylib [output.ipa]" >&2
  exit 2
fi

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INPUT="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
DYLIB="$(cd "$(dirname "$2")" && pwd)/$(basename "$2")"
OUTPUT="${3:-$PWD/YTKACE_YouTube.ipa}"
OUTPUT="$(python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$OUTPUT")"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

command -v unzip >/dev/null 2>&1
command -v zip >/dev/null 2>&1
command -v python3 >/dev/null 2>&1
test -f "$INPUT"
test -f "$DYLIB"

unzip -q "$INPUT" -d "$WORK"
APP="$(find "$WORK/Payload" -mindepth 1 -maxdepth 1 -type d -name '*.app' -print -quit)"
test -n "$APP"

case "$(cd "$APP" && pwd)" in
  "$WORK"/*) ;;
  *) echo "invalid app path" >&2; exit 1 ;;
esac

EXECUTABLE="$(
  python3 - "$APP/Info.plist" <<'PY'
import plistlib
import sys
with open(sys.argv[1], "rb") as handle:
    print(plistlib.load(handle)["CFBundleExecutable"])
PY
)"
MAIN="$APP/$EXECUTABLE"

rm -rf "$APP/YTKACE.bundle"
rm -rf "$APP/Extensions/AppMigrationExtension.appex"
rm -rf "$APP/_CodeSignature"
find "$APP" -maxdepth 1 -type f \( -name 'YTK@*' -o -name 'YTK-*' \) -delete
TWEAK_VERSION="$(awk '/^Version:/ {print $2}' "$ROOT/control" | tr -d '\r')"
test -n "$TWEAK_VERSION"
python3 "$ROOT/Tools/sanitize_plist.py" "$APP/Info.plist" "$TWEAK_VERSION"

python3 "$ROOT/Tools/macho_inject.py" "$MAIN" \
  --add-load '@rpath/YTKACE.dylib'

mkdir -p "$APP/Frameworks"
cp "$DYLIB" "$APP/Frameworks/YTKACE.dylib"
cp -R "$ROOT/Resources/YTKACE.bundle" "$APP/YTKACE.bundle"

# Optional Open in YTKACE Safari extension (Scripts/build-safari-extension.sh).
if [[ -n "${SAFARI_EXTENSION_APPEX:-}" ]]; then
  test -f "$SAFARI_EXTENSION_APPEX/Info.plist"
  EXTENSION="$APP/PlugIns/OpenInYTKACE.appex"
  mkdir -p "$APP/PlugIns"
  rm -rf "$EXTENSION"
  cp -R "$SAFARI_EXTENSION_APPEX" "$EXTENSION"
  python3 - "$APP/Info.plist" "$EXTENSION/Info.plist" <<'PY'
import plistlib
import sys
with open(sys.argv[1], "rb") as handle:
    app = plistlib.load(handle)
with open(sys.argv[2], "rb") as handle:
    ext = plistlib.load(handle)
# The extension has to sit under the app's bundle id and match its version.
ext["CFBundleIdentifier"] = app["CFBundleIdentifier"] + ".OpenInYTKACE"
ext["CFBundleShortVersionString"] = app["CFBundleShortVersionString"]
ext["CFBundleVersion"] = app["CFBundleVersion"]
with open(sys.argv[2], "wb") as handle:
    plistlib.dump(ext, handle)
PY
fi

bash "$ROOT/Scripts/sign-bundle.sh" "$APP"

mkdir -p "$(dirname "$OUTPUT")"
ARCHIVE="$WORK/YTKACE_YouTube.ipa"
(
  cd "$WORK"
  zip -qry "$ARCHIVE" Payload
)
mv -f "$ARCHIVE" "$OUTPUT"

echo "$OUTPUT"
