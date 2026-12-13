#!/bin/bash
# Builds libfotufilm.dylib, the engine behind fotufilm.h, for Fotufilm Desktop. Like the Mac app it
# links the ahead-of-time Halide kernels, so no develop ever waits on a compiler, and it exports
# nothing but the C interface.
set -euo pipefail
cd "$(cd "$(dirname "$0")" && pwd -P)/.."
source tools/desktop-build-config.sh

OUT="build/engine"
OBJ="$OUT/obj"
KERNELS="build/halide-macos"
LIBRARY="$OUT/libfotufilm.dylib"
SDK="$(xcrun --sdk macosx --show-sdk-path)"
mkdir -p "$OBJ"

tools/generate-halide-aot.sh macos "$KERNELS"

python3 tools/compile-if-needed.py xcrun clang++ -std=c++17 -O2 -gline-tables-only \
  -fvisibility=hidden -fvisibility-inlines-hidden -ffunction-sections -fdata-sections -c \
  -ffile-prefix-map="$PWD"=Fotufilm \
  -isysroot "$SDK" -target arm64-apple-macos14.0 \
  -DFOTUFILM_HALIDE_IOS_AOT=1 \
  -I"$KERNELS" -ISources/FotufilmHalide/include \
  Sources/FotufilmHalide/FotufilmHalideIOS.cpp \
  -o "$OBJ/FotufilmHalideIOS.o"

# One module, as the Mac app is built: the header reaches Swift through its own module map.
VOGEL_BUILD="${FOTUFILM_VOGEL_BUILD_DIR:-$PWD/film-engine/build}"
VOGEL_ENABLED=0
VOGEL_SWIFT_FLAGS=()
VOGEL_LINK_LIBS=()
if [[ "${FOTUFILM_DISABLE_VOGEL:-0}" != "1" && -f "$VOGEL_BUILD/libFilmCAPI.a" \
      && -f "$VOGEL_BUILD/libFilmSession.a" && -f "$VOGEL_BUILD/libFilmGraph.a" \
      && -f "$VOGEL_BUILD/libFilmCompute.a" && -f "$VOGEL_BUILD/libFilmAssets.a" ]]; then
  VOGEL_ENABLED=1
  VOGEL_SWIFT_FLAGS=(-DFOTUFILM_VOGEL_ENABLED)
  VOGEL_LINK_LIBS=(
    "$VOGEL_BUILD/libFilmCAPI.a"
    "$VOGEL_BUILD/libFilmSession.a"
    "$VOGEL_BUILD/libFilmGraph.a"
    "$VOGEL_BUILD/libFilmCompute.a"
    "$VOGEL_BUILD/libFilmAssets.a"
  )
fi

cat > "$OBJ/module.modulemap" <<MAP
module CFotufilmHost {
  header "$PWD/Sources/CFotufilmHost/include/fotufilm.h"
  export *
}
MAP
if [[ "$VOGEL_ENABLED" == "1" ]]; then
cat >> "$OBJ/module.modulemap" <<MAP
module CFilmEngineVogel {
  header "$PWD/film-engine/include/film/capi/film_capi.h"
  export *
}
MAP
fi
nm -gU "$OBJ/FotufilmHalideIOS.o" >/dev/null
grep -o 'fotufilm_[a-z0-9_]*(' Sources/CFotufilmHost/include/fotufilm.h \
  | tr -d '(' | sort -u | sed 's/^/_/' > "$OBJ/exports.txt"

python3 tools/compile-if-needed.py xcrun swiftc ${SOURCE_BUILD_FLAGS[@]+"${SOURCE_BUILD_FLAGS[@]}"} \
  ${VOGEL_SWIFT_FLAGS[@]+"${VOGEL_SWIFT_FLAGS[@]}"} \
  -ISources/FotufilmHalide/include \
  -Ifilm-engine/include \
  -Xcc -fmodule-map-file="$OBJ/module.modulemap" \
  -sdk "$SDK" -target arm64-apple-macos14.0 -swift-version 5 \
  -O -whole-module-optimization -g -parse-as-library \
  -file-prefix-map "$PWD=Fotufilm" \
  -file-prefix-map "$FOTUFILM_CORE_SOURCE_DIR=Fotufilm/Sources/FotufilmCore" \
  -module-name FotufilmHost -emit-object \
  "$FOTUFILM_CORE_SOURCE_DIR"/*.swift \
  Sources/FotufilmMetal/*.swift \
  Sources/FotufilmImaging/*.swift \
  Sources/FotufilmEditModel/*.swift \
  Sources/FotufilmStockMatch/*.swift \
  Sources/FotufilmPlugins/*.swift \
  Sources/FotufilmUpdate/*.swift \
  Sources/FotufilmTether/*.swift \
  Sources/FotufilmHost/*.swift \
  -o "$OBJ/FotufilmHost.o"

xcrun swiftc -sdk "$SDK" -target arm64-apple-macos14.0 -emit-library \
  "$OBJ/FotufilmHost.o" "$OBJ/FotufilmHalideIOS.o" "$KERNELS"/*.a \
  ${VOGEL_LINK_LIBS[@]+"${VOGEL_LINK_LIBS[@]}"} \
  -Xlinker -lc++ -Xlinker -dead_strip \
  -Xlinker -exported_symbols_list -Xlinker "$OBJ/exports.txt" \
  -Xlinker -install_name -Xlinker @rpath/libfotufilm.dylib \
  -framework Metal -framework CoreImage -framework Accelerate -framework QuartzCore \
  -framework ImageIO -framework CoreGraphics -framework CoreVideo -framework AVFoundation \
  -framework IOKit -framework IOUSBHost \
  -o "$LIBRARY"

# Symbols for crash reports stay beside the library, never in it: the shipped copy keeps only the
# C interface it exports.
xcrun dsymutil "$LIBRARY" -o "$LIBRARY.dSYM"
xcrun strip -S -x "$LIBRARY"

# The films, the reflectance prior and the camera profiles the engine reads from its bundle.
tools/copy-shipping-resources.sh "$OUT/Resources" --camera-profiles >/dev/null
if [[ "$VOGEL_ENABLED" == "1" ]]; then
  rm -rf "$OUT/Resources/vogel"
  mkdir -p "$OUT/Resources/vogel/shaders/metal"
  cp -R "$VOGEL_BUILD/shaders/metal/"*.metallib "$OUT/Resources/vogel/shaders/metal/"
  cp "$VOGEL_BUILD/assets/full_catalog.ffpack" "$OUT/Resources/vogel/full_catalog.ffpack"
fi
# File › Use Sample Photo: the Mac app's generated chart, no photography in it.
swift tools/generate-example-image.swift "$OUT/Resources/sample.png"
echo "Built $LIBRARY"
