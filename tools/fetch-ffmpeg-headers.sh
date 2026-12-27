#!/bin/bash
# The headers of each FFmpeg major version the Linux engine works with, from FFmpeg's own pinned
# releases: libfotufilm.so reads their structs but never links or carries FFmpeg, and a
# distribution packages only one of the versions. Prints the directory holding ffmpeg-6,
# ffmpeg-7 and ffmpeg-8; reuses a finished download.
#   tools/fetch-ffmpeg-headers.sh
set -euo pipefail
cd "$(cd "$(dirname "$0")" && pwd -P)/.."

# The oldest release of each major version with everything Sources/CFotufilmVideo calls: later ones
# only add to it.
RELEASES=(
  "6 6.1.2 3b624649725ecdc565c903ca6643d41f33bd49239922e45c9b1442c63dca4e38"
  "7 7.0.2 8646515b638a3ad303e23af6a3587734447cb8fc0a0c064ecdb8e95c4fd8b389"
  "8 8.0 b2751fccb6cc4c77708113cd78b561059b6fa904b24162fa0be2d60273d27b8e"
)
HEADERS="$PWD/build/ffmpeg-headers"
mkdir -p "$HEADERS"
for release in "${RELEASES[@]}"; do
  read -r major version digest <<< "$release"
  target="$HEADERS/ffmpeg-$major"
  [[ -f "$target/VERSION" && "$(<"$target/VERSION")" == "$version" ]] && continue
  archive="$HEADERS/ffmpeg-$version.tar.xz"
  [[ -f "$archive" ]] || curl -sfL --retry 3 -o "$archive" \
    "https://ffmpeg.org/releases/ffmpeg-$version.tar.xz"
  if [[ "$(sha256sum "$archive" | cut -d' ' -f1)" != "$digest" ]]; then
    echo "FFmpeg $version checksum mismatch" >&2
    rm -f "$archive"
    exit 1
  fi
  rm -rf "$target"
  mkdir -p "$target"
  tar -xJf "$archive" -C "$target" --strip-components=1 --wildcards \
    "ffmpeg-$version/libav*/*.h" "ffmpeg-$version/libsw*/*.h" "ffmpeg-$version/COPYING.LGPLv2.1"
  # The one public header FFmpeg's configure writes, for x86-64.
  printf '%s\n' '#define AV_HAVE_BIGENDIAN 0' '#define AV_HAVE_FAST_UNALIGNED 1' \
    > "$target/libavutil/avconfig.h"
  echo "$version" > "$target/VERSION"
  rm -f "$archive"
done
echo "$HEADERS"
