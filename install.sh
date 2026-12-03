#!/usr/bin/env bash
set -euo pipefail

if [ "$(uname -s)" != "Darwin" ]; then
  echo "Allonsy's installer currently supports macOS only." >&2
  exit 1
fi

if [ -x /opt/homebrew/bin/brew ]; then
  brew_cmd=/opt/homebrew/bin/brew
elif [ -x /usr/local/bin/brew ]; then
  brew_cmd=/usr/local/bin/brew
else
  echo "Homebrew is required. Install it from https://brew.sh, then rerun this installer." >&2
  exit 1
fi

zig_version=0.15.2
case "$(uname -m)" in
  arm64)
    zig_arch=aarch64
    zig_sha256=3cc2bab367e185cdfb27501c4b30b1b0653c28d9f73df8dc91488e66ece5fa6b
    ;;
  x86_64)
    zig_arch=x86_64
    zig_sha256=375b6909fc1495d16fc2c7db9538f707456bfc3373b14ee83fdd3e22b3d43f7f
    ;;
  *)
    echo "Allonsy requires an Apple Silicon or Intel Mac." >&2
    exit 1
    ;;
esac

script_dir="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd -P)"
build_dir="$(mktemp -d "${TMPDIR:-/tmp}/allonsy-install.XXXXXX")"
trap 'rm -rf -- "$build_dir"' EXIT
zig_release="zig-$zig_arch-macos-$zig_version"
zig_archive="$build_dir/$zig_release.tar.xz"

echo "Building Allonsy with Zig $zig_version..."
curl -q --fail --silent --show-error --location --retry 3 \
  --proto '=https' --proto-redir '=https' \
  --output "$zig_archive" "https://ziglang.org/download/$zig_version/$zig_release.tar.xz"
if ! printf '%s  %s\n' "$zig_sha256" "$zig_archive" | shasum -a 256 --check --status; then
  echo "Zig archive checksum verification failed." >&2
  exit 1
fi
tar -xJf "$zig_archive" -C "$build_dir"
(
  cd -- "$script_dir"
  "$build_dir/$zig_release/zig" build-exe src/main.zig -target native-macos.11.0 \
    -lc -O ReleaseSafe --cache-dir "$build_dir/cache" -femit-bin="$build_dir/allonsy"
)

echo "Installing runtime dependencies..."
"$brew_cmd" install ffmpeg deno uv

brew_prefix="$("$brew_cmd" --prefix)"
uv_cmd="$brew_prefix/bin/uv"
install_dir="$HOME/.local/bin"

# Ignore ambient uv configuration and index variables so installation always
# resolves from PyPI. --force replaces the command without deleting its previous
# package-manager environment.
uv_environment=(
  env -i
  "HOME=$HOME"
  "PATH=/usr/bin:/bin:/usr/sbin:/sbin"
  "TMPDIR=${TMPDIR:-/tmp}"
  "UV_TOOL_BIN_DIR=$install_dir"
)
for variable in HTTPS_PROXY HTTP_PROXY ALL_PROXY NO_PROXY https_proxy http_proxy all_proxy no_proxy SSL_CERT_FILE SSL_CERT_DIR; do
  if [[ ${!variable+x} ]]; then
    uv_environment+=("$variable=${!variable}")
  fi
done
"${uv_environment[@]}" "$uv_cmd" tool install \
  --force \
  --no-config \
  --default-index https://pypi.org/simple \
  --managed-python \
  --python 3.13 \
  'yt-dlp[default]'

mkdir -p "$install_dir"
install -S -m 755 "$build_dir/allonsy" "$install_dir/allonsy"

case ":$PATH:" in
  *":$install_dir:"*) ;;
  *)
    login_shell=${SHELL:-/bin/zsh}
    case "${login_shell##*/}" in
      zsh) profile_file="$HOME/.zprofile" ;;
      *) profile_file="$HOME/.bash_profile" ;;
    esac
    path_line="export PATH=\"\$HOME/.local/bin:\$PATH\""
    if ! grep -Fq "$path_line" "$profile_file" 2>/dev/null; then
      printf '\n%s\n' "$path_line" >> "$profile_file"
    fi
    export PATH="$install_dir:$PATH"
    echo "Added ~/.local/bin to PATH in $profile_file"
    ;;
esac

echo
"$install_dir/allonsy" --version
"${uv_environment[@]}" "$install_dir/yt-dlp" --version
"$brew_prefix/bin/ffmpeg" -version >/dev/null
"$brew_prefix/bin/deno" --version >/dev/null
yt_dlp_python="$("${uv_environment[@]}" "$uv_cmd" tool dir --no-config)/yt-dlp/bin/python"
"${uv_environment[@]}" "$yt_dlp_python" -I -c 'import yt_dlp_ejs'
echo "Installed successfully. Open a new terminal, then run:"
echo "  allonsy VIDEO_ID"
