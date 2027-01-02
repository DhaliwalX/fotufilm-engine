# Vogel — Modular Film Simulation & Scanning Engine (`film-engine`)

Vogel is a standalone GPU-native modular film simulation, film scanning, and optical printing engine written in the Slang shading language and built around one core physical invariant:

> **`FilmSimulator` and `FilmScanner` emit the exact same canonical transmissive `DevelopedFilm` intermediate (`RGBA16Uint` exact-zero density `[-0.34, 4.76] D` for color, `R32Float` for monochrome silver), feeding producer-agnostic optical and digital output mediums with independent medium-native controls.**

```
SceneLinear Rec.2020 ─▶ [FilmLens] ─▶ FilmSimulator (KnownCalibrated)  ──┐
                                                                         ├──▶ DevelopedFilm ──▶ TransmissionPrint (Vision 2383 / Intermediates)
Physical Linear Scan ───────────────▶ FilmScanner (UnknownUncalibrated) ─┘                  ├──▶ ReflectionPaper (RA-4 / Split-Grade VC B&W)
                                                                                            ├──▶ DigitalOutput (SDR / HDR)
                                                                                            └──▶ DirectView (Light-table / Slide)
                                                                                                      │
                                                                                                      ▼
                                                                                     OutputGrade ─▶ [OutputEffects] ─▶ FilmDisplay ─▶ [FilmFinishing]
```

## Architecture Highlights

- **Single-Source Slang GPU (zero CPU rendering backend):** Every compute, vertex, and fragment shader compiles cleanly via `slangc` to Apple Metal (`.metallib`), Vulkan (SPIR-V 1.3) and core-baseline WebGPU (`.wgsl`, `requiredFeatures: []`) with build-time canonical binding verification (`buffers -> textures -> samplers`). Native C++ `IGpuDevice` execution is implemented for Apple Metal, while WGSL modules are verified against WebGPU Core Baseline (`slang_wgsl_core_baseline`); a C++ `IGpuDevice` WebGPU/Vulkan host backend is deferred to a future platform milestone.
- **Zero-Copy `.ffpack` FlatBuffers Asset Packs (`FilmAssets`):** 81-band (`380–780 nm`, `5 nm`) spectral curves, ISO 5-3 Status M / Status A / Visual Diffuse base-aware dye unmixing (`< 1e-8 D` round-trip), multi-component VC B&W papers, and strict value-level mount verification.
- **Exact Pointwise Physics Oracle (`FilmTestOracle`):** Test-only scalar FP64 81-band oracle validating GPU LUTs (`0.027 dE00` mean on Vision 2383, `0.030 dE00` mean on RA-4) and analytical invariants.
- **Dual-Scale Spatial Execution, Physical Micro-Emulsion Grain & Preview/Export Parity (`FilmGraph`):** Bounded global halation pyramid (`<= 1024 px`), aproned `<= 1536²` tiles (`0`-code seam invariance), neutral-axis-preserving QDI-Hill DIR, first-principles GPU physical micro-emulsion grain (35-class crystal speed ladder, Jarvis 2D FFT chromogenic dye clouds, shared-coat 3-lobe filamentary Boolean silver with 4-bank anti-tiling, curved incommensurate dual-strata Voronoi tiling, Coolscan/Frontier optical PSF via `--grain-softness`, chromatic independence via `--grain-colour`, and exact post-aperture `48 µm` circular RMS calibration), and Cholesky 6-point 3D Gauss-Hermite sub-pixel grain variance correction.
- **Typed Runtime Sessions (`FilmSession`):**
  - `StillSession`: Canonical full-frame proxy (`<= 1024 px`) `FilmStats` shared identically across previews, zoomed ROIs, and 1:1 exports (`0.000000 EV` timing drift).
  - `RollSession`: Pass-1 cross-frame `RollCalibration` (median border, stray light, roll-median `FilmStats`) + Pass-2 roll-consistent printing without per-frame exposure pumping.
  - `StreamSession`: Pre-allocated GPU ring buffers with **zero steady-state GPU texture or pool allocations**, temporal EMA `FilmStats`, and deterministic monotonic `frame_seed`.
- **Companion Modules & Flat C99 ABI:** Pre-gate `FilmLens` (81-band Wratten filters, energy-conserving Pro-Mist bloom, `cos⁴` vignette, veiling glare), post-display `FilmFinishing` (Glossy/Lustre/MatteRag scatter + easel borders), and pure-C99 `FilmCAPI` (`include/film/capi/film_capi.h`) with zero-copy external GPU texture interop.

## Building & Testing

Requires CMake 3.24+, a C++20 compiler, `flatc` (FlatBuffers), Python 3, and `slangc` (for GPU targets; Phase 0 foundation tests run hermetically even without `slangc` or external stock profiles).

```bash
cmake -S film-engine -B film-engine/build -DCMAKE_BUILD_TYPE=Release
cmake --build film-engine/build -j8
ctest --test-dir film-engine/build --output-on-failure
```

To compile with open stock JSON profiles instead of the built-in `--synthetic` test pack:

```bash
cmake -S film-engine -B film-engine/build \
  -DFILM_OPEN_STOCKS_DIR=/path/to/open/stocks \
  -DFILM_V2383_SWIFT=/path/to/Vision2383PrintSpectra.swift
```

### Vulkan

Off Apple platforms the engine runs on Vulkan 1.1 (`src/compute/vulkan_backend.cpp`). The build needs the
Vulkan headers and `slangc`; the driver is loaded at run time, so nothing links against it.

```bash
cmake -S film-engine -B film-engine/build -DCMAKE_BUILD_TYPE=Release \
  -DFILM_VULKAN_INCLUDE_DIR=/path/to/Vulkan-Headers/include
```

On a Mac, `-DFILM_ENABLE_VULKAN=ON` builds it beside Metal, to compare the two on one GPU through MoltenVK.
Every GPU suite is then registered twice, the Vulkan run as `vulkan_<suite>`.

A device needs 256-invocation workgroups, 16 KB of shared memory and 8192 px textures; no optional feature
is asked for. `ff_context_create` fails with the reason on a machine without one. For development:

| Variable | Effect |
| --- | --- |
| `FILM_VULKAN_LIBRARY` | Loads this driver or loader instead of the system's |
| `FILM_VULKAN_DEVICE` | Picks the GPU whose name contains this text |
| `FILM_VULKAN_ALLOW_SOFTWARE=1` | Accepts a software renderer such as Mesa's llvmpipe, which is refused otherwise |
| `FILM_VULKAN_VALIDATION=1` | Turns on Khronos validation, including its search for missing barriers, and reports what it finds |

### Verification Suites (`ctest`)

1. `phase0_foundation` — Exact-zero `RGBA16Uint` encoding, NaN/Inf guards, 19 malformed/corrupt `.ffpack` rejections, ISO 5-3 Status M/A/Visual base-aware unmixing, neutral-preserving DIR, bleach-bypass silver, VC B&W split-grade + Callier, and shipping golden parity checks.
2. `phase1a_metal_gpu` — Zero-miss `MTLBinaryArchive` reload, GPU vs FP64 Oracle DirectView parity, `DevelopedFilm` cache hits across SDR/HDR/OutputGrade/OutputEffects, `4 × 256²` vs `512²` full-spatial bit-exact tile seams, and multi-pitch `48 µm` grain RMS monotonicity.
3. `phase2_print_and_scanner` — GPU threadgroup-privatized `FilmStats`, `OutputSolvers` (`KnownCalibrated` vs `UnknownUncalibrated`, `solvePickNeutral`, `transferIntent`), Vision 2383 Fast/Spatial/Multi-Gen/Cholesky-GH, RA-4 & 2-pass Split-Grade VC B&W, and 3-tier `FilmScanner` across 6 lamp×sensor combinations piping directly into Vision 2383 & VC B&W paper.
4. `phase3_sessions_and_capi` — `FilmLens`, `FilmFinishing`, `StillSession` full-vs-ROI proxy invariance, `RollSession` 5-frame calibration consistency, `StreamSession` 120-frame zero-alloc soak test, and strict pure-C99 (`-std=c99 -Werror`) `FilmCAPI` lifecycle.
5. `phase4_emulsion_grain` — Multi-pitch `48 µm` circular RMS calibration (`< 3%`) across Color Negative, B&W Silver, and Reversal, density-granularity laws $\sigma(D)$, B&W 3-lobe clump autocorrelation & shadow/highlight polarity flip, `1024²` anti-repetition & raw RGB independence, 4× cross-resolution correlation, push/pull tank shift, `0.000000` MonoSilver tiled seams, and `FilmCAPI` `grain_softness` / `grain_colour_scale` controls.
6. `light_leak` — Light-leak exposure stage against the Swift CPU reference (`tests/light_leak_reference.txt`), regions vs whole frame through the C API, and no-leak identity.
7. `slang_wgsl_core_baseline` — Verifies all Slang shaders compile cleanly to both Apple Metal `.metallib` and WebGPU Core Baseline `.wgsl` (`requiredFeatures: []`).
8. `runtime_stocks` (when the open stock profiles are present) — every stock JSON registered at run time matches the pack-built stock field for field, renders identically on screen, digital, print-film and paper media, films made in an app's editor (`tests/fixtures/custom_stocks`) render sensibly, and bad documents and replaced or removed stocks fail cleanly.
9. `stream_realtime_tables` (Metal, when the open stock profiles are present) — the live camera's table-driven stream (`ff_stream_desc_t::realtime`) against the exact stream, setting by setting, at 4K and 1080p.

## Standalone GPU CLI (`film-cli`)

```bash
# List mounted assets
./film-engine/build/film-cli --pack film-engine/build/test_open_pack.ffpack \
  --shaders film-engine/build/shaders/metal --list-assets

# Render a 4K ColorChecker through Vision3 500T -> Vision 2383 with Wratten 85B & Lustre easel border
./film-engine/build/film-cli --pack film-engine/build/test_open_pack.ffpack \
  --shaders film-engine/build/shaders/metal \
  --chart colorchecker --width 3840 --height 2160 \
  --stock vision500t --medium print --print vision2383 \
  --filter 85b --surface lustre --border 0.04 --output out.ppm

# Render a film stock that is not in the pack, from its stock JSON document
./film-engine/build/film-cli --pack film-engine/build/test_open_pack.ffpack \
  --shaders film-engine/build/shaders/metal \
  --stock-json my-film.json --medium print --print vision2383 --output out.ppm

# Run 4K StillSession + zero-alloc StreamSession GPU benchmark
./film-engine/build/film-cli --pack film-engine/build/test_open_pack.ffpack \
  --shaders film-engine/build/shaders/metal \
  --mode bench --width 3840 --height 2160 --stock vision500t --medium print --print vision2383
```

### Run-time film stocks

`--stock-json <file>` registers a film stock from a stock JSON document (the format of
`Sources/FotufilmCore/Stocks/*.json`, and what a film made in an app encodes to) before rendering,
and selects it unless `--stock` names another. Repeat it to register several; follow one with
`--stock-json-id <id>` to register it under a different id. Fields the engine does not model are
listed as warnings. Applications do the same through `ff_pack_add_stock_json`,
`ff_pack_replace_stock_json` and `ff_pack_remove_stock` (see `film_capi.h`); registering a stock
takes about a millisecond.

### Light leaks

A light leak is light that reaches the film without passing through the lens: a gap in the camera back, a
gap in front of the film, or the lips of a 135 cassette. The engine adds it to each layer's exposure after
the lens and before halation, MTF, DIR and development, so the film's own curves decide how it looks. The
Swift model resolves a leak for a stock, a scene light and a frame (`LightLeak.vogelBlock` in FotufilmCore)
into `ff_light_leak_t`; point `ff_graph_desc_t::light_leak` (or `ff_stream_desc_t::light_leak`) at it.
Leave it `NULL` and nothing changes. An input that is only part of the frame (a zoomed-in view) gives its
place on the frame in the block's `window`. `film-cli` reads the same block from a text file of its values:

```bash
./film-engine/build/film-cli --pack film-engine/build/test_open_pack.ffpack \
  --shaders film-engine/build/shaders/metal --stock portra400 --medium direct \
  --leak leak.txt --leak-scale 2 --output leaked.ppm
```

### Portrait mode

`film/capi/film_portrait.h` takes a photograph again through another lens, before any film sees the light:
rays go from every pixel through the surfaces of the lens (a JSON prescription in `lenses/`) into the
photograph split into two layers by its depth, so a near subject keeps its outline while the background
spreads behind it. Aperture blades, vignetting, colour fringes, spherical aberration and reflections between
the glasses come out of the tracing. Add a lens by adding a file.

The engine has no depth model of its own. `ff_portrait_depth_input` makes the picture a model is shown and
`ff_portrait_inverse_depth` takes its answer: distance for a focal length of one picture width. The desktop
app lists its models in `depth-models.json`, the preferred first. One with an address is downloaded when a
person asks for it; one without is built into the app from the folder `FOTUFILM_DEPTH_MODELS_DIR` names, and
without that folder it is listed and cannot be picked. A new version of a model replaces its file.

### Live Camera Streams (Metal)

Set `ff_stream_desc_t::realtime` before `ff_stream_prepare` and the stream reads the film from small tables that
are rebuilt only when a setting changes: exposure by camera colour, film curves with couplers and grain, and the
output medium. What is left per pixel is the blurs and the grain. The picture stays within a step or two of 255
of the exact one, a little more in the most saturated corners of a print; grain falls on other crystals at the
same strength. It is off by default, so stills, exports and plug-ins are untouched.

`tools/stream_bench` times it as a camera drives it, on a Mac or an iPhone or iPad (`tools/stream_bench/build.sh`).

### Measured Apple M4 Pro 4K (`3840×2160`, All Spatial Stages + Physical Emulsion Grain Active)

| Workload | GPU Time | Throughput | Steady-State Allocs |
| :--- | :--- | :--- | :--- |
| Color `StillSession` cached re-print (500T → 2383) | `1.42 ms` | `706 fps` | `0 B` |
| Color `StreamSession` full spatial (500T → 2383, MTF + Halo + DIR + Emulsion Grain + Stats) | `14.29 ms` | `70.0 fps` | `0 B` (`0` pool) |
| Color `StreamSession` full spatial (Portra 400 → RA-4, MTF + Halo + DIR + Emulsion Grain + Stats) | `12.06 ms` | `82.9 fps` | `0 B` (`0` pool) |
| B&W `StillSession` cached re-print (HP5+ → Digital) | `0.67 ms` | `1,483 fps` | `0 B` |
| B&W `StreamSession` full spatial (HP5+ → Digital, 4-Bank 3-Lobe Boolean Silver) | `6.91 ms` | `144.8 fps` | `0 B` (`0` pool) |
