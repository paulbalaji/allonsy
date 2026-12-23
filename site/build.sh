#!/usr/bin/env bash
set -euo pipefail

cd -- "$(dirname -- "$0")/.."
mkdir -p site/dist/assets
install -m 644 site/index.html site/site.css site/site.js site/dist
install -m 644 desktop/assets/brand.css desktop/assets/allonsy-mark.png \
  desktop/assets/doto-allonsy.woff2 desktop/assets/doto-OFL.txt \
  desktop/assets/space-mono-regular.woff2 desktop/assets/space-mono-OFL.txt \
  docs/downloads.png docs/library.png site/preview.png site/dist/assets
