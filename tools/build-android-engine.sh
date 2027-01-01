#!/bin/bash
# Builds libfotufilm.so, the engine behind fotufilm.h, for the Flutter editor on Android (arm64).
# It is the Linux desktop engine (tools/build-desktop-engine-linux.sh) cross-compiled, developing on
# Vogel alone (FOTUFILM_VOGEL_ONLY): no Halide is built or linked. Vogel is linked in with its
# Vulkan backend, beside the same Swift engine, photographs through the portable codecs and movies
# through FFmpeg, loaded when first asked for. The Swift runtime and FFmpeg ride beside it in the
# APK; the films, camera profiles and Vogel's shaders go in as assets, which the app unpacks before
# it opens the library (flutter/android/.../EngineResources.kt).
#
#   SLANG_ROOT=… tools/build-android-engine.sh
#
# FOTUFILM_RAW_DECODER names a library with a RAW decoder of your own for the app to carry
# (Sources/CFotufilmHost/include/fotufilm_raw.h), and a NOTICES.txt beside it goes along. Without it
# LibRaw develops every camera RAW.
#
# Needs the Android NDK (ANDROID_NDK_HOME, or the newest under ANDROID_HOME/ndk), a swift.org
# toolchain and its matching Swift SDK for Android (SWIFT_TOOLCHAIN, SWIFT_SDK), the codecs and
# FFmpeg for Android (tools/build-android-codecs.sh, in FOTUFILM_ANDROID_DEPS), and for Vogel
# CMake, flatc with its headers and slangc (on the PATH or under SLANG_ROOT).
set -euo pipefail
cd "$(cd "$(dirname "$0")" && pwd -P)/.."
source tools/desktop-build-config.sh

TRIPLE=aarch64-unknown-linux-android28
ABI=arm64-v8a
OUT="flutter/build/android-engine"
OBJ="build/android-engine/obj"
DEPS="${FOTUFILM_ANDROID_DEPS:-build/android-deps}/arm64"
LIBRARY="$OUT/jniLibs/$ABI/libfotufilm.so"
mkdir -p "$OBJ" "$OUT/jniLibs/$ABI"

# --- The toolchains -------------------------------------------------------------------------------
ANDROID_SDK="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Library/Android/sdk}}"
NDK="${ANDROID_NDK_HOME:-$(ls -d "$ANDROID_SDK"/ndk/*/ 2>/dev/null | sort -V | tail -1)}"
NDK="${NDK%/}"
NDK_BIN="$NDK/toolchains/llvm/prebuilt/darwin-x86_64/bin"
[[ -d "$NDK_BIN" ]] || NDK_BIN="$NDK/toolchains/llvm/prebuilt/$(uname -s | tr '[:upper:]' '[:lower:]')-x86_64/bin"
[[ -x "$NDK_BIN/clang++" ]] || { echo "error: no Android NDK (set ANDROID_NDK_HOME)" >&2; exit 1; }
CXX="$NDK_BIN/aarch64-linux-android28-clang++"
CC="$NDK_BIN/aarch64-linux-android28-clang"

TOOLCHAIN="${SWIFT_TOOLCHAIN:-/Library/Developer/Toolchains/swift-6.3.3-RELEASE.xctoolchain}"
SWIFTC="$TOOLCHAIN/usr/bin/swiftc"
[[ -x "$SWIFTC" ]] || {
  echo "error: set SWIFT_TOOLCHAIN to a swift.org toolchain matching the Swift SDK" >&2
  echo "       (Xcode's Swift cannot read the SDK's modules)" >&2
  exit 1; }
SWIFT_SDK="${SWIFT_SDK:-swift-6.3.3-RELEASE_android}"
BUNDLE="$HOME/.swiftpm/swift-sdks/$SWIFT_SDK.artifactbundle/swift-android"
[[ -d "$BUNDLE" ]] || BUNDLE="$HOME/Library/org.swift.swiftpm/swift-sdks/$SWIFT_SDK.artifactbundle/swift-android"
[[ -d "$BUNDLE" ]] || { echo "error: Swift SDK $SWIFT_SDK is not installed" >&2; exit 1; }
SWIFT_RESOURCES="$BUNDLE/swift-resources/usr/lib/swift-aarch64"
# The SDK's sysroot and clang headers are links into an NDK, made by its setup script; made again
# when they lead to another NDK than this one, or nowhere.
SYSROOT="$BUNDLE/ndk-sysroot"
NDK_SYSROOT="$NDK/toolchains/llvm/prebuilt/$(basename "$(dirname "$NDK_BIN")")/sysroot"
if [[ "$(readlink "$SYSROOT/usr/include" 2>/dev/null)" != "$NDK_SYSROOT/usr/include" \
      || ! -f "$SWIFT_RESOURCES/clang/include/stddef.h" ]]; then
  (cd "$BUNDLE" && ANDROID_NDK_HOME="$NDK" bash scripts/setup-android-sdk.sh)
fi

CFLAGS_COMMON=(-O2 -g1 -fPIC -fvisibility=hidden -fvisibility-inlines-hidden
  -ffunction-sections -fdata-sections -ffile-prefix-map="$PWD"=Fotufilm
  # The codecs can live outside the checkout; their headers are named relative too.
  -ffile-prefix-map="$(cd "$DEPS" 2>/dev/null && pwd -P || echo "$DEPS")"=android-deps)

# --- 1. The engine's C++ helpers ------------------------------------------------------------------
# The scan merge in plain C++, and the entry points of the kernels this build has none of.
echo "Compiling the engine's helpers…"
rm -f "$OBJ"/helper-*.o "$OBJ/FotufilmHalideLinux.o"
for source in FotufilmHalide FotufilmNegativeScan FotufilmTransport FotufilmFilmTileBuild; do
  "$CXX" -std=c++17 "${CFLAGS_COMMON[@]}" -c -DFOTUFILM_VOGEL_ONLY=1 \
    -ISources/FotufilmHalide/include -ISources/FotufilmHalide \
    "Sources/FotufilmHalide/$source.cpp" -o "$OBJ/helper-$source.o"
done

# --- 2. The codecs and FFmpeg's headers -----------------------------------------------------------
[[ -f "$DEPS/lib/libjpeg.a" ]] || {
  echo "error: no Android codecs in $DEPS (run tools/build-android-codecs.sh)" >&2; exit 1; }
CODEC_CFLAGS=(-I"$DEPS/include/libraw" -I"$DEPS/include" -I"$DEPS/include/libpng16"
  -I"$DEPS/include/OpenEXR" -I"$DEPS/include/Imath" -pthread)
echo "Compiling the codecs…"
rm -f "$OBJ"/codecs-*.o "$OBJ"/video-*.o
for source in Sources/CFotufilmCodecs/*.cpp; do
  "$CXX" -std=c++17 "${CFLAGS_COMMON[@]}" -c "${CODEC_CFLAGS[@]}" \
    -ISources/CFotufilmCodecs/include "$source" -o "$OBJ/codecs-$(basename "$source" .cpp).o"
done
for source in Sources/CFotufilmVideo/*.cpp; do
  "$CXX" -std=c++17 "${CFLAGS_COMMON[@]}" -c -I"$DEPS/include" \
    -ISources/CFotufilmVideo/include "$source" -o "$OBJ/video-$(basename "$source" .cpp).o"
done

# --- 3. Vogel --------------------------------------------------------------------------------------
VOGEL_BUILD="${FOTUFILM_VOGEL_ANDROID_BUILD_DIR:-$PWD/build/android-engine/vogel}"
VOGEL_LINK_LIBS=()
if [[ ! -f "$VOGEL_BUILD/CMakeCache.txt" ]]; then
  cmake -S film-engine -B "$VOGEL_BUILD" -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_TOOLCHAIN_FILE="$NDK/build/cmake/android.toolchain.cmake" \
    -DANDROID_ABI="$ABI" -DANDROID_PLATFORM=android-28 -DANDROID_STL=c++_shared \
    -DFILM_VULKAN_INCLUDE_DIR="$NDK_SYSROOT/usr/include" \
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

# --- 4. The Swift engine --------------------------------------------------------------------------
cat > "$OBJ/module.modulemap" <<MAP
module CFotufilmHost {
  header "$PWD/Sources/CFotufilmHost/include/fotufilm.h"
  export *
}
module CFilmEngineVogel {
  header "$PWD/film-engine/include/film/capi/film_capi.h"
  export *
}
MAP
{
  echo "{ global:"
  grep -o 'fotufilm_[a-z0-9_]*(' Sources/CFotufilmHost/include/fotufilm.h | tr -d '(' | sort -u \
    | sed 's/$/;/'
  echo "local: *; };"
} > "$OBJ/exports.map"
echo "Compiling the Swift engine…"
"$SWIFTC" -target "$TRIPLE" -sdk "$SYSROOT" -resource-dir "$SWIFT_RESOURCES" \
  ${SOURCE_BUILD_FLAGS[@]+"${SOURCE_BUILD_FLAGS[@]}"} \
  -DFOTUFILM_VOGEL_ENABLED -DFOTUFILM_VOGEL_ONLY -Ifilm-engine/include \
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

# --- 5. Link --------------------------------------------------------------------------------------
# By the NDK's clang++ rather than swiftc: the compiler-rt builtins and libunwind for Android are
# the NDK's (as android/tools/build-engine.sh in the apps finds). The codecs are linked in; FFmpeg
# is opened at run time.
echo "Linking libfotufilm.so…"
# In the order each needs the next (tools/build-android-codecs.sh builds them).
CODEC_LIBS=(-L"$DEPS/lib" -lraw_r -lheif -lde265 -ltiff -lpng16 -ljpeg -llcms2
  -lOpenEXR-3_5 -lOpenEXRUtil-3_5 -lOpenEXRCore-3_5 -lIex-3_5 -lIlmThread-3_5 -lImath-3_2)
"$CXX" -shared -fPIC -o "$LIBRARY" \
  "$SWIFT_RESOURCES/android/aarch64/swiftrt.o" \
  "$OBJ/FotufilmHost.o" "$OBJ"/helper-*.o "$OBJ"/codecs-*.o "$OBJ"/video-*.o \
  "${VOGEL_LINK_LIBS[@]}" \
  "${CODEC_LIBS[@]}" \
  -L"$SWIFT_RESOURCES/android" \
  -lswiftCore -lswiftAndroid -lswift_Concurrency -lswiftSynchronization -lswift_StringProcessing \
  -lswift_RegexParser -lFoundation -lFoundationEssentials -lFoundationInternationalization \
  -lFoundationNetworking \
  -l_FoundationICU -ldispatch -lswiftDispatch -lBlocksRuntime \
  -lz -llog -landroid -ldl -lm \
  -Wl,--no-undefined -Wl,--gc-sections -Wl,--version-script="$OBJ/exports.map" \
  -Wl,-soname,libfotufilm.so -Wl,--build-id=sha1 -Wl,-z,max-page-size=16384

# What lends the engine the app's own picture buffers (EnginePresenter.kt).
"$CXX" -std=c++17 "${CFLAGS_COMMON[@]}" -shared -ISources/CFotufilmHost/include \
  flutter/android/app/src/main/cpp/presenter.cpp -o "$OUT/jniLibs/$ABI/libfotufilm_presenter.so" \
  -landroid -lnativewindow -ldl -Wl,--no-undefined -Wl,--gc-sections \
  -Wl,-soname,libfotufilm_presenter.so -Wl,--build-id=sha1 -Wl,-z,max-page-size=16384

# --- 6. What rides beside it ----------------------------------------------------------------------
LIBRARIES=("$LIBRARY" "$OUT/jniLibs/$ABI/libfotufilm_presenter.so")
rm -f "$OUT/jniLibs/$ABI/libfotufilm_raw.so"
if [[ -n "${FOTUFILM_RAW_DECODER:-}" ]]; then
  "$NDK_BIN/llvm-readelf" --dyn-syms -W "$FOTUFILM_RAW_DECODER" | grep -q ' fotufilm_raw_decoder_v1$' || {
    echo "error: $FOTUFILM_RAW_DECODER is no RAW decoder for this version" >&2; exit 1; }
  cp "$FOTUFILM_RAW_DECODER" "$OUT/jniLibs/$ABI/libfotufilm_raw.so"
  LIBRARIES+=("$OUT/jniLibs/$ABI/libfotufilm_raw.so")
fi
# The Swift runtime and the C++ runtime it needs, walked from the library's DT_NEEDED entries, and
# FFmpeg's libraries, which the engine opens by name when a movie is first asked for.
echo "Copying the runtimes…"
python3 - "$OUT/jniLibs/$ABI" "$NDK_BIN/llvm-readelf" "$SWIFT_RESOURCES/android" \
  "$NDK_SYSROOT/usr/lib/aarch64-linux-android" "$DEPS/lib" <<'PYTHON'
import pathlib, shutil, subprocess, sys
out, readelf = pathlib.Path(sys.argv[1]), sys.argv[2]
sources = [pathlib.Path(p) for p in sys.argv[3:]]
def needed(path):
    listing = subprocess.run([readelf, "-d", str(path)], capture_output=True, text=True).stdout
    return [l.split("[")[1].split("]")[0] for l in listing.splitlines() if "NEEDED" in l and "[" in l]
roots = ["libfotufilm.so", "libfotufilm_presenter.so", "libfotufilm_raw.so"] + [p.name for p in pathlib.Path(sys.argv[5]).glob("lib*.so")]
seen, queue = set(), list(roots)
while queue:
    name = queue.pop()
    if name in seen:
        continue
    seen.add(name)
    local = out / name
    if not local.exists() or not name.startswith("libfotufilm"):
        for source in sources:
            if (source / name).is_file():
                shutil.copy2((source / name).resolve(), local)
                break
    if local.exists():
        queue += needed(local)
for stale in out.glob("*.so"):
    if stale.name not in seen:
        stale.unlink()
total = sum(p.stat().st_size for p in out.glob("*.so"))
print(f"  {len(list(out.glob('*.so')))} libraries, {total / 1048576:.1f} MB")
PYTHON
"$NDK_BIN/llvm-strip" --strip-unneeded "${LIBRARIES[@]}"

# The films, the reflectance prior and the camera profiles, as the app's assets.
rm -rf "$OUT/assets/fotufilm"
tools/copy-shipping-resources.sh "$OUT/assets/fotufilm" --camera-profiles >/dev/null
fotufilm_copy_and_verify_vogel_resources "$VOGEL_BUILD" "$OUT/assets/fotufilm/vogel" spirv spv
if [[ -n "${FOTUFILM_RAW_DECODER:-}" && -f "$(dirname "$FOTUFILM_RAW_DECODER")/NOTICES.txt" ]]; then
  cp "$(dirname "$FOTUFILM_RAW_DECODER")/NOTICES.txt" "$OUT/assets/fotufilm/RAW-DECODER-NOTICES.txt"
fi
echo "Built $LIBRARY"
