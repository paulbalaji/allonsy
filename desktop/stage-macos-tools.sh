#!/usr/bin/env bash
set -euo pipefail

if [[ $# != 2 || $(uname -s) != Darwin ]]; then
  echo 'Usage on macOS: stage-macos-tools.sh HELPERS_DIR RESOURCES_DIR' >&2
  exit 2
fi

helpers=$1
resources=$2
root=$(cd -- "$(dirname -- "$0")/.." && pwd)
cache="$root/zig-out/macos-tools-cache"
mkdir -p "$cache"
work=$(mktemp -d "$cache/.download.XXXXXX")
trap 'rm -r -- "$work"' EXIT

yt_dlp_version=2026.11.23
# Deno 2.9 requires macOS 12. The 2.8.3 releases support Big Sur on both
# architectures and satisfy yt-dlp's minimum Deno version.
deno_version=2.8.3
architecture=$(uname -m)
case "$architecture" in
  arm64)
    deno_asset=deno-aarch64-apple-darwin.zip
    deno_archive_hash=88b350be928fdba0e5d8142ff7c101a17133426371e3cf5ed0e0f74e62476f6c
    deno_binary_hash=14431a63b68e0a9107a46588d8df28ce40437114e028ab941ee84a206823de58
    ;;
  x86_64)
    deno_asset=deno-x86_64-apple-darwin.zip
    deno_archive_hash=4254ec12123cfcf88b87703d7acf092a1ea024bdf9be8dd3cd9d4474761cb74e
    deno_binary_hash=d28faaf6faa49aca97cd29f71dce6dfd02420e8f64ddb05b27395dafb3eae3d9
    ;;
  *)
    echo "Unsupported macOS architecture: $architecture" >&2
    exit 1
    ;;
esac

has_digest() {
  local digest
  digest=$(/usr/bin/shasum -a 256 < "$2")
  [[ ${digest%% *} == "$1" ]]
}

# Name the cache entries by digest. Even on a cache hit, verify the bytes
# before exposing them to the staging directory.
fetch() {
  local digest=$1 url=$2 destination=$3 entry="$cache/$1"
  if [[ ! -f "$entry" ]] || ! has_digest "$digest" "$entry"; then
    /usr/bin/curl -q --fail --silent --show-error --location --retry 3 \
      --proto '=https' --proto-redir '=https' --output "$work/download" "$url"
    if ! has_digest "$digest" "$work/download"; then
      echo "SHA-256 mismatch: $url" >&2
      return 1
    fi
    mv -f -- "$work/download" "$entry"
  fi
  install -m 644 "$entry" "$destination"
  if ! has_digest "$digest" "$destination"; then
    echo "SHA-256 mismatch while staging: $url" >&2
    return 1
  fi
}

validate_slice() {
  local executable=$1 arch=$2
  xcrun lipo -verify_arch "$arch" "$executable" || return 1
  xcrun vtool -arch "$arch" -show-build "$executable" | awk '
    $1 == "cmd" { command = $2 }
    command == "LC_BUILD_VERSION" && $1 == "platform" { platform = $2 }
    command == "LC_BUILD_VERSION" && $1 == "minos" {
      if (platform != "MACOS") exit 1
      minimum = $2
    }
    command == "LC_VERSION_MIN_MACOSX" && $1 == "version" { minimum = $2 }
    END {
      if (minimum !~ /^[0-9]+\.[0-9]+(\.[0-9]+)?$/) exit 1
      n = split(minimum, version, ".")
      if (version[1] > 11 || (version[1] == 11 && (version[2] || (n == 3 && version[3])))) exit 1
    }
  ' || {
    echo "$executable ($arch) must support macOS 11.0." >&2
    return 1
  }
}

# yt-dlp publishes a universal Mach-O. Keep the verified artifact intact.
fetch 57654854886d0398a798895aadf5173e2749fbb5e249b9f3728022ab376e11fb \
  "https://github.com/yt-dlp/yt-dlp/releases/download/$yt_dlp_version/yt-dlp_macos" "$work/yt-dlp"
validate_slice "$work/yt-dlp" arm64
validate_slice "$work/yt-dlp" x86_64

fetch "$deno_archive_hash" \
  "https://github.com/denoland/deno/releases/download/v$deno_version/$deno_asset" "$work/deno.zip"
/usr/bin/unzip -p "$work/deno.zip" deno > "$work/deno"
if ! has_digest "$deno_binary_hash" "$work/deno" || [[ $(xcrun lipo -archs "$work/deno") != "$architecture" ]]; then
  echo "Unexpected Deno binary for $architecture." >&2
  exit 1
fi
validate_slice "$work/deno" "$architecture"

mkdir -p "$work/notices/yt-dlp" "$work/notices/Deno"
while read -r digest name url; do
  fetch "$digest" "$url" "$work/notices/$name"
done <<'NOTICES'
7e12e5df4bae12cb21581ba157ced20e1986a0508dd10d0e8a4ab9a4cf94e85c yt-dlp/LICENSE.txt https://raw.githubusercontent.com/yt-dlp/yt-dlp/2026.11.23/LICENSE
510233b06ab5222b087d3384ac82ee3f369fde9991fb71e08175d88b72383584 yt-dlp/THIRD_PARTY_LICENSES.txt https://raw.githubusercontent.com/yt-dlp/yt-dlp/2026.11.23/THIRD_PARTY_LICENSES.txt
0598064c7d2718e38d7914a7d08343b2fa008e3bea9ebba2aa7a6ffa5900dd64 yt-dlp/PyInstaller-LICENSE.txt https://raw.githubusercontent.com/pyinstaller/pyinstaller/v6.22.3/COPYING.txt
b5065838cbac452dfc855ba6e6e031481ad2c68406f70d21ead9321374653e6c yt-dlp/yt-dlp-ejs-LICENSE.txt https://raw.githubusercontent.com/yt-dlp/ejs/0.8.0/LICENSE
f62497fffecc0852960c8d3e6934b9db86d16396e9b604072e923892cae3a588 Deno/LICENSE.md https://raw.githubusercontent.com/denoland/deno/v2.8.3/LICENSE.md
1c6356fb751d45f0c53093ebf8a7f5e580e802f51999178e19d60f3ec39e147d Deno/Rusty-V8-LICENSE.txt https://raw.githubusercontent.com/denoland/rusty_v8/v149.3.0/LICENSE
6ab33af8774a0f396ee3aeeb761e3229057682d6f9fa7f572e390c2cb3a6e509 Deno/V8-LICENSE.txt https://raw.githubusercontent.com/denoland/v8/73d19698991616a34a00ca691a6e697dbb69e2ef/LICENSE
a7d00bfd54525bc694b6e32f64c7ebcf5e6b7ae3657be5cc12767bce74654a47 Deno/TypeScript-LICENSE.txt https://raw.githubusercontent.com/microsoft/TypeScript/v6.0.3/LICENSE.txt
1af3c68039c57e539422da82a4faada506ce6d0ea6f90e0b699d02dbcdb7a90c Deno/TypeScript-ThirdPartyNoticeText.txt https://raw.githubusercontent.com/microsoft/TypeScript/v6.0.3/ThirdPartyNoticeText.txt
c2cfccb812fe482101a8f04597dfc5a9991a6b2748266c47ac91b6a5aae15383 Deno/node-types-LICENSE.txt https://raw.githubusercontent.com/denoland/deno/v2.8.3/cli/tsc/dts/node/LICENSE
a6db8096b2707bc0102d256917d4d33f298ba36d8c3f25de067a2b5bb379db27 Deno/undici-types-LICENSE.txt https://raw.githubusercontent.com/denoland/deno/v2.8.3/cli/tsc/dts/node/undici/LICENSE
NOTICES

cat > "$work/notices/yt-dlp/SOURCE.txt" <<'SOURCE'
The official standalone macOS yt-dlp 2026.11.23 is distributed as a separate
program under the GNU General Public License version 3 or later. The upstream
release includes the exact yt-dlp source and release assets. The matching source
tree contains the build workflow, bundling scripts, pinned dependencies, and
upstream notices. The third-party notices identify each dependency's source.

https://github.com/yt-dlp/yt-dlp/releases/tag/2026.11.23
https://github.com/yt-dlp/yt-dlp/tree/2026.11.23
https://github.com/yt-dlp/yt-dlp/blob/2026.11.23/.github/workflows/build.yml
https://github.com/yt-dlp/yt-dlp/tree/2026.11.23/bundle
https://www.python.org/downloads/release/python-3147/
https://github.com/pyinstaller/pyinstaller/tree/v6.22.3
https://github.com/yt-dlp/ejs/tree/0.8.0
SOURCE

cat > "$work/notices/Deno/SOURCE.txt" <<'SOURCE'
This package includes the official standalone Deno 2.8.3 under the MIT license.
The upstream release includes the Deno source archive. The Cargo lockfile
identifies the versions of the Rust dependencies.

https://github.com/denoland/deno/releases/tag/v2.8.3
https://github.com/denoland/deno/blob/v2.8.3/Cargo.lock
https://github.com/denoland/rusty_v8/tree/v149.3.0
https://github.com/denoland/v8/tree/73d19698991616a34a00ca691a6e697dbb69e2ef
https://github.com/microsoft/TypeScript/tree/v6.0.3
SOURCE

mkdir -p "$helpers" "$resources/ThirdParty/yt-dlp" "$resources/ThirdParty/Deno"
install -m 755 "$work/yt-dlp" "$work/deno" "$helpers/"
install -m 644 "$work/notices/yt-dlp/"* "$resources/ThirdParty/yt-dlp/"
install -m 644 "$work/notices/Deno/"* "$resources/ThirdParty/Deno/"
install -m 644 "$root/desktop/notices/deno-$deno_version.txt" \
  "$resources/ThirdParty/Deno/DEPENDENCY-NOTICES.txt"
install -m 644 "$root/desktop/notices/rust-1.95.0-standard-library.html" \
  "$resources/ThirdParty/Deno/"
printf '%s\n' "$yt_dlp_version" > "$resources/yt-dlp-version"
