#!/usr/bin/env bash
set -euo pipefail

origin=${1:-https://allonsy.pbio.xyz}
for path in / '/assets/downloads.png?from=pbio&v=3' '/a%20b/?q=x%2Fy'; do
  actual=$(curl -sS --max-time 10 -o /dev/null -w '%{http_code} %{redirect_url}' "$origin$path")
  if [[ "$actual" != "301 https://allonsy.download$path" ]]; then
    echo "Unexpected redirect for $origin$path: $actual" >&2
    exit 1
  fi
  echo "$actual"
done
