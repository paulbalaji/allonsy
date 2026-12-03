#!/usr/bin/env bash
set -euo pipefail

if [[ $(uname -s) != Darwin ]]; then
  echo 'The desktop app requires macOS.' >&2
  exit 1
fi

cd -- "$(dirname -- "$0")/.."
mkdir -p zig-out
stage=$(mktemp -d "$PWD/zig-out/.desktop.XXXXXX")
trap 'rm -r -- "$stage"' EXIT
bundle="$stage/Allonsy.app"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"

zig build-exe src/desktop.zig -target native-macos.11.0 -lc -O ReleaseSafe \
  -femit-bin="$bundle/Contents/MacOS/allonsy-engine"
xcrun clang -fobjc-arc -mmacosx-version-min=11.0 -Wall -Wextra -Werror \
  -framework Cocoa -framework WebKit desktop/host.m -o "$bundle/Contents/MacOS/Allonsy"
install -m 644 desktop/Info.plist "$bundle/Contents/Info.plist"
install -m 644 desktop/index.html desktop/app.css desktop/app.js "$bundle/Contents/Resources"
install -m 644 desktop/assets/* "$bundle/Contents/Resources"

iconset="$stage/Allonsy.iconset"
mkdir -p "$iconset"
for size in 16 32 128 256 512; do
  double=$((size * 2))
  sips -z "$size" "$size" desktop/assets/allonsy-mark.png --out "$iconset/icon_${size}x${size}.png" >/dev/null
  sips -z "$double" "$double" desktop/assets/allonsy-mark.png --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$iconset" -o "$bundle/Contents/Resources/Allonsy.icns"
plutil -lint "$bundle/Contents/Info.plist"

if [[ -e zig-out/Allonsy.app ]]; then
  mv zig-out/Allonsy.app "$stage/previous"
fi
if ! mv "$bundle" zig-out/Allonsy.app; then
  if [[ -e "$stage/previous" ]]; then mv "$stage/previous" zig-out/Allonsy.app; fi
  exit 1
fi
printf 'Built %s\n' "$PWD/zig-out/Allonsy.app"
