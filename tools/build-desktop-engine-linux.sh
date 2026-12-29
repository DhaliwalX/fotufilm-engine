#!/bin/bash
# Builds libfotufilm.so, the engine behind fotufilm.h, for Fotufilm Desktop on Linux. Like the Mac
# library it links ahead-of-time Halide kernels, here the desktop graph for CUDA and for Vulkan
# (FotufilmHalideLinux.cpp chooses between them when the app starts), so no develop waits on a
# compiler and no Halide compiler ships. It exports nothing but the C interface, and carries the
# Swift runtime inside it where the toolchain has a static one (FOTUFILM_SWIFT_STDLIB below).
# Vogel, the default engine, is linked in with its Vulkan backend and its shaders beside the films;
# slangc has to be on the PATH or under SLANG_ROOT. FOTUFILM_DISABLE_VOGEL=1 leaves it out.
#   HALIDE_ROOT=… SLANG_ROOT=… tools/build-desktop-engine-linux.sh
set -euo pipefail
cd "$(cd "$(dirname "$0")" && pwd -P)/.."
source tools/desktop-build-config.sh

OUT="build/engine"
OBJ="$OUT/obj"
KERNELS="${FOTUFILM_LINUX_KERNELS:-build/halide-linux-x86_64}"
LIBRARY="$OUT/libfotufilm.so"
mkdir -p "$OBJ"

# Generating both sets takes a while on a large machine; the script regenerates them only when the
# generator's sources or the Halide compiler changed since the last run. Kernels built elsewhere
# (FOTUFILM_LINUX_KERNELS without HALIDE_ROOT) are used as they are.
if [[ -n "${HALIDE_ROOT:-}" || ! -f "$KERNELS/fotufilm_aot_runtime.a" ]]; then
  tools/generate-halide-aot-linux.sh "$KERNELS"
fi

"${CXX:-clang++}" -std=c++17 -O2 -g1 -fPIC \
  -fvisibility=hidden -fvisibility-inlines-hidden -ffunction-sections -fdata-sections -c \
  -ffile-prefix-map="$PWD"=Fotufilm \
  -DFOTUFILM_HALIDE_LINUX_AOT=1 \
  -I"$KERNELS" -ISources/FotufilmHalide/include -ISources/FotufilmHalide \
  Sources/FotufilmHalide/FotufilmHalideLinux.cpp \
  -o "$OBJ/FotufilmHalideLinux.o"

# Photographs and stills through the system's codec libraries (Sources/CFotufilmCodecs), linked
# dynamically: the AppImage carries them.
CODEC_PACKAGES=(libraw_r lcms2 libjpeg libpng libtiff-4 libheif OpenEXR)
pkg-config --exists "${CODEC_PACKAGES[@]}" || {
  echo "error: the codec development packages are missing (flutter/README.md lists them)" >&2
  exit 1
}
read -r -a CODEC_CFLAGS <<< "$(pkg-config --cflags "${CODEC_PACKAGES[@]}")"
# Handed to the linker in order, so --as-needed drops the libraries nothing calls.
CODEC_LIBS=(-Xlinker --as-needed)
for flag in $(pkg-config --libs "${CODEC_PACKAGES[@]}"); do
  [[ "$flag" == -l* || "$flag" == -L* ]] && CODEC_LIBS+=(-Xlinker "$flag")
done
CODEC_LIBS+=(-Xlinker --no-as-needed)
for source in Sources/CFotufilmCodecs/*.cpp; do
  "${CXX:-clang++}" -std=c++17 -O2 -g1 -fPIC \
    -fvisibility=hidden -fvisibility-inlines-hidden -ffunction-sections -fdata-sections -c \
    -ffile-prefix-map="$PWD"=Fotufilm "${CODEC_CFLAGS[@]}" -ISources/CFotufilmCodecs/include \
    "$source" -o "$OBJ/codecs-$(basename "$source" .cpp).o"
done

# Movies through the system's FFmpeg (Sources/CFotufilmVideo): compiled once against the headers of
# each major version, loaded when first asked for, never linked or carried. Versions.cpp picks the
# copy that matches the machine's libraries.
FFMPEG_HEADERS="$(tools/fetch-ffmpeg-headers.sh)"
VIDEO_FLAGS=(-std=c++17 -O2 -g1 -fPIC
  -fvisibility=hidden -fvisibility-inlines-hidden -ffunction-sections -fdata-sections -c
  -ffile-prefix-map="$PWD"=Fotufilm -ISources/CFotufilmVideo/include)
rm -f "$OBJ"/video-*.o
for version in 6 7 8; do
  for source in Sources/CFotufilmVideo/*.cpp; do
    [[ "$source" == */Versions.cpp ]] && continue
    "${CXX:-clang++}" "${VIDEO_FLAGS[@]}" -isystem "$FFMPEG_HEADERS/ffmpeg-$version" \
      -DFFV_FFMPEG="$version" -include Sources/CFotufilmVideo/Versioned.h \
      "$source" -o "$OBJ/video-$version-$(basename "$source" .cpp).o"
  done
done
"${CXX:-clang++}" "${VIDEO_FLAGS[@]}" -DFFV_VERSIONS=1 \
  Sources/CFotufilmVideo/Versions.cpp -o "$OBJ/video-Versions.o"

# Vogel: configured the first time, brought up to date after that. It is what the app opens with, so
# a build that cannot make it stops here instead of shipping without it.
VOGEL_BUILD="${FOTUFILM_VOGEL_BUILD_DIR:-$PWD/film-engine/build}"
VOGEL_SWIFT_FLAGS=()
VOGEL_LINK_LIBS=()
if [[ "${FOTUFILM_DISABLE_VOGEL:-0}" != "1" ]]; then
  if [[ ! -f "$VOGEL_BUILD/CMakeCache.txt" ]]; then
    cmake -S film-engine -B "$VOGEL_BUILD" -DCMAKE_BUILD_TYPE=Release \
      -DCMAKE_CXX_COMPILER="${CXX:-clang++}" -DCMAKE_POSITION_INDEPENDENT_CODE=ON \
      -DFILM_HIDDEN_VISIBILITY=ON -DFILM_BUILD_TOOLS=OFF -DFILM_BUILD_TESTS=OFF
  fi
  fotufilm_refresh_vogel_build "$VOGEL_BUILD"
  for name in FilmCAPI FilmSession FilmGraph FilmCompute FilmAssets; do
    [[ -f "$VOGEL_BUILD/lib$name.a" ]] || {
      echo "error: no $VOGEL_BUILD/lib$name.a (flutter/README.md lists what Vogel needs)" >&2
      exit 1
    }
    VOGEL_LINK_LIBS+=("$VOGEL_BUILD/lib$name.a")
  done
  VOGEL_SWIFT_FLAGS=(-DFOTUFILM_VOGEL_ENABLED -Ifilm-engine/include)
fi

cat > "$OBJ/module.modulemap" <<MAP
module CFotufilmHost {
  header "$PWD/Sources/CFotufilmHost/include/fotufilm.h"
  export *
}
MAP
if [[ ${#VOGEL_LINK_LIBS[@]} -gt 0 ]]; then
cat >> "$OBJ/module.modulemap" <<MAP
module CFilmEngineVogel {
  header "$PWD/film-engine/include/film/capi/film_capi.h"
  export *
}
MAP
fi
{
  echo "{ global:"
  grep -o 'fotufilm_[a-z0-9_]*(' Sources/CFotufilmHost/include/fotufilm.h | tr -d '(' | sort -u \
    | sed 's/$/;/'
  echo "local: *; };"
} > "$OBJ/exports.map"

# One module, as on the Mac. Metal's sources stay out; Linux develops through the kernels above.
swiftc ${SOURCE_BUILD_FLAGS[@]+"${SOURCE_BUILD_FLAGS[@]}"} \
  ${VOGEL_SWIFT_FLAGS[@]+"${VOGEL_SWIFT_FLAGS[@]}"} \
  -ISources/FotufilmHalide/include \
  -Xcc -fmodule-map-file="$OBJ/module.modulemap" \
  -Xcc -fmodule-map-file="$PWD/Sources/CFotufilmCodecs/include/module.modulemap" \
  -Xcc -fmodule-map-file="$PWD/Sources/CFotufilmVideo/include/module.modulemap" \
  -swift-version 5 -O -whole-module-optimization -g -parse-as-library \
  -file-prefix-map "$PWD=Fotufilm" \
  -file-prefix-map "$FOTUFILM_CORE_SOURCE_DIR=Fotufilm/Sources/FotufilmCore" \
  -module-name FotufilmHost -emit-object -Xcc -fPIC \
  "$FOTUFILM_CORE_SOURCE_DIR"/*.swift \
  Sources/FotufilmImaging/*.swift \
  Sources/FotufilmEditModel/*.swift \
  Sources/FotufilmStockMatch/*.swift \
  Sources/FotufilmPlugins/*.swift \
  Sources/FotufilmUpdate/*.swift \
  Sources/FotufilmHost/*.swift \
  -o "$OBJ/FotufilmHost.o"

# The Swift runtime and Foundation go inside the library, so it runs on any distribution. A
# toolchain without a static runtime (lib/swift_static), such as Fedora's swift-lang, links the
# system's instead: that library runs only where the same Swift is installed, and the AppImage
# refuses it. FOTUFILM_SWIFT_STDLIB=static or dynamic chooses.
SWIFT_STDLIB="${FOTUFILM_SWIFT_STDLIB:-}"
if [[ -z "$SWIFT_STDLIB" ]]; then
  SWIFT_RESOURCES="$(swiftc -print-target-info \
    | python3 -c 'import json, sys; print(json.load(sys.stdin)["paths"]["runtimeResourcePath"])')"
  SWIFT_STDLIB=dynamic
  [[ -d "$SWIFT_RESOURCES/../swift_static" ]] && SWIFT_STDLIB=static
fi
case "$SWIFT_STDLIB" in
  static)
    STDLIB_FLAGS=(-static-stdlib
      -lFoundationNetworking -l_CFURLSessionInterface -lCoreFoundation -l_FoundationCollections
      -lswiftSynchronization -l_FoundationICU -l_FoundationCShims -lcurl) ;;
  dynamic)
    echo "warning: linking the system's Swift runtime; this libfotufilm.so is not portable" >&2
    STDLIB_FLAGS=() ;;
  *)
    echo "error: FOTUFILM_SWIFT_STDLIB must be static or dynamic" >&2
    exit 1 ;;
esac
# $ORIGIN: the Flutter app loads the engine by path, so the libraries an AppImage carries beside it
# are found from the library itself.
swiftc -emit-library ${STDLIB_FLAGS[@]+"${STDLIB_FLAGS[@]}"} \
  "$OBJ/FotufilmHost.o" "$OBJ/FotufilmHalideLinux.o" "$OBJ"/codecs-*.o "$OBJ"/video-*.o \
  "$KERNELS"/*.a ${VOGEL_LINK_LIBS[@]+"${VOGEL_LINK_LIBS[@]}"} \
  -Xlinker --gc-sections -Xlinker --version-script="$OBJ/exports.map" \
  -Xlinker -soname -Xlinker libfotufilm.so \
  -Xlinker -rpath -Xlinker '$ORIGIN' \
  "${CODEC_LIBS[@]}" -lstdc++ -ldl -lpthread \
  -o "$LIBRARY"

# Symbols for crash reports stay beside the library, never in it.
objcopy --only-keep-debug "$LIBRARY" "$LIBRARY.debug"
strip --strip-debug --strip-unneeded "$LIBRARY"
objcopy --add-gnu-debuglink="$LIBRARY.debug" "$LIBRARY"

# The films, the reflectance prior, the camera and the lens profiles the engine reads from beside it.
tools/copy-shipping-resources.sh "$OUT/Resources" --camera-profiles --lens-profiles >/dev/null
if [[ ${#VOGEL_LINK_LIBS[@]} -gt 0 ]]; then
  fotufilm_copy_and_verify_vogel_resources "$VOGEL_BUILD" "$OUT/Resources/vogel" spirv spv
fi
echo "Built $LIBRARY"
