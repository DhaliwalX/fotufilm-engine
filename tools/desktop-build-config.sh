#!/usr/bin/env bash
# Source from the repository root before building a desktop target. Every build ships the same
# public film profiles; FOTUFILM_SOURCE_BUILD=0 selects the official app identity.
export FOTUFILM_SOURCE_BUILD="${FOTUFILM_SOURCE_BUILD:-1}"

SOURCE_BUILD_FLAGS=()
# An official build can keep the source app's bundle, keychain, and imported-pack identity
# for existing installations.
if [[ "$FOTUFILM_SOURCE_BUILD" == 1 || "${FOTUFILM_USE_SOURCE_IDENTITY:-0}" == 1 ]]; then
  SOURCE_BUILD_FLAGS=(-D FOTUFILM_SOURCE_BUILD)
fi

FOTUFILM_CORE_SOURCE_DIR="${FOTUFILM_CORE_SOURCE_DIR:-$PWD/Sources/FotufilmCore}"
[[ "$FOTUFILM_CORE_SOURCE_DIR" == /* && -f "$FOTUFILM_CORE_SOURCE_DIR/FilmStock.swift" ]] || {
  echo "error: FOTUFILM_CORE_SOURCE_DIR must be an absolute path to a complete FotufilmCore source directory" >&2
  exit 1
}
export FOTUFILM_CORE_SOURCE_DIR

# Keep a configured Vogel CMake build (static libs, shaders, and full_catalog.ffpack) in sync
# with current sources before linking or bundling. Without this, an older film-engine/build can link
# newer code against stale shaders (or vice versa) and fail pipeline prewarm at launch.
fotufilm_refresh_vogel_build() {
  local vogel_build="$1"
  if [[ "${FOTUFILM_DISABLE_VOGEL:-0}" == "1" || "${FOTUFILM_SKIP_VOGEL_CMAKE_BUILD:-0}" == "1" ]]; then
    return 0
  fi
  if [[ ! -f "$vogel_build/CMakeCache.txt" ]]; then
    return 0
  fi
  if ! command -v cmake >/dev/null 2>&1; then
    echo "warning: cmake not found; using existing Vogel artifacts in $vogel_build without refreshing" >&2
    return 0
  fi
  local targets=(FilmCAPI)
  if [[ -f "$PWD/Sources/FotufilmCore/Stocks/vision500t.json" ]]; then
    targets+=(film_full_catalog_pack)
  fi
  cmake --build "$vogel_build" --target "${targets[@]}" --parallel
}

# Copy Vogel's shaders and asset pack into a bundle's vogel/ directory, and verify every entry
# declared in film-engine/shaders/manifest.json is present so a stale shader set cannot ship.
#   fotufilm_copy_and_verify_vogel_resources <build> <destination> [folder extension]
# The Mac's shaders (metal metallib) unless told otherwise; Linux takes spirv spv.
fotufilm_copy_and_verify_vogel_resources() {
  local vogel_build="$1"
  local dest_vogel_dir="$2"
  local folder="${3:-metal}"
  local extension="${4:-metallib}"
  rm -rf "$dest_vogel_dir"
  mkdir -p "$dest_vogel_dir/shaders/$folder"
  cp -R "$vogel_build/shaders/$folder/"*."$extension" "$dest_vogel_dir/shaders/$folder/"
  cp "$vogel_build/assets/full_catalog.ffpack" "$dest_vogel_dir/full_catalog.ffpack"

  local manifest="$PWD/film-engine/shaders/manifest.json"
  if [[ -f "$manifest" ]]; then
    python3 - "$manifest" "$dest_vogel_dir/shaders/$folder" "$extension" <<'PY'
import json, pathlib, re, subprocess, sys
manifest_path = pathlib.Path(sys.argv[1])
shader_dir = pathlib.Path(sys.argv[2])
extension = sys.argv[3]
entries = json.loads(manifest_path.read_text()).get("entries", [])
missing = [e["stem"] for e in entries if not (shader_dir / f'{e["stem"]}.{extension}').is_file()]
if missing:
    print(
        f"error: bundled Vogel shader directory {shader_dir} is missing {len(missing)}/{len(entries)} "
        f"manifest .{extension} files: {', '.join(missing[:10])}",
        file=sys.stderr,
    )
    sys.exit(1)
if extension != "metallib":
    sys.exit(0)

# Verify every macOS .metallib targets macOS 14.0 (air64_v26) or earlier so releases built on newer
# Xcode/macOS toolchains do not ship shaders that fail to load on macOS 14/15/26.
too_new = []
for e in entries:
    path = shader_dir / f'{e["stem"]}.metallib'
    res = subprocess.run(
        ["xcrun", "-sdk", "macosx", "metal-lipo", "-archs", str(path)],
        capture_output=True,
        text=True,
    )
    if res.returncode != 0:
        continue
    for tok in res.stdout.split():
        m = re.match(r"air64_v(\d+)$", tok)
        if m and int(m.group(1)) > 26:
            too_new.append(f"{e['stem']} ({tok})")
if too_new:
    print(
        f"error: bundled Vogel shaders target Metal AIR newer than macOS 14.0 (air64_v26): "
        f"{', '.join(too_new[:10])}",
        file=sys.stderr,
    )
    sys.exit(1)
PY
  fi
}

# Portrait mode's lenses and its list of depth models, with the models that come with the app: each one
# without a download address is taken, compiled, from the folder FOTUFILM_DEPTH_MODELS_DIR names.
# Without it the app lists them grayed out and offers the models a person downloads.
#   fotufilm_copy_portrait_resources <destination>
fotufilm_copy_portrait_resources() {
  local destination="$1" models="${FOTUFILM_DEPTH_MODELS_DIR:-}" file
  rm -rf "$destination"
  mkdir -p "$destination/lenses" "$destination/models"
  cp film-engine/lenses/*.json "$destination/lenses/"
  cp film-engine/depth-models.json licenses/DEPTH-ANYTHING-3-APACHE-2.0.txt "$destination/"
  while read -r file; do
    if [[ -n "$models" && -d "$models/$file" ]]; then
      ditto "$models/$file" "$destination/models/$file"
    elif [[ -n "$models" ]]; then
      echo "error: $file is not in FOTUFILM_DEPTH_MODELS_DIR" >&2
      return 1
    else
      echo "note: built without the depth model $file (set FOTUFILM_DEPTH_MODELS_DIR)" >&2
    fi
  done < <(python3 -c 'import json; print("\n".join(m["file"] for m in json.load(open("film-engine/depth-models.json"))["models"] if "download" not in m))')
}
