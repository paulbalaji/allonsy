#!/usr/bin/env bash
set -euo pipefail

if [[ $# != 3 || $(uname -s) != Darwin ]]; then
  echo 'Usage on macOS: build-macos-ffmpeg.sh BIN_DIR LICENSE_DIR SOURCE_DIR' >&2
  exit 2
fi

mkdir -p "$1" "$2" "$3"
bin_dir=$(cd "$1" && pwd)
license_dir=$(cd "$2" && pwd)
source_dir=$(cd "$3" && pwd)
script=$(cd -- "$(dirname -- "$0")" && pwd)/$(basename -- "$0")
work=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/allonsy-ffmpeg.XXXXXX")
trap 'rm -r -- "$work"' EXIT
prefix="$work/installed"
jobs=$(sysctl -n hw.logicalcpu)
architecture=$(uname -m)
case "$architecture" in
  arm64|x86_64) ;;
  *) echo "Unsupported macOS architecture: $architecture" >&2; exit 1 ;;
esac

export PATH="$prefix/bin:/usr/bin:/bin:/usr/sbin:/sbin"
export CC=/usr/bin/clang CXX=/usr/bin/clang++ AR=/usr/bin/ar RANLIB=/usr/bin/ranlib
export MACOSX_DEPLOYMENT_TARGET=11.0
SDKROOT=$(xcrun --sdk macosx --show-sdk-path)
export SDKROOT
export CFLAGS="-O3 -arch $architecture" LDFLAGS="-arch $architecture"
export PKG_CONFIG="$prefix/bin/pkgconf"
export PKG_CONFIG_LIBDIR="$prefix/lib/pkgconfig"
export PKG_CONFIG_ALLOW_SYSTEM_CFLAGS=1 PKG_CONFIG_ALLOW_SYSTEM_LIBS=1
unset CPATH C_INCLUDE_PATH CPLUS_INCLUDE_PATH LIBRARY_PATH CPPFLAGS PKG_CONFIG_PATH
unset PYTHONHOME PYTHONPATH CXXFLAGS GTEST_SOURCE_DIR
export PYTHONNOUSERSITE=1

# These are upstream source archives. FFmpeg does not publish macOS binaries.
# Hashes pin the precise inputs, including build utilities for offline rebuilds.
while read -r digest name url; do
  archive="$source_dir/$name"
  if [[ ! -f "$archive" ]]; then
    curl -q --fail --silent --show-error --location --retry 3 \
      --proto '=https' --proto-redir '=https' --output "$work/$name" "$url"
    printf '%s  %s\n' "$digest" "$work/$name" | shasum -a 256 -c --status
    mv -- "$work/$name" "$archive"
  fi
  printf '%s  %s\n' "$digest" "$archive" | shasum -a 256 -c --status
  package=${name%.tar.*}
  mkdir "$work/$package"
  tar -xf "$archive" --strip-components=1 -C "$work/$package"
done <<'SOURCES'
1a4d394ae63d190a526cd052eb4415c156b5c5e2df37efab41a7de0b8fde2433 ffmpeg-9.1.tar.xz https://ffmpeg.org/releases/ffmpeg-9.1.tar.xz
cd71a7515b0e9a012e1ac9b1f8415bebcaf6fc97d4db32286642ac4c0fbe24f9 x264-b35605ace3ddf7c1a5d67a2eb553f034aef41d55.tar.gz https://code.videolan.org/videolan/x264/-/archive/b35605ace3ddf7c1a5d67a2eb553f034aef41d55/x264-b35605ace3ddf7c1a5d67a2eb553f034aef41d55.tar.gz
1020f184046187baa2985dbde38e0691f49c44088bca7a1842b0236c6081dc0a libvpx-1.17.0.tar.gz https://github.com/webmproject/libvpx/archive/refs/tags/v1.17.0.tar.gz
ca96b1d0ba3f01f55de7231d775892b64994ba061aaeeaaa4f662a390b3abf9e dav1d-1.5.5.tar.xz https://download.videolan.org/videolan/dav1d/1.5.5/dav1d-1.5.5.tar.xz
6ffcb593207be92584df15b32466ed64bbec99109f007c82205f0194572411a1 opus-1.6.1.tar.gz https://downloads.xiph.org/releases/opus/opus-1.6.1.tar.gz
3df5124d5ad3a98312ffd7ba6a9b36230e4f8a3e66d3ce0f425e336c32d216eb lame-4.0.tar.gz https://downloads.sourceforge.net/project/lame/lame/4.0/lame-4.0.tar.gz
83e6704730683d004d20e21b8f7f55dcb3383cdf84c0daedf30bde175f774638 libogg-1.3.6.tar.gz https://downloads.xiph.org/releases/ogg/libogg-1.3.6.tar.gz
b33cc4934322bcbf6efcbacf49e3ca01aadbea4114ec9589d1b1e9d20f72954b libvorbis-1.3.7.tar.xz https://downloads.xiph.org/releases/vorbis/libvorbis-1.3.7.tar.xz
d0cd841bc8e55b9da888106c00dc256d05b7d1d8e5a46f4be4eb4c5125bd2dc4 pkgconf-3.0.11.tar.xz https://distfiles.ariadne.space/pkgconf/pkgconf-3.0.11.tar.xz
87336eba53b4acfe917424ab5d500d2b0054d9f5148d35c2273ccf2cfb712f0d nasm-3.02.tar.xz https://www.nasm.us/pub/nasm/releasebuilds/3.02/nasm-3.02.tar.xz
698feae069cef3ecd4d7aaf281d7df359bdfcf555a9a1564383d3b913fa8a736 meson-1.11.2.tar.gz https://github.com/mesonbuild/meson/releases/download/1.11.2/meson-1.11.2.tar.gz
974d6b2f4eeefa25625d34da3cb36bdcebe7fbce40f4c16ac0835fd1c0cbae17 ninja-1.13.2.tar.gz https://github.com/ninja-build/ninja/archive/refs/tags/v1.13.2.tar.gz
SOURCES

build() (
  local component=$1
  shift
  cd "$work/$component"
  echo "Building $component"
  if ! { ./configure --prefix="$prefix" "$@" && make -j"$jobs" && make install; } > "$work/$component.log" 2>&1; then
    tail -n 100 "$work/$component.log" >&2
    return 1
  fi
)

build pkgconf-3.0.11 --enable-static --disable-shared
if [[ "$architecture" == x86_64 ]]; then
  build nasm-3.02
fi

build x264-b35605ace3ddf7c1a5d67a2eb553f034aef41d55 \
  --enable-static --enable-pic --disable-cli --disable-opencl --disable-lavf --disable-swscale
build libvpx-1.17.0 --target="$architecture-darwin20-gcc" \
  --enable-pic --enable-vp9-highbitdepth --disable-shared --disable-examples --disable-tools \
  --disable-docs --disable-unit-tests

echo 'Building Ninja 1.13.2'
if ! (cd "$work/ninja-1.13.2" && /usr/bin/python3 configure.py --bootstrap --with-python=/usr/bin/python3) \
  > "$work/ninja.log" 2>&1; then
  tail -n 100 "$work/ninja.log" >&2
  exit 1
fi
install -m 755 "$work/ninja-1.13.2/ninja" "$prefix/bin/ninja"
export NINJA="$prefix/bin/ninja"

echo 'Building dav1d 1.5.5'
meson=(/usr/bin/python3 "$work/meson-1.11.2/meson.py")
if ! {
  "${meson[@]}" setup "$work/build-dav1d" "$work/dav1d-1.5.5" \
    --prefix="$prefix" --libdir=lib --buildtype=release --default-library=static --wrap-mode=nofallback \
    -Denable_tests=false -Denable_tools=false -Dxxhash_muxer=disabled &&
  "${meson[@]}" compile -C "$work/build-dav1d" -j "$jobs" &&
  "${meson[@]}" install -C "$work/build-dav1d" --no-rebuild
} > "$work/dav1d.log" 2>&1; then
  tail -n 100 "$work/dav1d.log" >&2
  exit 1
fi

build opus-1.6.1 --enable-static --disable-shared --disable-doc --disable-extra-programs
build lame-4.0 --enable-static --disable-shared --disable-frontend --disable-decoder
build libogg-1.3.6 --enable-static --disable-shared
# This legacy Darwin linker flag has been removed from recent Apple toolchains.
sed -i '' 's/ -force_cpusubtype_ALL//g' "$work/libvorbis-1.3.7/configure"
build libvorbis-1.3.7 --enable-static --disable-shared --disable-examples \
  "OGG_CFLAGS=-I$prefix/include" "OGG_LIBS=-L$prefix/lib -logg"
build ffmpeg-9.1 \
  --arch="$architecture" --disable-autodetect --disable-doc --disable-debug --disable-ffplay \
  --enable-static --disable-shared --enable-gpl --enable-libx264 --enable-libvpx \
  --enable-libdav1d --enable-libopus --enable-libmp3lame --enable-libvorbis --enable-videotoolbox \
  --enable-audiotoolbox --enable-securetransport --enable-zlib --enable-bzlib --enable-iconv \
  --pkg-config="$PKG_CONFIG" --pkg-config-flags=--static \
  --extra-cflags="-I$prefix/include" --extra-ldflags="-L$prefix/lib" --extra-libs=-liconv

for program in ffmpeg ffprobe; do
  executable="$prefix/bin/$program"
  test "$(lipo -archs "$executable")" = "$architecture"
  # Inspect the emitted binary as well as setting the deployment flag. Every
  # dylib dependency must come from macOS itself.
  vtool -show-build "$executable" | awk '$1 == "minos" && ($2 == "11.0" || $2 == "11.0.0") { supported=1 } END { exit !supported }'
  otool -L "$executable" | awk 'NR > 1 && $1 !~ /^\/usr\/lib\// && $1 !~ /^\/System\/Library\/Frameworks\// { print; invalid=1 } END { exit invalid }'
  "$executable" -version
done
install -m 755 "$prefix/bin/ffmpeg" "$prefix/bin/ffprobe" "$bin_dir/"

install -m 644 "$work/ffmpeg-9.1/COPYING.GPLv2" "$license_dir/FFmpeg-GPL-2.0.txt"
install -m 644 "$work/ffmpeg-9.1/LICENSE.md" "$license_dir/FFmpeg-LICENSE.md"
install -m 644 "$work/x264-b35605ace3ddf7c1a5d67a2eb553f034aef41d55/COPYING" "$license_dir/x264.txt"
install -m 644 "$work/libvpx-1.17.0/LICENSE" "$license_dir/libvpx.txt"
install -m 644 "$work/libvpx-1.17.0/PATENTS" "$license_dir/libvpx-PATENTS.txt"
install -m 644 "$work/libvpx-1.17.0/third_party/x86inc/LICENSE" "$license_dir/libvpx-x86inc.txt"
install -m 644 "$work/dav1d-1.5.5/COPYING" "$license_dir/dav1d.txt"
install -m 644 "$work/dav1d-1.5.5/doc/PATENTS" "$license_dir/dav1d-PATENTS.txt"
install -m 644 "$work/opus-1.6.1/COPYING" "$license_dir/Opus.txt"
install -m 644 "$work/lame-4.0/COPYING" "$license_dir/LAME.txt"
install -m 644 "$work/libogg-1.3.6/COPYING" "$license_dir/libogg.txt"
install -m 644 "$work/libvorbis-1.3.7/COPYING" "$license_dir/libvorbis.txt"
cat > "$license_dir/SOURCE.txt" <<'NOTICE'
This package uses FFmpeg 9.1 as separate command-line programs under the GNU
General Public License, version 2 or later. Installers include the notices for
the codec libraries compiled into FFmpeg. Allonsy runs these programs as
independent processes and is separately licensed.

This build includes the LAME MP3 encoder from https://lame.sourceforge.io/.

Download the complete corresponding source and the build script from the same
Allonsy GitHub release as this binary package. The source asset is named
allonsy-macos-ffmpeg-source.tar.gz.
https://github.com/paulbalaji/allonsy/releases
NOTICE

if ! cmp -s "$script" "$source_dir/build-macos-ffmpeg.sh"; then
  install -m 644 "$script" "$source_dir/build-macos-ffmpeg.sh"
fi
cat > "$source_dir/README.txt" <<'SOURCE_README'
These are the complete corresponding sources for FFmpeg and FFprobe shipped in
Allonsy for macOS, including the codec libraries and build utilities. Extract
the source archive and run the included script on a native Mac of the desired
architecture with Xcode Command Line Tools installed:

  bash ./build-macos-ffmpeg.sh ./bin ./licenses .

The script verifies the source hashes before compiling. It reads the included
source archives and does not need network access when they are all available.
SOURCE_README
