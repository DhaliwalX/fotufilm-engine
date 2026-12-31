# Print stocks

A print stock is the physical material developed film is printed onto: a colour paper, a
release print film or a positive paper. This page explains how print stocks are modelled and
how to add one.

## Model

| Type | Role |
| --- | --- |
| `PrintPaper` | The output a user chooses. Its raw value is the CLI and preset ID, and hosts persist its case order. It also covers outputs with no print material: Lab Scan, Telecine, Cineon Log, Digital Reference and Negative. Cineon Log (`deliversCodeValues`) delivers printing density as Cineon code values (`CineonLog`), set up so the stock's normally exposed grey reads 445 in every record; hosts pass those out unconverted and write them to DPX with `CineonDPX`. |
| `PrintStock` | One physical material, described in `PrintStockCatalogue.swift`: name, menu detail, process, three characteristic curves, spectra and, for colour release print film, its setup aims. |
| `PrintStock.Process` | The material's family. It decides how the print is exposed, viewed and timed, and which films and gauges can use it. |
| `PrintStock.Spectra` | Dye, layer-sensitivity and paper-base reflectance spectra (`baseReflectance`) on the engine's 380–780 nm, 5 nm grid, derived from datasheet values by the family's rules. |
| `PrintSurface` | The viewing finish of a reflection sheet (`clean`, `glossy`, `lustre`, `matte`). `clean` preserves the 0/45° densitometric reference read (unit base white, zero glare); physical finishes apply `baseReflectance` and diffuse air–gelatin first-surface scatter (`surfaceReflectance`), bounding reflection black density (`D_max`). |

`PrintPaper.route` is the only place a case is tied to its material. Everything else reads the
stock or its process instead of switching on the case.

### Processes

| Process | Examples | Rules it implies |
| --- | --- | --- |
| `photoPaper` | Ektacolor Edge, Endura Premier, Crystal Archive | Negative film on still gauges. Reflection viewing under D50, with a visual setup trim solved under that lamp. Print borders. 0.004 mm printing blur. Layer sensitivities normalized per layer. |
| `releasePrintFilm` | Vision 2383, Vision 2393, ETERNA-CP | Negative film on motion-picture gauges. Projected under xenon and timed to gross Status A LAD aims through the additive printer; a colour negative's print is viewed adapted to that LAD grey. No borders. 0.003 mm printing blur. Inter-layer sensitivity scale kept. |
| `silverPrintFilm` | Kodak 2302 | Black-and-white negative film on motion-picture gauges. One silver record, neutral by construction, projected under xenon and viewed adapted to the lamp. Its sheets publish no LAD aim, so mid-grey sits 1.0 above clear film under equal printer beams. No borders. 0.003 mm printing blur. |
| `positivePaper` | Ilfochrome Classic CPS.1K and CLM.1K | Reversal film. Reflection viewing; more exposure gives a lighter print. Borders at maximum density. |

Choose the process that matches how the material is really used. If a new material does not
fit any of them, add a process instead of special-casing one stock.

## Adding a print stock

1. **Digitise the datasheet** into its own data file in `Sources/FotufilmCore`, such as
   `ExamplePaperSpectra.swift`. It holds an enum with the dye density, layer sensitivity and
   characteristic curves on the 380–780 nm grid at 5 nm steps. Document the source publication,
   its date and every approximation in its doc comments. Use only published manufacturer data
   in this repository. Data files written by an extractor are regenerated whole, so never add
   hand-written code to them.
2. **Describe the stock in `PrintStockCatalogue.swift`:**

   ```swift
   /// Maker's product name and publication, measured.
   static let examplePaper = PrintStock(
       name: "Maker Product Name",
       detail: "One sentence on how the print looks.",
       process: .photoPaper,
       curves: [ExamplePaperSpectra.redCurve, ExamplePaperSpectra.greenCurve,
                ExamplePaperSpectra.blueCurve],
       spectra: Spectra(dyeDensity: ExamplePaperSpectra.dyeDensity,
                        neutralAmounts: ExamplePaperSpectra.neutralAmounts,
                        layerSensitivity: ExamplePaperSpectra.layerSensitivity,
                        process: .photoPaper,
                        baseReflectance: ExamplePaperSpectra.baseReflectance))
   ```

   - Pass `neutralAmounts` when the sheet plots each dye at its own peak. Pass nil when the
     sheet draws the dyes at the amounts that already form a neutral, as cine print sheets do.
   - Reflection stocks (`photoPaper`, `positivePaper`) may pass `baseReflectance` on the 81-band
     grid (or omit it to use the process family's default resin-coated paper base); `PrintSurface`
     evaluates `baseReflectance` and diffuse surface glare when a physical finish (`glossy`,
     `lustre`, `matte`) is chosen, while `clean` keeps unit base white and zero glare.
   - Colour release print film also needs `releaseSetup:` with its published LAD aims and the density
     at which its sensitivity was measured.
   - A silver print film passes `Spectra(silverSensitivity:)` with its one sensitivity record.
   - A sheet that publishes one curve repeats it for all three records. If a sheet publishes no
     spectra, borrowing another stock's `spectra` is allowed only when the doc comment says so.
3. **Append a case to `PrintPaper`** after the last existing case. The raw value is the
   stable ID, for example `case examplePaper = "example-paper"`. Never reorder or reuse cases:
   plugin hosts persist the index.
4. **Map it in `PrintPaper.route`:** `case .examplePaper: return .print(.examplePaper)`.
5. **Regenerate the host and web controls:** `swift run fotufilm-controls`. Run
   `swift run fotufilm-controls --check` to confirm they are current.
6. **Optionally** set the stock as `nativePrintMedium` in the film stock JSON it was designed
   for. Update the `--paper` help text in `EditorControlCatalogue` and the user documentation.
   Add the stock to `NegativeScanRecipe.papers(for:)` if the scan editor should offer it.

Menus, strip choices, viewing lamps, printer timing, frame borders and reflection setup trims
follow from the process with no further changes.

## Calibration, timing & output modes

### Release prints, LAD aims & printer points

Colour release prints time the reference negative to each stock's published gross Status A
LAD aims through a non-negative, UV-blocked tungsten RGB additive head (preserving relative
layer speeds; these aims are not three equal densities above clear film):

| Release print stock | Gross Status A LAD aim (R / G / B) | Source |
| --- | --- | --- |
| Kodak Vision 2383 & Vision Premier 2393 | `1.09 / 1.06 / 1.03` | Kodak H-1-2383 (Mar 2022) / 2393 sheets |
| Kodak EXR 5386 | `1.10 / 1.06 / 1.03` | Kodak H-1-5386 (Feb 1999) |
| Fujifilm ETERNA-CP 3513DI & 3521XD | `1.10 / 1.05 / 1.05` | 3513DI brochure / KB-0707E (Nov 2007) |
| Agfa CP30 | `1.15 / 1.05 / 1.05` | Agfa CP30 Technical Data (Oct 2011) |

- **Projected print white adaptation:** A projected colour print is judged against its LAD grey
  rather than the bare lamp so a normally exposed grey card displays neutral under every
  Viewing Illuminant without changing dye density. Clear film reads warmer than grey and sits
  on display white, placing mid-grey 0.04–0.15 stop lower depending on the stock. Reflection
  papers (0.744 D / 18% visual setup under D50), B&W prints, and projected transparencies adapt
  to the viewing lamp itself.
- **Black-and-white print film:** 2302 is blue-sensitive, so Blue Light sets its density, Green
  Light barely moves it and Red Light does nothing. Black-and-white negatives open on it by
  default on motion-picture gauges when their stock names it, as Double-X does.
- **Overlapping dyes:** 2383 and 2393 curves are one neutral wedge read through Status A filters. Vogel
  unmixes that wedge once into the dye each layer forms, as it does for the colour papers, so the
  dyes overlap in strong colours and deep blues print softer than unmixing every colour would make them.
- **Printer points:** Red, Green, and Blue Light re-time a release print in conventional
  `1–50` printer points (`25-25-25` is the aim; each point scales its beam by `0.025` log
  exposure, so more red light adds cyan and raising all three makes the print denser).
- **Print timing controls:** **Print Exposure** (`--print-exposure`, −6 to +6 stops, positive
  lighter) times any output medium without altering camera/film exposure (`--ev`), paired with
  **Auto** (`--auto-print-exposure`). **Print Colour** (`--print-cyan`, `--print-magenta`,
  `--print-yellow`, −30 to +30 CC filter units) and **Balance on Grey** (`--balance-print x,y`)
  apply on every colour medium.
- **Optical print tone roll-off:** Colour reflection papers (`photoPaper`, `positivePaper`) and
  motion-picture release prints (`releasePrintFilm`) default to smooth optical highlight and shadow
  roll-off (`PrintToneMode::Fixed` with `SDRBounded` delivery, or `HDR` when Print HDR is enabled),
  preserving each paper's native midtone contrast hierarchy, LAD display mid-grey placement, and
  unclipped highlight headroom without crushing deep shadows or adding auto-exposure shift.
  `film-cli` exposes `--print-tone off|global|fixed` and `--print-rolloff log|sqrt|asinh|c2sqrt|rational`
  (default `log`).

### Digital Reference, Lab Scan & Cineon Log

- **Digital Reference (`--paper screen`):** Converts colour negatives through a shared spectral
  receiver with three **Screen Conversion** modes (`--digital-reference`): `reference-exposure`
  (calibrated mid-grey and film contrast), `graded-print` (film-base blacks with a gentler
  highlight curve that draws every record in alike above mid-grey, so bright skies keep their
  colour), and `auto-levels` (default; meters frame highlights before `--ev`, shifts at
  stock contrast, balances red/blue halfway toward neutral, and prints shadows along a
  logarithmic curve in scene stops with toe-balanced dark greys). Sits beneath **Paper Grade**
  (`--screen-grade`, 0–5, default 2), **Screen Exposure** (`--screen-exposure`, ±3 stops), and
  relative **Cyan/Magenta/Yellow** corrections (`--screen-cyan/magenta/yellow`, −1 to +1).
  Monochrome negatives share these three modes on a neutral curve; reversal transparencies
  adapt between direct slide, white-base, and normalised highlight scans. These are idealized
  conversion models, not measured scanner profiles.
- **Lab Scan (`--paper lab-scan`):** Minilab-style editable positive inversion anchoring the
  film base to black and brightest content near white, opening backlit subjects partway, capping
  contrast gain at 1.5× the stock's own, and neutralising base-mask tint in shadows. Native
  photo export defaults to a 16-bit Display P3 TIFF.
- **Telecine (`--paper telecine`):** Broadcast motion-picture Rec.709 video transfer modelled on
  a calibrated flying-spot / CCD telecine (SMPTE RP 180 printing-density bands, 0.0065 mm
  Super 35 sensor aperture, and electronic detail peaking). Each colour negative receives Kodak
  TAF per-channel log-slope (RGB gain) tracking to align neutral grey slopes while preserving
  Rec.709 luminance contrast, a broadcast tone transfer with grounded blacks (≥ 2.5 D range,
  dim-surround system gamma near 1.2, diffuse white near 80–85 IRE, and a smooth highlight knee
  through +8 EV), and smooth Rec.709 video gamut compression with zero channel clipping.
- **Cineon Log (`--paper cineon-log`):** Uninverted SMPTE RP 180 printing-density scan under an
  equal-energy lamp (`0.002 D` per code value, normally exposed LAD grey at `445`, film base
  near `95`), written as 10-bit DPX (`fotufilm in.dng out.dpx --paper cineon-log`) or passed
  unconverted from DaVinci Resolve for downstream 2383/3513 print LUTs.

### Model approximations & caveats

- **Ilfochrome Classic (CPS.1K / CLM.1K, aliased as Cibachrome):** Derived from Ilford TDS
  307US (Aug 2003, p. 1) visual density ranges (`2.0 / 2.05 D`) and mid-tone contrasts
  (`1.40 / 1.15`). Curve endpoints are approximate; because the publication omits spectral
  sensitivities and azo-dye spectra, the current colour model uses the Ektacolor receiver as a
  provisional basis.
- **Printer & lamp references:** Additive printer passbands, the filtered 5400 K xenon
  reference, and reflection-paper exposure-ratio filtration are explicit approximations rather
  than measured hardware lamps/filters. Luminance is relative to clear medium; no unmeasured
  print-base spectrum is invented.
- **Kodak 2302:** The 5-minute D-97 curve is drawn to 3.67 D and is still rising there; the 4.3 D
  maximum is an extrapolation. The sheet publishes no image spectrum, so silver is taken as neutral.
- **ETERNA-CP neutral calibration:** Published Gray and dye-sum curves for ETERNA-CP remain
  inconsistent with a non-negative additive base, so its neutral spectral calibration remains
  uncertain.

## Verification

- `swift test -c release --filter PrintStockCatalogueTests` checks every stock's sheet data
  and its process rules.
- Run `swift test -c release --parallel`. Then render representative negatives on the new
  stock and confirm that CPU and Metal output agree.
