#!/bin/bash
# Prepares, on a Mac or Linux, everything a Windows build needs that does not depend on the
# platform: Vogel's SPIR-V shaders, film catalogue and generated header, the engine's Resources, and
# the Flutter app's generated assets. The Windows machine then compiles code alone
# (tools/build-desktop-engine-windows.ps1), without slangc, flatc, Python or Node.
#   VULKAN_HEADERS=…/include tools/prepare-windows-engine-assets.sh     into build/windows-assets
set -euo pipefail
cd "$(cd "$(dirname "$0")" && pwd -P)/.."
: "${VULKAN_HEADERS:?set VULKAN_HEADERS to the include folder of Khronos Vulkan-Headers}"

OUT="$PWD/build/windows-assets"
VOGEL="$OUT/vogel-build"
cmake -S film-engine -B "$VOGEL" -DCMAKE_BUILD_TYPE=Release -DFILM_ENABLE_VULKAN=ON \
  -DFILM_BUILD_TESTS=ON -DFILM_BUILD_TOOLS=OFF -DFILM_VULKAN_INCLUDE_DIR="$VULKAN_HEADERS" \
  ${SLANGC:+-DSLANGC_EXECUTABLE="$SLANGC"} >/dev/null
cmake --build "$VOGEL" --target film_assets_schema film_shaders film_full_catalog_pack film_test_pack

rm -rf "$OUT/include" "$OUT/Resources"
mkdir -p "$OUT/include" "$OUT/Resources"
cp -R "$VOGEL/generated/include/." "$OUT/include/"
flatbuffers="$(sed -n 's/^FLATBUFFERS_INCLUDE_DIR:PATH=//p' "$VOGEL/CMakeCache.txt")"
cp -RL "$flatbuffers/flatbuffers" "$OUT/include/"
cp -RL "$VULKAN_HEADERS/vulkan" "$VULKAN_HEADERS/vk_video" "$OUT/include/"

tools/copy-shipping-resources.sh "$OUT/Resources" --camera-profiles --lens-profiles >/dev/null
mkdir -p "$OUT/Resources/vogel/shaders/spirv"
cp "$VOGEL/shaders/spirv/"*.spv "$OUT/Resources/vogel/shaders/spirv/"
cp "$VOGEL/assets/full_catalog.ffpack" "$OUT/Resources/vogel/"
cp "$VOGEL/test_open_pack.ffpack" "$OUT/"   # for -VogelTests, not shipped
if [[ "$(uname -s)" == Darwin ]]; then
  swift tools/generate-example-image.swift "$OUT/Resources/sample.png"
fi
(cd flutter && tool/prepare.sh)
echo "Prepared $OUT"
