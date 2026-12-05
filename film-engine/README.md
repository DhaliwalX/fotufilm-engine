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

- **Single-Source Slang GPU (`33` shaders, zero CPU rendering backend):** Every compute, vertex, and fragment shader compiles cleanly via `slangc` to Apple Metal (`.metallib`) and core-baseline WebGPU (`.wgsl`, `requiredFeatures: []`) with build-time canonical binding verification (`buffers -> textures -> samplers`). Native C++ `IGpuDevice` execution is implemented for Apple Metal, while all `33` WGSL modules and `53` render/compute pipelines are verified live in headless Chrome WebGPU (`tests/verify_phase1a_webgpu.mjs`); a C++ `IGpuDevice` WebGPU/Vulkan host backend is deferred to a future platform milestone.
- **Zero-Copy `.ffpack` FlatBuffers Asset Packs (`FilmAssets`):** 81-band (`380–780 nm`, `5 nm`) spectral curves, ISO 5-3 Status M / Status A / Visual Diffuse base-aware dye unmixing (`< 1e-8 D` round-trip), multi-component VC B&W papers, and strict value-level mount verification.
- **Exact Pointwise Physics Oracle (`FilmTestOracle`):** Test-only scalar FP64 81-band oracle validating GPU LUTs (`0.027 dE00` mean on Vision 2383, `0.030 dE00` mean on RA-4) and analytical invariants.
- **Dual-Scale Spatial Execution & Preview/Export Parity (`FilmGraph`):** Bounded global halation pyramid (`<= 1024 px`), aproned `<= 1536²` tiles (`0`-code seam invariance), neutral-axis-preserving QDI-Hill DIR, monotonic pixel-box-convolved clump + mottle grain (`48 µm` circular aperture RMS), and Cholesky 6-point 3D Gauss-Hermite sub-pixel grain variance correction.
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

### Verification Suites (`ctest`)

1. `phase0_foundation` — Exact-zero `RGBA16Uint` encoding, NaN/Inf guards, 19 malformed/corrupt `.ffpack` rejections, ISO 5-3 Status M/A/Visual base-aware unmixing, neutral-preserving DIR, bleach-bypass silver, VC B&W split-grade + Callier, and shipping golden parity checks.
2. `phase1a_metal_gpu` — Zero-miss `MTLBinaryArchive` reload, GPU vs FP64 Oracle DirectView parity, `DevelopedFilm` cache hits across SDR/HDR/OutputGrade/OutputEffects, `4 × 256²` vs `512²` full-spatial bit-exact tile seams, and multi-pitch `48 µm` grain RMS monotonicity.
3. `phase2_print_and_scanner` — GPU threadgroup-privatized `FilmStats`, `OutputSolvers` (`KnownCalibrated` vs `UnknownUncalibrated`, `solvePickNeutral`, `transferIntent`), Vision 2383 Fast/Spatial/Multi-Gen/Cholesky-GH, RA-4 & 2-pass Split-Grade VC B&W, and 3-tier `FilmScanner` across 6 lamp×sensor combinations piping directly into Vision 2383 & VC B&W paper.
4. `phase3_sessions_and_capi` — `FilmLens`, `FilmFinishing`, `StillSession` full-vs-ROI proxy invariance, `RollSession` 5-frame calibration consistency, `StreamSession` 120-frame zero-alloc soak test, and strict pure-C99 (`-std=c99 -Werror`) `FilmCAPI` lifecycle.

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

# Run 4K StillSession + zero-alloc StreamSession GPU benchmark
./film-engine/build/film-cli --pack film-engine/build/test_open_pack.ffpack \
  --shaders film-engine/build/shaders/metal \
  --mode bench --width 3840 --height 2160 --stock vision500t --medium print --print vision2383
```

### Measured Apple M4 Pro 4K (`3840×2160`, All Spatial Stages Active)

| Workload | GPU Time | Throughput | Steady-State Allocs |
| :--- | :--- | :--- | :--- |
| Color `StillSession` cached re-print (500T → 2383) | `2.06 ms` | `485 fps` | `0 B` |
| Color `StreamSession` full spatial (MTF + Halo + DIR + Grain + Stats) | `13.85 ms` | `72.2 fps` | `0 B` (`0` pool) |
| B&W `StillSession` cached re-print (HP5+ → Digital) | `0.45 ms` | `2,246 fps` | `0 B` |
| B&W `StreamSession` full spatial (MTF + Halo + Grain + Stats) | `5.25 ms` | `190.5 fps` | `0 B` (`0` pool) |
