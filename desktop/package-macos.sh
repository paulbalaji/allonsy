#!/usr/bin/env bash
set -euo pipefail

if [[ $# != 2 ]]; then
  echo 'Usage: package-macos.sh /path/to/Allonsy.app /path/to/allonsy.dmg' >&2
  exit 2
fi

bundle=$1
output=$2
if [[ -e "$output" || -L "$output" ]]; then
  echo "Disk image already exists: $output" >&2
  exit 1
fi
stage=$(mktemp -d "$(dirname -- "$output")/.allonsy-dmg.XXXXXX")
trap 'rm -r -- "$stage"' EXIT
mkdir "$stage/payload"
ditto "$bundle" "$stage/payload/Allonsy.app"
ln -s /Applications "$stage/payload/Applications"

# HFS+ mounts on every supported macOS and avoids creating an APFS container
# during packaging. DiskImages can still report a temporary busy resource.
for delay in 1 2 0; do
  image="$stage/allonsy-$delay.dmg"
  if LC_ALL=C hdiutil create -srcfolder "$stage/payload" -volname Allonsy -fs HFS+ -format UDZO "$image" > "$stage/create.log" 2>&1; then
    break
  fi
  cat "$stage/create.log" >&2
  if [[ $delay == 0 ]] || ! grep -q 'Resource busy' "$stage/create.log"; then
    exit 1
  fi
  rm -f -- "$image"
  sleep "$delay"
done
hdiutil verify "$image"
mv -n -- "$image" "$output"
test ! -e "$image"
printf 'Packaged %s\n' "$output"
