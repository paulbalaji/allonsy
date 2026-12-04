#!/usr/bin/env bash
set -euo pipefail

bundle_tools=false
if [[ $# == 1 && $1 == --bundle-tools ]]; then
  bundle_tools=true
elif [[ $# != 0 ]]; then
  echo 'Usage: build.sh [--bundle-tools]' >&2
  exit 2
fi

cd -- "$(dirname -- "$0")/.."
mkdir -p zig-out
stage=$(mktemp -d "$PWD/zig-out/.desktop.XXXXXX")
trap 'rm -r -- "$stage"' EXIT

if [[ $(uname -s) == Linux ]]; then
  if "$bundle_tools"; then
    echo 'Bundled download tools are available in the macOS build.' >&2
    exit 2
  fi
  if ! pkg-config --atleast-version=2.40 webkit2gtk-4.1; then
    echo 'Install the WebKitGTK 4.1 development files (2.40 or later).' >&2
    exit 1
  fi
  bundle="$stage/Allonsy"
  mkdir -p "$bundle/resources"
  zig build-exe src/desktop.zig -lc -O ReleaseSafe -femit-bin="$bundle/allonsy-engine"
  # pkg-config emits individual compiler and linker arguments.
  # shellcheck disable=SC2046
  cc -std=c11 -Wall -Wextra -Werror $(pkg-config --cflags webkit2gtk-4.1 gmodule-2.0) \
    desktop/host-linux.c -o "$bundle/Allonsy" $(pkg-config --libs webkit2gtk-4.1 gmodule-2.0)
  install -m 644 desktop/index.html desktop/app.css desktop/app.js desktop/assets/* "$bundle/resources"
  if [[ -e zig-out/Allonsy ]]; then mv zig-out/Allonsy "$stage/previous"; fi
  if ! mv "$bundle" zig-out/Allonsy; then
    if [[ -e "$stage/previous" ]]; then mv "$stage/previous" zig-out/Allonsy; fi
    exit 1
  fi
  printf 'Built %s\n' "$PWD/zig-out/Allonsy/Allonsy"
  exit 0
fi

if [[ $(uname -s) != Darwin ]]; then
  echo 'The desktop app requires macOS or Linux with WebKitGTK.' >&2
  exit 1
fi

bundle="$stage/Allonsy.app"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"

zig build-exe src/desktop.zig -target native-macos.11.0 -lc -O ReleaseSafe \
  -femit-bin="$bundle/Contents/MacOS/allonsy-engine"
xcrun clang -fobjc-arc -mmacosx-version-min=11.0 -Wall -Wextra -Werror \
  -framework Cocoa -framework WebKit desktop/host.m -o "$bundle/Contents/MacOS/Allonsy"
install -m 644 desktop/Info.plist "$bundle/Contents/Info.plist"
install -m 644 LICENSE "$bundle/Contents/Resources/"
install -m 644 desktop/index.html desktop/app.css desktop/app.js "$bundle/Contents/Resources"
install -m 644 desktop/assets/* "$bundle/Contents/Resources"

if "$bundle_tools"; then
  helpers="$bundle/Contents/Helpers"
  resources="$bundle/Contents/Resources"
  mkdir -p "$helpers" "$resources/ThirdParty"
  bash desktop/stage-macos-tools.sh "$helpers" "$resources"
  bash desktop/build-macos-ffmpeg.sh "$helpers" "$resources/ThirdParty/FFmpeg" "$PWD/zig-out/macos-ffmpeg-source"
fi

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
