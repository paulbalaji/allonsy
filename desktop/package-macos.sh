#!/usr/bin/env bash
set -euo pipefail

if [[ $# != 2 ]]; then
  echo 'Usage: package-macos.sh /path/to/Allonsy.app /path/to/allonsy.dmg' >&2
  exit 2
fi

bundle=$1
output=$2
stage=$(mktemp -d "${TMPDIR:-/tmp}/allonsy-dmg.XXXXXX")
trap 'rm -r -- "$stage"' EXIT
ditto "$bundle" "$stage/Allonsy.app"
ln -s /Applications "$stage/Applications"
hdiutil create -srcfolder "$stage" -volname Allonsy -format UDZO "$output"
hdiutil verify "$output"
