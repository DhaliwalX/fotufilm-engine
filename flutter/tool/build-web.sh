#!/bin/bash
# Builds the editor for the browser: the Flutter UI compiled to WebAssembly, with the web
# editor's engine bridge bundled beside it at engine/bridge.js. The engine's runtime assets (its
# WASM modules and film packs, from tools/build-wasm.sh) are served at engine/ too: tool/serve-web.mjs
# serves them in place, and `--assets <dir>` copies them in, leaving out the development ones, so
# build/web is the whole site to deploy. FOTUFILM_BASE is the path it is served under (default /);
# FLUTTER names the flutter tool (default: the one on PATH), as for build.sh.
#
#   tool/build-web.sh [--assets <a browser build's web/public>]
set -euo pipefail
cd "$(dirname "$0")/.."
base="${FOTUFILM_BASE:-/}"
flutter_tool="${FLUTTER:-flutter}"
assets=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --assets) assets="$(cd "$2" && pwd)"; shift 2 ;;
    *) echo "Unknown option $1" >&2; exit 2 ;;
  esac
done

[[ -f assets/generated/controls.json ]] || tool/prepare.sh
vogel_build="${FOTUFILM_VOGEL_BUILD_DIR:-../film-engine/build}"
vogel_wasm="${FOTUFILM_VOGEL_WASM_DIR:-../film-engine/build-wasm}"
if [[ -d "$vogel_build/shaders/wgsl" && -f "$vogel_wasm/vogel.wasm" ]]; then
  vogel_out="${assets:-../web/public}/vogel"
  PYTHONDONTWRITEBYTECODE=1 python3 ../tools/sync-web-vogel.py \
    --build-dir "$vogel_build" \
    --wasm-dir "$vogel_wasm" \
    --out-dir "$vogel_out"
fi
"$flutter_tool" build web --wasm --release --base-href "$base"
(cd ../web && FOTUFILM_BASE="$base" FOTUFILM_ASSETS="$assets" \
  npx vite build --config vite.flutter.config.js --logLevel warn)
if [[ -n "$assets" ]]; then
  # The browser editor runs exclusively on Slang/Vogel WebGPU, so exclude legacy Halide WASM
  # binaries, Halide packs/deltas, static fallback images, parity fixtures, tests and dev files.
  rsync -a --exclude /parity --exclude /test --exclude /demo-scene.exr \
    --exclude /robots.txt --exclude /sitemap.xml --exclude /site.webmanifest \
    --exclude /fotufilm.mjs --exclude /fotufilm.wasm \
    --exclude /fotufilm-webgpu.mjs --exclude /fotufilm-webgpu.wasm \
    --exclude /fallback --exclude /scene.png \
    --exclude '/packs/*.pack' --exclude '/packs/*.stages' --exclude /packs/media \
    "$assets/" build/web/engine/
fi
echo "Built build/web${assets:+ with the engine from $assets}."
