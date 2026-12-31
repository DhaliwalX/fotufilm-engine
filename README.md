<div align="center">

# Fotufilm

**Physically modelled film simulation, optical printing, and negative scanning for photos and video.**

Open-source engine, cross-platform darkroom, browser editor, and plug-ins for DaVinci Resolve, Final Cut Pro, and Lightroom Classic.

<p>
  <a href="https://fotufilm.com/demo/"><strong>Try in Browser (WebGPU)</strong></a> ·
  <a href="https://github.com/DhaliwalX/fotufilm-engine/releases/latest/download/Fotufilm-macOS.pkg"><strong>Download for Mac</strong></a> ·
  <a href="https://github.com/DhaliwalX/fotufilm-engine/releases/download/v2.0-beta.4/Fotufilm-Windows-x86_64.zip"><strong>Windows (alpha)</strong></a> ·
  <a href="https://github.com/DhaliwalX/fotufilm-engine/releases/latest"><strong>Linux AppImage</strong></a> ·
  <a href="https://fotufilm.com/how-to-use.html">How to Use</a> ·
  <a href="https://fotufilm.com/documentation.html">Documentation</a>
</p>

<p>
  <a href="https://apps.apple.com/app/id6792911908">
    <img src="docs/assets/download-on-the-app-store.svg" alt="Download on the App Store" height="40" />
  </a>
</p>

<p>
  <img src="docs/assets/readme/hero-fuji.jpg" alt="Mount Fuji through a train window on 120 Ilford Delta 3200 Professional, two 6×6 frames wide, developed with a Wratten yellow filter and shown with the film's edge printing" width="100%" /><br />
  <sub><strong>Mount Fuji</strong> · Ilford Delta 3200 Professional with Wratten yellow filter, 120 film, two 6×6 frames wide</sub>
</p>

</div>

---

Fotufilm models the physical stages between scene light and a finished photograph: how an emulsion records light across 81 wavelengths, how dye or silver develops along measured characteristic curves, how grain and halation scale with physical film gauge, and how a negative prints onto optical paper, cinema release print film, or a calibrated scan.

The same physically modelled engine runs in real time on GPU across Metal, WebGPU, CUDA, and Vulkan — powering the desktop and mobile darkroom, the zero-install browser editor, and native video and photo plug-ins.

## Get Fotufilm

| Platform | What's included | Download |
| --- | --- | --- |
| **Browser (WebGPU)** | Full darkroom for stills (up to 120 MP), video, and scanned negatives — runs locally on your GPU | [fotufilm.com/demo](https://fotufilm.com/demo/) |
| **macOS** (Apple silicon, macOS 14+) | Fotufilm Desktop app plus DaVinci Resolve, Final Cut Pro, and Lightroom Classic plug-ins | [Fotufilm-macOS.pkg](https://github.com/DhaliwalX/fotufilm-engine/releases/latest/download/Fotufilm-macOS.pkg) |
| **Windows** (alpha; 64-bit Intel or AMD, Windows 10+, Vulkan 1.1) | Early version of Fotufilm Desktop for photos, from the 2.0 beta. No movies or plug-ins yet. Unzip it and open `fotufilm.exe`; it isn't signed, so Windows may show a warning | [Fotufilm-Windows-x86_64.zip](https://github.com/DhaliwalX/fotufilm-engine/releases/download/v2.0-beta.4/Fotufilm-Windows-x86_64.zip) |
| **Linux** (x86-64, CUDA & Vulkan) | Fotufilm Desktop AppImage plus DaVinci Resolve OpenFX plug-in (`--install-ofx-plugin`) | [GitHub Releases](https://github.com/DhaliwalX/fotufilm-engine/releases/latest) |
| **iPhone & iPad** (iOS / iPadOS 18+) | Live film viewfinder, RAW capture, photo and video darkroom | [App Store](https://apps.apple.com/app/id6792911908) |

All open-source releases include **54 film profiles** under [CC BY-SA 4.0](licenses/FILM-PROFILES.txt), free to use with no account or activation. To build from source (including the `fotufilm` CLI, Android APK/AAB, or standalone GPU library), see [docs/building.md](docs/building.md).

---

## Film simulation & optical printing

Every image below is developed from a camera RAW in Fotufilm with its physical grain model, without LUTs or retouching. The film borders are Fotufilm's too, drawn to the film's real dimensions with the edge lettering, frame numbers, and DX codes documented for each stock. To add one to a photo on a Mac, iPhone, or iPad, or in the browser, choose **Film Border** or **Film Border Positive** in the Print panel.

<table>
  <tr>
    <td width="50%" valign="top">
      <img src="docs/assets/readme/sim-vision500t-2383.jpg" alt="Night izakaya on a 35 mm frame of Kodak Vision3 500T, printed onto Kodak Vision 2383, with its film border" width="100%" /><br />
      <sub><strong>Kodak Vision3 500T → Kodak Vision 2383</strong> · Cinema tungsten negative printed onto release print film</sub>
    </td>
    <td width="50%" valign="top">
      <img src="docs/assets/readme/sim-velvia50.jpg" alt="Kyoto rooftops at sunset on a 35 mm frame of Fujichrome Velvia 50, with its film border" width="100%" /><br />
      <sub><strong>Fujichrome Velvia 50</strong> · Daylight colour reversal slide</sub>
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <img src="docs/assets/readme/sim-gold200.jpg" alt="Rainy Japanese alleyway on a 35 mm frame of Kodak Gold 200, with its film border" width="100%" /><br />
      <sub><strong>Kodak Gold 200</strong> · Daylight colour negative</sub>
    </td>
    <td width="50%" valign="top">
      <img src="docs/assets/readme/sim-trix400.jpg" alt="Stone statue against sky on a 35 mm frame of Kodak Tri-X 400, with its film border" width="100%" /><br />
      <sub><strong>Kodak Tri-X 400</strong> · Panchromatic black-and-white silver</sub>
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <img src="docs/assets/readme/sim-portra400-ektacolor.jpg" alt="Old Montreal stone storefront on a 35 mm frame of Kodak Portra 400 with a Wratten 81C warming filter, printed onto Kodak Ektacolor Edge, with its film border" width="100%" /><br />
      <sub><strong>Kodak Portra 400 + Wratten 81C → Kodak Ektacolor Edge</strong> · Spectral warming filter printed onto RA-4 colour paper</sub>
    </td>
    <td width="50%" valign="top">
      <img src="docs/assets/readme/sim-kodachrome64.jpg" alt="Place Jacques-Cartier in Montreal on a 35 mm frame of Kodak Kodachrome 64, with its film border" width="100%" /><br />
      <sub><strong>Kodak Kodachrome 64</strong> · Daylight colour reversal</sub>
    </td>
  </tr>
</table>

### The darkroom workspace

Choose a stock and physical gauge (`Super 8`, `16 mm`, `Super 35`, `35 mm`, `120`, `4×5`, `instax`), shape exposure, spectral lens filters (Wratten colour filters and optical diffusion), push/pull, bleach bypass, reciprocity, and expiry, then time the print with optical exposure, CC filtration, or cinema printer points while the histogram and optional tone curve update as you work.

<table>
  <tr>
    <td width="50%" valign="top">
      <img src="docs/assets/readme/app-darkroom-film.jpg" alt="Fotufilm Desktop developing a camera RAW on Velvia 50 in a 35 mm film border, with the histogram and film format controls" width="100%" /><br />
      <sub><strong>Film &amp; Lab</strong> · Histogram, 54 stocks, film formats, push, expiry, grain, and glow</sub>
    </td>
    <td width="50%" valign="top">
      <img src="docs/assets/readme/app-darkroom-print.jpg" alt="Fotufilm Desktop Print panel timing Vision3 500T onto Kodak Vision 2383 in a 35 mm film border" width="100%" /><br />
      <sub><strong>Optical print timing</strong> · Print exposure, Balance on Grey, CC filtration, and highlight/shadow print control</sub>
    </td>
  </tr>
</table>

---

## Scanned negative conversion

Fotufilm converts camera-scanned colour and monochrome negatives through the same physical dye and print model used for simulation. Sample the clear film border (or let Fotufilm estimate it), set the light source and density range, refine with a monotone cubic tone curve, or measure an entire roll for consistent colour balance across frames — including live tethered camera capture for scanning rolls directly into the darkroom. See the [scanned negatives guide](docs/scanned-negatives.md) for input requirements and workflow details.

Below are three 35 mm camera-scanned negatives converted in Fotufilm alongside commercial Noritsu lab scans of the exact same physical film frames:

<table>
  <thead>
    <tr>
      <th width="33.3%">Camera Scan (Raw Negative)</th>
      <th width="33.3%">Fotufilm Conversion</th>
      <th width="33.3%">Commercial Noritsu Lab Scan</th>
    </tr>
  </thead>
  <tbody>
    <tr>
      <td><img src="docs/assets/readme/scan-kamo-raw.jpg" alt="Raw camera scan of Fujifilm 400 negative along Kamo River in Kyoto" width="100%" /></td>
      <td><img src="docs/assets/readme/scan-kamo-fotufilm.jpg" alt="Fotufilm conversion of Fujifilm 400 negative along Kamo River in Kyoto" width="100%" /></td>
      <td><img src="docs/assets/readme/scan-kamo-noritsu.jpg" alt="Commercial Noritsu lab scan of the same Fujifilm 400 Kamo River frame" width="100%" /></td>
    </tr>
    <tr>
      <td colspan="3"><sub><strong>Kyoto · Kamo River</strong> (Fujifilm 400) — Fotufilm preserves the golden sunset sky gradient and twilight bridge reflections where the lab scan clips to flat white.</sub></td>
    </tr>
    <tr>
      <td><img src="docs/assets/readme/scan-dotonbori-raw.jpg" alt="Raw camera scan of Kodak Portra 400 negative over Dotonbori Canal in Osaka" width="100%" /></td>
      <td><img src="docs/assets/readme/scan-dotonbori-fotufilm.jpg" alt="Fotufilm conversion of Kodak Portra 400 negative over Dotonbori Canal in Osaka" width="100%" /></td>
      <td><img src="docs/assets/readme/scan-dotonbori-noritsu.jpg" alt="Commercial Noritsu lab scan of the same Kodak Portra 400 Dotonbori frame" width="100%" /></td>
    </tr>
    <tr>
      <td colspan="3"><sub><strong>Osaka · Dotonbori Canal</strong> (Kodak Portra 400) — Neutral daylight whites, open canal walkway shadows, and faithful colour separation.</sub></td>
    </tr>
    <tr>
      <td><img src="docs/assets/readme/scan-miyajima-raw.jpg" alt="Raw camera scan of Fujifilm 400 negative of a Miyajima hillside lane" width="100%" /></td>
      <td><img src="docs/assets/readme/scan-miyajima-fotufilm.jpg" alt="Fotufilm conversion of Fujifilm 400 negative of a Miyajima hillside lane" width="100%" /></td>
      <td><img src="docs/assets/readme/scan-miyajima-noritsu.jpg" alt="Commercial Noritsu lab scan of the same Fujifilm 400 Miyajima frame" width="100%" /></td>
    </tr>
    <tr>
      <td colspan="3"><sub><strong>Miyajima · Hillside Lane</strong> (Fujifilm 400) — Warm sunlit facade and deep shadowed lane without crushed blacks or cyan highlight cast.</sub></td>
    </tr>
  </tbody>
</table>

<p align="center">
  <img src="docs/assets/readme/app-darkroom-negative.jpg" alt="Fotufilm Desktop negative conversion workspace showing clear film base estimation, density window histogram, and roll balance tabs" width="100%" /><br />
  <sub><strong>Negative darkroom</strong> · Automatic clear-film base estimation, live net-density window, and whole-roll colour balance</sub>
</p>

---

## Plug-ins for video & photography hosts

Fotufilm integrates directly into professional grading and photo catalogues using the exact same spectral engine and stock library:

- **DaVinci Resolve (OpenFX, macOS & Linux):** Host-aware OFX 1.5 colour management (`Rec.709`, `sRGB`, `DaVinci Wide Gamut / Intermediate`, `ACEScct`, `ACEScg`, linear spaces) plus direct camera log inputs (`Apple Log` / `Log 2`, `Sony S-Log2/3`, `Fujifilm F-Log/2/2C`, `Panasonic V-Log`, `DJI D-Log/2`, `Nikon N-Log`, `HLG`). Supports full pipeline, split `Negative Only` / `Print Only` / `Texture Only` nodes, and uninverted **10-bit Cineon Log** for downstream print LUTs. See [resolve/README.md](resolve/README.md).
- **Final Cut Pro & Motion (FxPlug, macOS):** Linear-light timeline integration with shared colour management, pipeline stages, and custom stock pack support. See [finalcut/README.md](finalcut/README.md).
- **Lightroom Classic (macOS):** Interactive Fotufilm darkroom panel inside Lightroom, round-trip editing for stills and scanned negatives, batch `.fotufilmlook` preset application, and an Export post-process action preserving full camera RAW highlights or Lightroom adjustments. See [lightroom/README.md](lightroom/README.md).

---

## How the film model works

The engine follows the physical stages between scene light and a finished image:

```mermaid
flowchart LR
    A[Scene light] --> B[Film exposure]
    B --> C[Development & grain]
    C --> D[Print, scan, or direct view]
    D --> E[Output image]
```

1. **Prepare the light.** Camera RAW, log video, and wide-gamut images are decoded into scene-linear Rec.2020 so radiance above diffuse white reaches the film shoulder intact. Exposure, white balance, and spectral lens filters act here before the film responds.
2. **Expose the film.** A spectral model evaluates each emulsion layer's sensitivity across 81 wavelengths (`380–780 nm` in `5 nm` steps). Per-layer emulsion diffusion shapes MTF, while halation models wavelength-dependent reflection off the film base around bright light sources.
3. **Develop the image.** Measured characteristic (H&D) curves map log exposure to optical density per layer, including DIR inter-layer colour inhibition, adjacency edge contrast, push/pull development, retained-silver bleach bypass, reciprocity failure, and film aging where supported by the stock.
4. **Form the grain.** Granularity and clump structure are modelled in physical film dimensions (micrometres) and scaled to the chosen film gauge and output resolution, staying consistent between zoomed previews, proxies, and full-resolution exports.
5. **View or print the result.** Light passes through the developed dyes onto a digitised optical paper, cinema release print film, reversal transparency, or calibrated digital/minilab scan before returning to the display or timeline colour space.

### Model limits

Fotufilm combines published manufacturer measurements with physical and statistical approximations. Three-channel RGB inputs cannot uniquely recover an original scene spectrum, clipped highlights cannot supply missing exposure, digitised datasheet curves extrapolate beyond their published ranges, and grain models describe aggregate emulsion texture rather than individual silver halide crystals.

---

## Included films & print media

### Film profiles

Default builds include **54 film profiles** across colour negative, cinema negative, colour reversal (slide), black-and-white silver, and instant stocks in [`Sources/FotufilmCore/Stocks/`](Sources/FotufilmCore/Stocks/) under [CC BY-SA 4.0](licenses/FILM-PROFILES.txt), plus three synthetic reference stocks for testing. Thirty-three profiles carry smooth sampled characteristic curves traced directly from published datasheets. Rendering photographs or videos with these profiles places no licence or attribution requirement on your output.

### Print media & output modes

Ten negative-to-positive physical print media are digitised from manufacturers' published datasheets on the engine's 81-band spectral grid, joined by two positive-to-positive reversal papers and four digital/scan output paths:

| Output medium | Type | Source / notes |
| --- | --- | --- |
| **Kodak Ektacolor Edge** | RA-4 reflection paper | Kodak E-7020 (April 2019) |
| **Kodak Professional Endura Premier** | RA-4 reflection paper | Kodak E-4070 (March 2013) |
| **Fujicolor Crystal Archive Type CA** | RA-4 reflection paper | Fujifilm AF3-0250U2 (November 2018) |
| **Kodak Vision 2383** | Cinema release print | Kodak H-1-2383 (March 2022) |
| **Kodak Vision Premier 2393** | Cinema release print | Kodak 2393 curve sheets |
| **Fujifilm ETERNA-CP 3513DI** | Cinema release print | Fujifilm ETERNA-CP 3513DI brochure |
| **Fujifilm ETERNA-CP 3521XD** | Cinema release print | Fujifilm KB-0707E (November 2007), curves; 3513DI spectra |
| **Kodak EXR 5386** | Cinema release print | Kodak H-1-5386 (February 1999) |
| **Agfa CP30** | Cinema release print | Agfa CP30 Technical Data (October 2011) |
| **Kodak 2302** | Black-and-white cinema print, for black-and-white negatives | Kodak H-1-2302 (August 2022) |
| **Ilfochrome Classic CPS.1K / CLM.1K** *(Cibachrome)* | Reversal print paper | Ilford TDS 307US (August 2003), tone specs; provisional colour receiver |
| **Digital Reference** (`Reference Exposure` / `Graded Print` / `Auto Levels`) | Idealized screen conversion | Configurable paper grade, screen exposure, and CMY balance |
| **Lab Scan** & **Telecine** | Minilab / broadcast inversion | Editable positive (16-bit Display P3 TIFF default) or finished Rec.709 |
| **Cineon Log** | Uninverted density scan | SMPTE RP 180 printing density (10-bit DPX or unconverted Resolve output) |

See [docs/print-stocks.md](docs/print-stocks.md) for LAD aims, projection white adaptation, printer-point scaling, and calibration caveats.

---

## Documentation, building & licensing

### User guides
- [How to use Fotufilm](https://fotufilm.com/how-to-use.html) — Visual walkthrough for desktop, browser, mobile, and plug-ins
- [Documentation & control reference](https://fotufilm.com/documentation.html) — Complete guide to every darkroom control and export option
- [Scanned negatives guide](docs/scanned-negatives.md) — Input requirements, border sampling, roll balance, and limits
- [DaVinci Resolve](resolve/README.md) · [Final Cut Pro](finalcut/README.md) · [Lightroom Classic](lightroom/README.md)

### Developers & engine internals
- [Building from source](docs/building.md) — Swift/Halide engine, CLI, Apple AOT kernels, Vogel GPU engine, desktop, Android, and WebGPU browser builds
- [Vogel standalone GPU engine](film-engine/README.md) — Slang Metal/Vulkan/WebGPU architecture, `film-cli`, C99 ABI, and 4K benchmarks
- [Cross-platform editor architecture](flutter/README.md) — Flutter darkroom UI for macOS, Linux, Android, and Web
- [Film grain model](docs/film-grain.md) · [Print stocks & calibration](docs/print-stocks.md) · [Renderer integration](docs/rendering-integration.md)
- Key source entry points: [Pipeline.swift](Sources/FotufilmCore/Pipeline.swift), [SpectralModel.swift](Sources/FotufilmCore/SpectralModel.swift), [FilmStock.swift](Sources/FotufilmCore/FilmStock.swift)

### Licensing
The engine, CLI, desktop and mobile editor, and plug-ins are licensed under [Apache-2.0](LICENSE). The 54 bundled film profiles and editor glyphs carry [CC BY-SA 4.0](LICENSING.md) terms (which do not apply to rendered photos or videos). See [LICENSING.md](LICENSING.md) and [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) for full details.
