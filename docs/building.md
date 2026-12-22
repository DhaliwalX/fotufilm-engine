# Building Fotufilm from source

This guide covers building the Fotufilm engine, command-line tools, cross-platform desktop and mobile editor, NLE and photo host plug-ins, and browser editor.

## Repository layout

| Path | Component | Guide |
| --- | --- | --- |
| `Sources/FotufilmCore/`, `Sources/FotufilmHalide/` | Shared Swift + Halide film simulation engine and `fotufilm` CLI | Below |
| `film-engine/` | Standalone Slang GPU film simulation & scanning engine (Vogel — Metal, Vulkan & WebGPU) + `film-cli` & C99 ABI | [film-engine/README.md](../film-engine/README.md) |
| `flutter/` | Cross-platform darkroom UI for macOS, Linux, Android, and WebGPU browser | [flutter/README.md](../flutter/README.md) |
| `resolve/` | DaVinci Resolve OpenFX plug-in (macOS & Linux) | [resolve/README.md](../resolve/README.md) |
| `finalcut/` | Final Cut Pro & Motion FxPlug plug-in (macOS) | [finalcut/README.md](../finalcut/README.md) |
| `lightroom/` | Lightroom Classic plug-in (macOS) | [lightroom/README.md](../lightroom/README.md) |
| `web/` | Browser engine bridge and WebGPU runtime assets | Below & [docs/support.html](support.html) |

Default source builds include all 49 film profiles under [CC BY-SA 4.0](../licenses/FILM-PROFILES.txt) plus three synthetic test films, free to use without activation.

---

## Swift engine & CLI (macOS)

Install Xcode 26 or newer and Halide:

```sh
brew install halide
swift build
python3 tools/test-engine.py
```

If Halide is installed outside Homebrew's default prefix, set `HALIDE_ROOT` to its installation folder.

### Command-line usage

List the included films or develop an image directly:

```sh
swift run fotufilm --list-stocks
swift run fotufilm input.jpg output.jpg --stock gold200
```

### Testing & compiled kernel cache

- `python3 tools/test-engine.py` builds the release test bundle and runs every discovered test across up to eight persistent workers, verifying that each test runs once and writing worker logs and a timing report to `build/engine-tests`. Pass `--workers 2` on smaller machines.
- `swift test -c release --parallel` remains supported for running with SwiftPM's process scheduler.
- On macOS, Swift package builds reuse compiled Halide CPU and Metal kernels across processes (`.build/compiled-kernels` for the test runner; the macOS user cache directory for other clients). Cache keys cover engine binaries, Halide, compiler, SDK, target, and build settings; missing or invalid entries rebuild automatically and unavailable caches fall back to JIT compilation. Set `FOTUFILM_COMPILED_CACHE=0` to disable reuse, or delete `.build/compiled-kernels` to clear the test cache.
- The CI workflow runs engine and Flutter tests on every pull request and push to `main`; manual dispatches also verify desktop builds, plug-ins, AOT parity, and the browser build.

### Apple AOT kernels & Halide toolchain

Generate ahead-of-time Halide kernels locally:

```sh
FOTUFILM_AOT_NO_FETCH=1 tools/generate-halide-aot.sh device   # or simulator, macos, macos-intel
tools/verify-aot-parity.sh
```

Set `HALIDE_ROOT` to the compiler installation. Generated archives include licence notices and pass source, platform, and file-hash checks.

The compiler contract lives in `tools/aot-toolchain.json`; update it deliberately when upgrading the toolchain. To build Halide locally against that contract, install `cmake`, `ninja`, `llvm@22`, `lld@22`, and `flatbuffers` via Homebrew, point `LLVM_ROOT` and `LLD_ROOT` to those versioned formula prefixes, and run `tools/build-halide.sh`.

---

## Vogel GPU engine (`film-engine/`)

Vogel is a standalone GPU-native film simulation, film scanning, and optical printing engine written in Slang (compiled to Apple Metal `.metallib`, Vulkan SPIR-V and core-baseline WebGPU `.wgsl`) with a pure-C99 ABI (`FilmCAPI`) and standalone CLI (`film-cli`). It powers the browser and Android editors and the Vogel engine mode in Fotufilm Desktop and DaVinci Resolve.

Requires CMake 3.24+, a C++20 compiler, `flatc` (FlatBuffers), Python 3, and `slangc`:

```sh
cmake -S film-engine -B film-engine/build -DCMAKE_BUILD_TYPE=Release
cmake --build film-engine/build -j8
ctest --test-dir film-engine/build --output-on-failure
```

See [film-engine/README.md](../film-engine/README.md) for open-stock `.ffpack` compilation flags, verification suites, `film-cli` examples, and measured 4K GPU benchmarks.

---

## Desktop app, mobile & plug-ins

### macOS desktop app & bundled plug-ins

Targets Apple silicon on macOS 14 or newer (with Flutter 3.50+):

```sh
flutter/build.sh
```

The built app is written to `build/flutter-host/Fotufilm.app` and bundles the DaVinci Resolve and Lightroom Classic plug-ins. To also bundle the Final Cut Pro plug-in, install Apple's FxPlug SDK first.

Desktop, Resolve, and Final Cut rebuilds reuse compiled object caches after checking source/header contents, compiler, flags, and SDK dependencies (linking, bundle assembly, signing, audits, and tests still run). Set `FOTUFILM_BUILD_CACHE=0` to force a clean compile, or remove `build/engine/obj`, `build/resolve/obj-*`, and `build/finalcut/obj-*`.

To iterate on the Flutter UI alone once `build/engine` exists:

```sh
cd flutter
tool/prepare.sh
flutter build macos --release
```

### Linux, Android & individual plug-ins

- **Linux desktop (x86-64, CUDA & Vulkan, AppImage):** [flutter/README.md](../flutter/README.md#building-on-linux)
- **Android (arm64 APK / AAB, Vulkan):** [flutter/README.md](../flutter/README.md#building-for-android)
- **DaVinci Resolve (OpenFX, macOS & Linux):** [resolve/README.md](../resolve/README.md)
- **Final Cut Pro & Motion (FxPlug, macOS):** [finalcut/README.md](../finalcut/README.md)
- **Lightroom Classic (macOS):** [lightroom/README.md](../lightroom/README.md)

---

## Browser editor (Slang / Vogel WebGPU)

The browser editor compiles the Flutter darkroom UI to WebAssembly and executes the film and negative-scanning pipeline exclusively on the Slang/Vogel WebGPU engine (`film-engine/`).

Prerequisites: Emscripten (`EMSDK_ROOT` or `build/emsdk`), Python 3.10+, Node 22+, Flutter 3.50+, and the built Vogel WGSL shaders (`film-engine/build/shaders/wgsl`) and WASM module (`film-engine/build-wasm/vogel.wasm`).

```sh
(cd web && npm ci)
cd flutter
tool/build-web.sh --assets ../web/public
```

The deployable site is written to `flutter/build/web`. Set `FOTUFILM_BASE=/demo/` when building to host under a subpath such as [fotufilm.com/demo](https://fotufilm.com/demo/).

Browser capabilities and verification notes:
- Supports stills up to 120 megapixels via tiled rendering, plus video with camera log inputs, frame previews, trimming, audio, a worker-based software HEVC Main / Main10 decoder when native decoding cannot expose original pixels, and streamed 8-bit SDR MP4 (H.264) or WebM (VP9) export.
- Quality and arithmetic parity diagnostics live in [tools/webgpu-parity/README.md](../tools/webgpu-parity/README.md).
- Additional setup and troubleshooting notes live in [docs/support.html](support.html).

---

## Code generation & asset tracking

- **User-facing controls:** Declare controls once in `Sources/FotufilmEditModel/EditorControlCatalogue.swift`, then run `swift run fotufilm-controls` to regenerate bridge slots, plug-in IDs, the Motion template, web controls, and documentation tables (`--check` runs in CI).
- **Packed config & AOT variants:** Edit `Sources/FotufilmHalide/config-layout.json` and `Sources/FotufilmHalide/aot-variants.json`, then run `python3 tools/generate-config-layout.py` and `python3 tools/generate-aot-variants.py` (`--check` runs in CI).
- **Asset provenance:** `SOURCE_ASSETS.json` records the provenance and SHA-256 hash of bundled data, glyphs, and repository media. Record any new data or images there.
