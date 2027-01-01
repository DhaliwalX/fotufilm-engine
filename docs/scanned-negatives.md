# Scanned negatives in FotufilmCore

`ScannedNegativeConverter` measures densities from linear scanner or camera samples.
An explicit `ScanDensityCalibration` maps those measurements into the film-record
density format consumed by the engine's existing print stage.

The desktop and browser editors read a scan as a film and print it (below). The native apps
also offer [automatic conversion](automatic-negative-conversion.md) without a drawn reference. The CLI does not
yet expose scanned-negative conversion.
No scanner profiles or automatic calibration fitting are bundled. A supplied affine
profile is an approximation: validate its colour accuracy over the density range you
use. Some capture setups need a nonlinear profile beyond this API.

## Input preparation

- Decode RAW or the scan's known transfer curve into linear capture-channel values.
  Sixteen-bit storage alone does not mean a TIFF is linear. Do not pass ordinary
  display RGB, already inverted positives, or auto-levelled scans as measurements.
- Use the same channel basis and capture exposure for the scan, dark reference and
  light reference. Correct uneven illumination before conversion. Avoid saturation;
  the converter cannot identify a scanner's clipped maximum from float values alone.
- For `.clearLight`, measure unobstructed light. For `.filmBase`, measure an unexposed,
  developed border of the same film. The latter removes the measured base and fog;
  the calibration offset must restore the target film model's base contribution.

Each scanner channel is measured as:

```text
transmission = (sample - dark) / (light - dark)
scannerDensity = -log10(transmission)
filmRecordDensity = calibrationMatrix * scannerDensity + calibrationOffset
```

The matrix has one row per engine film record (R, G, B) and one column per scanner
channel (R, G, B). The matrix and offset must be calibrated for the capture setup,
film model and development settings used for printing. Sampling the border alone
does not calibrate dye cross-talk. An identity matrix is appropriate only when the
input channels already measure the target records, such as a synthetic test fixture.

## Swift integration

The following function takes decoded linear samples and measured calibration values;
it does not fit or invent a scanner profile.

```swift
import FotufilmCore

func convertScan(
    _ scan: ImageBuffer,
    dark: SIMD3<Float>,
    filmBorder: SIMD3<Float>,
    calibrationRows: [SIMD3<Float>],
    calibrationOffset: SIMD3<Float>,
    stock: FilmStock
) throws -> ImageBuffer {
    let converter = try ScannedNegativeConverter(
        dark: dark, light: filmBorder, reference: .filmBase)
    let calibration = try ScanDensityCalibration(
        reference: .filmBase, rows: calibrationRows, offset: calibrationOffset)
    var options = FotufilmEngine.Options()
    options.paper = .screen
    return try FotufilmEngine(stock: stock, options: options)
        .printScannedNegative(linearScan: scan, converter: converter,
                             calibration: calibration)
}
```

The result is display-linear Display P3 RGB. Use the appropriate output encoding and
colour-space conversion when saving it. A linked Halide backend is required to print.

For diagnostics, `converter.scannerDensity(linearScan:)` returns scanner-channel
densities only. Do not pass those directly to `.print`. To inspect the calibrated
intermediate or render it on Metal, call
`converter.negativeDensity(linearScan:calibration:)`, then use the existing float
density input with `options.stage = .print`. Never encode densities with a display
transfer curve or send them through an 8-bit image path.

The convenience method always enters at the print boundary, irrespective of
`options.stage`. It does not redevelop the negative or add film halation and grain.
Print-medium effects still apply. It rejects reversal stocks and negative-viewing
output settings. Select the stock and lab settings that the calibration targets.

Invalid reference spans, malformed buffers, nonfinite samples, samples at or below
the dark reference, mismatched reference kinds, and calibrated densities outside
`NegativeInterchange.range` throw `ScannedNegativeError`. Densities are not clipped
to hide measurement errors. Samples brighter than the reference may produce negative
scanner densities, which is useful with a film-border reference.

## Shared approximate import and browser print boundary

`ApproximateNegativeScan` contains the editor's border normalization, film-base restoration,
crosstalk correction, monochrome record mapping and usable-range mask. Set it as `FotufilmEngine.Options.scanReading`
and hand the print span (`stage = .print`) linear scan RGB in place of densities: the kernels read
each sample as `density(of:)` does and print the samples it cannot place black. `convert` reads a
whole buffer in Swift, for reference. Neither alters the source scan nor fits a scanner profile.
`NegativeScanPreparation` runs the kernels that divide a light frame out of a scan and read a
scan without a film (`PlainNegativeScan`).

A camera or scanner channel is broader than the dye it is read for, so a red channel also sees
some of the magenta and yellow dyes; read one channel per record, the records share each other's
density and colours come out muted. The `crosstalk` strength (0 to 1, `NegativeScanCrosstalk`)
reads each record from all three channels instead. The full correction inverts the 3×3 matrix of
each channel's density of each of the film's dyes under the scan's light, linearised about
neutral. `scanLight` names that light: `white` models a camera or scanner under white light, whose
linear Rec. 2020 channels see the spectrum as the Rec. 2020 colour-matching functions do under a
flat lamp; `rgb` models one exposure under each of a red, green and blue LED merged into a scan,
Gaussian bands peaking at 625, 522 and 455 nm, which leaves little to undo. Each row is then scaled
so the frame's densest end, which its balance takes as a neutral highlight, reads as it did, so the
frame is timed and balanced as before (rows summing to one where the frame gives none); lower
strengths blend toward one channel per record. A reading without a film uses a typical colour
negative's dyes. The print kernels take the weights in `FOTUFILM_CONFIG_SCAN_CROSSTALK` and clamp
densities to `NegativeInterchange.range`.

That is the first reading, which an edit saved with it keeps (`WebNativeEdit.Negative.reading`
absent). Its white-light model is not fitted to a camera: on camera scans under white light it
amplifies red against green about 1.6 times at full strength, so warm areas the frame's balance
leaves slightly warm turn red; values around 0.3 to 0.5 separate skies and foliage with little of
that.

### The current reading

A new scan's edit is made with the current reading (`reading` 2), which every surface resolves
in one place (`WebNativeEdit.Negative.balance`, `.plain` and `.strayLight`):

- **The scan's light and camera.** `NegativeScanSetup` is what the scan was made with and under:
  a white LED panel, a phone or tablet screen, a halogen lamp or red, green and blue LEDs, seen
  by a generic camera, a film scanner, or a camera with measured channels. A measured camera is
  taken only where the file's decoder says the matrix it mixed the camera's channels with
  (`NegativeScanCapture`), since decoders differ and a dense negative's blue follows the matrix
  closely. `NegativeScanModel` carries the film's record densities to its spectral density, as
  the print stage does, and through each channel of that setup.
- **The fit.** The weights each record reads from the scan's three channel densities are the
  least squares on the film's own greys and the colours about them (`NegativeScanModel.weights`),
  so the densities read are the ones that made the scan: within 0.025 of a density on the
  greys and 0.035 on the colours in the model, under every lamp and camera. Colour Separation
  (`crosstalk`) runs from one channel per record, scaled to hold the greys, to the full fit.
- **The grey scale.** Three weights per record are one straight line through the film's greys,
  and a channel does not read a dye along a straight line: it is broader than the dye, so light
  the dye passes fills it more the denser the dye gets, and the film's other dyes rise beside
  it at their own rates. The line misses the greys by up to two hundredths of a density, a
  different way in each record, which a print's contrast shows as a tint that changes with
  tone. The reading adds what the model's own greys say is missing, record by record
  (`NegativeScanModel.greyScale`, carried in the balance table with the frame's exposure
  shift), so a grey of the film reads the densities that made it, within a thousandth, at any
  Colour Separation. The colours about the greys read as the fit left them.
- **What the model knows.** A measured camera, a film scanner's bands and LEDs that light one
  channel each say how much density a channel reads of a dye (`NegativeScanSetup.knowsScale`).
  A camera nobody measured is modelled with the median spectral sensitivity of the bundled Bayer
  CMOS cameras (`NegativeScanSetup.genericCMOSProfile`), balanced on the lamp and mapped to
  Rec. 2020: that predicts dye cross-talk closely enough for full Colour Separation, though a new
  scan starts at 0 whatever took it, and its colours separate as far as Colour Separation is raised.
  Under a white LED panel or a halogen lamp it also reads a grey's density closely (green within
  about 5% of the film's across the bundled cameras, where the scan's own green channel reads it
  10 to 16% low), so the reading keeps the fit's scale (`NegativeScanSetup.keepsFittedScale`).
  Screens differ more between panels, so under one the reading keeps the scan's own density of
  green as the film's. A screen or red, green and blue LEDs read with the light left on White
  LED Panel read about 15% too steep; set the light the scan was made under.
- **Stray light.** `flare` is the scan's stray light as a share of the frame's average light, or
  is left to be measured from the holder (`ApproximateNegativeScan.strayLight`): the holder is
  taken to be in view only where the darkest twentieth of the scan lies around its edge, is even
  to within a stop and is a stop darker than any film in the scan's middle. It is taken off each
  sample and the clear film before their densities (`FOTUFILM_CONFIG_SCAN_FLARE`), and the frame's
  tones are read net of it.
- **Density-space grain & colour noise reduction.** Four controls in the **Noise** section
  — `chromaDenoise` (*Color Noise*, `0…1`, default `0.5` on new scans and `0` on older saved
  edits, colour stocks only), `lumaDenoise` (*Grain Smoothing*, `0…1`, default `0`, colour and
  monochrome), `denoiseDetail` (*Detail Preservation*, `0…1`, default `0.5`), and `denoiseSize`
  (*Noise Size*, `0…1`, default `0.5`) — run a consecutive power-of-2 à-trous
  luminance- and chroma-guided joint-bilateral filter (`ScanDenoiseDensityU16.slang`,
  `ScanDenoiseDensityMonoR32F.slang`, `NegativeScanDenoise.swift`, `negative-reading.js`).
  Octave strides (`1` to `32` for colour, `1` to `8` for luminance) scale continuously to
  full-frame physical film dimensions with halo-padded band/ROI execution so fit previews, 100%
  crops, and full exports match seamlessly. Colour noise and brightness grain are separate: *Color
  Noise* leaves the grain's brightness as it was. On the one-pixel octave the filter is centred on
  a 5-tap cardinal median `(C, N, S, E, W)` and has wide colour limits, which removes single-pixel
  colour speckles; each later octave has narrower limits and is centred on the pixel's own colour,
  so broad blotches go while small coloured details keep theirs. The slider reaches most of its
  effect by `0.5`. The filter has SNR-adaptive weighting in thin shadows and very dense highlights
  and explicit holder/bare-light masking. Vogel GPU and native Halide run the filter in post-unmix
  analytical net density space; browser Halide and Plain (`Normal`) run the same filter on
  pre-unmix net log-density (green-only for monochrome). Both colour and luminance filters
  preserve mean colour with zero crosstalk bias and are bit-exact zero-cost no-ops at `0`.
- **Balance.** `balance` is `frame`, `roll` or `none`; left out, it is the roll once one is
  measured and the frame until then. The frame's neutral, or its roll's, is put on the film's
  own grey scale. A frame's own neutral is one picked on it (`neutral`), else its central
  neutral-core distribution (`ApproximateNegativeScan.analyzeGrid`), falling back to its average
  (`ApproximateNegativeScan.average`) or densest end. A roll's neutral is the median of its
  frames' slope-normalized averages (`RollBalance.average`), so a frame filled by one colour
  keeps it and an evening stays warmer than a noon. Two things move a neutral off the grey scale:
  how steep each record reads, which the film's age and development and the scan's own light and
  camera set, and the scene's light, which is one exposure at every tone. When two neutrals are
  picked, they lock per-record slope gains directly (`ApproximateNegativeScan.crossoverSolve`);
  when a roll's tonal steps are measured, curve-aware roll slope gains match red's and blue's
  steepness to green's in the active unmixer space (`ApproximateNegativeScan.rollSlopeGains`);
  otherwise, automatic frame balance combines neutral-core inverse-H&D regression with local
  same-surface shading gradients (`0.78…1.30`) to remove broadband scanner slope deficits
  upstream of every print medium. The neutral then adds a log exposure to red and blue, as a
  printer's filtration does, so each record moves along the film's own characteristic curve
  (`ApproximateNegativeScan.balance`, `FOTUFILM_CONFIG_SCAN_BALANCE`): nothing at the clear film,
  more through the toe, one density on the straight line. Explicit eyedropper picks scale
  linearly with `balanceStrength`. Automatic frame and roll balance decouple the shift along each
  stock's orthonormal Planckian (Warm–Cool) and `Duv` (Green–Magenta) basis derived from its
  layer sensitivities (`ApproximateNegativeScan.planckianBasis`): Warm–Cool scales linearly with
  `balanceStrength` to preserve natural golden-hour, tungsten, and shade colour, while
  Green–Magenta (`Duv`) neutralizes more completely (`1 − (1 − balanceStrength)³`) with a
  quantile foliage guard so green scenes with neutral sky or highlights are not pushed magenta;
  roll mode holds the roll's warmth and applies a bounded, foliage-guarded per-frame `Duv` trim.
  The exposure shift is bounded so a neutral on the film's shoulder, where the curve is flat,
  never asks for an excessive exposure that tints the tones below it.
- **The densest end and the print's timing.** The frame's densest end is one set of pixels: the
  hundredth of the framed picture densest in its thinnest channel, each channel read at their
  median (`ApproximateNegativeScan.denseEnd`). A saturated colour is thin in one channel, so a
  yellow flower in the sun cannot lend its red and green to a neutral whose blue comes from
  somewhere else. The print is timed where that end lies on the film's green curve, unless it
  lies more than four stops over the frame's mid-tones, the framed picture's mean density
  (`ApproximateNegativeScan.midtone`): a lamp or a window in a dark room is then no white to
  time on, and the print is timed four stops over the mid-tones, never lighter than a diffuse
  white prints as white (`ApproximateNegativeScan.timedHighlight`). An edit saved with the
  first reading keeps each channel's own densest half percent
  (`ApproximateNegativeScan.channelEnds`) and is timed on it alone.
- **Density strength.** `density` is what every density over the clear film is multiplied by
  before the film is read, the three records alike, between a half and one and a half; left
  out it is one, the scan as it measures (`ApproximateNegativeScan.strengthRange`). A setup
  the model knows only roughly reads the film a little flat or hard, and no frame says by how
  much: more strength reads the negative denser at every tone, so the picture gains contrast
  in every colour alike and its balance and timing follow. The clear film stays where it is.
- **The picture area.** A frame's measures read the picture as it is framed, crop included,
  less a tenth at each edge: a margin that keeps a holder and a rebate out of a scan nobody
  framed. `area` is the picture's own area instead, picked by its four corners, each a unit
  point of the oriented frame as a four-corner crop is kept
  (`WebNativeEdit.Negative.pictureArea`). The frame is then measured on all of that area and
  nothing around it, whatever it is cropped to, so a frame printed with its rebate showing is
  still read on its picture (`ApproximateNegativeScan.pictureArea`). The clear film is still
  taken from the whole scan.
- **The lens.** A scan photographed with a camera has that lens's distortion, falloff and colour
  fringes. In the desktop editor an edit's lens correction (`SceneGeometry.Lens`) comes before
  the reading: the whole scan's measures (`HostNegativeScan.Lens`: clear film, holder, picture
  gate) and the framed picture are all taken from the corrected scan. Falloff has to be corrected
  in the scan's own light, since a corner the lens dimmed reads as denser film: without a film,
  where the reading makes a positive of the scan, the light is put back before it and only the
  lines and fringes are left for the framing (`movesOnly`). A light frame holds the same lens's
  falloff, so under one a profile corrects only lines and fringes (`evened`); the Vignetting
  slider still applies.
- **The film camera's lens.** The lens that exposed the film can be corrected too
  (`WebNativeEdit.Negative.filmLens`, off by default), after the scan's own. It drew the picture
  and nothing around it, so it is corrected about the middle of the exposed picture, out to that
  picture's half diagonal, and only on its pixels (`SceneGeometry.FilmLens`): the picked `area`,
  else the picture gate found in the scan (`NegativeFrameBoundary.pictureQuad`), else the whole
  of a scan that shows no edge. The corrected picture is scaled to reach its frame's edges
  without reading past them, where the rebate is. The light this lens lost is exposure the film
  never had: on the scan it is put back by reading the exposure from the film's density over its
  clear film, along the film's own contrast with a toe, and on the positive of a scan read
  without a film it is multiplied. The whole scan's measures of clear film and holder come before
  it, the frame's own after it. The film frame is taken as the one the profile was measured on, so
  profiles of smaller sensors are not offered, and one measured at several apertures corrects no
  vignetting until the aperture is given.
- **The clear film and the holder.** Until clear film is picked it is estimated: the brightest
  of the scan, or where the scan shows its bare light through sprocket holes or around a strip,
  the film's base under that light (`ApproximateNegativeScan.estimatedFilmBase`). A holder the
  scan shows is left out of what the frame measures, so the print is timed on the picture's
  highlights and not on the holder (`ApproximateNegativeScan.withoutHolder`), and prints white:
  a print gets no light through a holder, as the paper under a negative carrier gets none, and
  the bare light past the film, brighter than its clear base, prints black.
  The holder ends where the fewest pixels lie between it and the densest film in the scan's
  middle (`ApproximateNegativeScan.holder`). A frame that shows no unexposed film has its
  estimate read off the thinnest of its picture, close in level and off in colour. A scan's
  exposure moves its clear film up and down and not its colour, so on a measured roll each
  frame keeps its own level in the colour of the roll's clear film, the median over its frames
  (`RollBalance.clearFilm`); clear film picked on a frame stands as picked, and a scan merged
  from an exposure under each LED, three exposures each its own, keeps its own. Clear film is
  picked at a point, the median of a small patch there, or over a rectangle drawn on the scan:
  the clearest film in it, the median of the tenth of it that passes the most light
  (`ApproximateNegativeScan.clearestFilm`), so a rectangle over a rebate or the gap between
  two frames need not keep the picture, the edge print or dust out. A sprocket hole or the
  bare light past the film is clearer than film and has to stay outside it.
- **A roll's contrast.** A frame's tonal steps, where light falls off across a surface or a
  shadow lies on it, change every record's exposure alike, so the rises of red and blue per unit
  of green across them say how steep the roll's records read against each other
  (`ApproximateNegativeScan.tonalSlopes`). Steps are taken three tenths of a density or more
  over the clear film: under that the film is on its toe, where each record rises by less than
  its contrast. With six frames' steps or more a roll's records are made as steep against green
  as the film's own across `0.7...1.5`, on every frame balanced on its frame or roll. Without a
  measured roll or two picked neutrals, automatic frame balance applies a tighter single-frame
  hybrid neutral-core and local-edge slope solve (`0.78...1.30`) when balance strength is above
  zero.
- **Without a film.** Normal's weights are fitted on an ordinary orange-masked colour negative
  through the same setup. Its light follows a negative's curve with a toe, density growing as
  gamma times the logarithm of one plus the exposure over the toe's, so the clear film is no
  exposure and reads black. Once a roll's contrast is measured, the records are made as steep
  as each other and the neutral is balanced by each channel's light; without one, red's and
  blue's densities are scaled onto green's at the frame's neutral (`PlainNegativeScan`). It takes
  the scan's stray light off the same way.
- **Generic negatives.** Unknown, expired, or unlisted films can be read through the built-in
  `generic-c41` (**Generic Color Negative**) or `generic-bw` (**Generic B&W Negative**) models
  (`FilmStock.genericNegativeStocks`, backed by Vogel's `Tier3_StockAgnostic`). Unlike Normal,
  generic readings run through the full spectral print pipeline—including Lab Scan, RA-4 optical
  papers, VC multigrade, Vision 2383, Telecine, and Cineon Log—without cluttering positive digital
  film libraries.
- **2-point crossover neutral & per-channel slopes.** Picking both a bright/midtone neutral
  (`neutral`) and a dark shadow neutral (`shadowNeutral`) solves per-record red/blue slope gains
  directly on each record's characteristic curve (`ApproximateNegativeScan.crossoverSolve`),
  locking shadows and highlights onto neutral without needing a six-frame roll. The solver enforces
  a `0.08 D` shadow floor above clear base and `0.20 D` separation between the two picks, smoothly
  shrinking toward `1.0` for narrow separations (`0.20...0.35 D`) and reporting clamped or rejected
  status in diagnostics. Manual `redSlope` and `blueSlope` trims (`0.7...1.3`) apply on top in
  every balance mode.
- **Balance strength & auto-timing metering.** `balanceStrength` (`0...1`) scales the automatic
  white-balance exposure shift between `0` (unbalanced film reading, preserving warm scene light)
  and `1` (full neutral balance) while keeping calibration and crossover slope gains intact so
  lowering balance strength never re-introduces shadow/highlight colour crossover. `timing`
  (`ApproximateNegativeScan.TimingMode`, placed alongside Exposure under Light) selects how print
  white is anchored: `standard`, `highlights` (strict dense-end anchor for film stocks; hidden in
  Normal/Plain mode where it matches `standard`), `night` (like `standard` on bright frames, but
  floors print white at diffuse white `+2.3 EV` so dark scenes stay rich rather than lifting to
  grey), and `fixed` (`+0.0 EV` auto-timing for panoramas and exposure series).
- **Linked luminance `Dmin` / `Dmax` density window & Lightroom-style Tone Curve.** Optional `dMin`
  (`-1.25...2.5 D`, where negative values lift clear film shadows above print black), `dMax`
  (`0.05...3.5 D`, enforced `>= dMin + 0.15 D`), legacy midtone `dGamma` (`0.4...2.5`, default
  `1.0`), and monotone cubic point curves `dCurve` (Master RGB linked luminance) plus per-channel
  `dRedCurve`, `dGreenCurve`, and `dBlueCurve` (2–16 control points in `[0, 1]`, C¹ Fritsch–Carlson
  monotone cubic Hermite splines with PCHIP endpoint tangents and zero overshoot) map `[dMin, dMax]`
  onto the selected stock's usable print tone span `[D(-3.35 EV), D(+3.0 EV)]` along each record's
  characteristic curve (`ApproximateNegativeScan.DensityWindow`, folded directly into the 3×65
  balance LUT for colour films and the 256-sample silver unmix LUT for monochrome B&W, and mapped
  directly through `PlainNegativeScan`'s toe/reference in Normal mode). Neutral greys stay strictly
  neutral across every Master curve and gamma setting (including clear film when `dMin < 0`),
  per-channel R/G/B curves allow creative shadow/midtone/highlight colour grading on colour stocks
  (ignored on B&W stocks), and automatic colour balance remains completely decoupled from luminance
  range placement. While in Auto mode, live diagnostics report the equivalent `autoDMin` / `autoDMax`
  reproducing Vogel's automatic print-tone shift (`DensityWindow.equivalentWindow`), so the sliders
  reflect Auto's actual density window and transitioning to manual (or adding a curve point) starts
  seamlessly with zero jump. When any window bound, non-unit gamma, or non-identity curve is set,
  Vogel locks `PrintToneMode::Fixed` (`0 EV` automatic shift with unit shadow slope, keeping the
  full Lab-Grade Digital Reference v2 / RA-4 curve and manual exposure/detail sliders intact) and
  Halide anchors highlights at `+3.0 EV` so auto-exposure never fights manual placement on night,
  low-key, or high-key frames. Users can select bounds via **Pick Dmin** / **Pick Dmax** eyedroppers
  on the image (`negativeSampleDensity` RPC, which always reads pre-window unmixed luminance
  density), draggable `Dmin` and `Dmax` handles on the live 48-bin density histogram
  (`DensityWindowVisual`), precision sliders, and the interactive `NegativeToneCurveEditor` (click
  to insert and drag in one stroke, Shift fine precision, drag-off-canvas / double-click /
  right-click / Delete removal, arrow-key nudging, ghost overlays of inactive channels, and
  built-in contrast/fade presets). Interactive negative drags reuse cached spectral fits
  (`NegativeScanModel.fitted`), cached readings/diagnostics (`HostNegativeScan`), and split Vogel
  balance solutions (`HostDeveloper+Vogel.swift`) while bypassing multi-octave density denoising on
  non-noise interactive `draft` frames and snapping to full quality and resolution on release. The
  Darkroom inspector also charts a live RGB tone curve and output histogram (`toneCurve` /
  `ToneCurveChart`) matching film simulation mode, while the library's folders lie beside the
  picture (`NegativeFoldersPanel`) and film selection lives in the **Negative** inspector section.
- **Backlight anchoring & per-channel RGB flare.** Setting `borderAnchor` to `backlight` allows
  sampling unobstructed bare lamp light (an empty carrier or sprocket hole) when no clear film
  rebate is visible; the chosen stock's modelled base+mask transmittance under the active scan
  setup is subtracted spectrally (`ApproximateNegativeScan.clearFilm(fromBacklight:stock:setup:flare:)`),
  while never subtracting a mask from an already-estimated film base and rejecting all-channel
  sensor-clipped lamp samples (`>= 0.995`). Clear Film remains more accurate for expired or
  heat-fogged rolls whose real base fog differs from fresh film. `flareRGB` allows independent
  per-channel R/G/B stray-light shares (`0...2%`) when orange-mask veiling glare is uneven across
  channels. Live diagnostic summaries (`ApproximateNegativeScan.Diagnostics`, including before/after
  R−G & B−G colour residuals, optical base densities, and Vogel's nonlinear balance solution) drive
  real-time curve, timing-zone, anchor-swatch, and holder-flare visuals across all surfaces.

Three further steps were measured and left out. Reading a camera's own channels before its
decoder's matrix read the model's colours worse, not better, and carries more of the scan's
noise. A table solving the three dyes exactly gains no more than the fit's own few hundredths of
a density. Keeping the fine detail on one channel per record lowers fine-detail noise by a few
percent on real camera scans, for a spatial filter in every kernel.

The browser profile protocol's film request takes
`negative: {border, denseEnd, light, crosstalk, scanLight}`, and for the current reading also
`reading`, `camera`, `balance`, `neutral`, `roll`, `average` (the framed picture's average,
`ApproximateNegativeScan.average`), `midtone` (its mid-tones,
`ApproximateNegativeScan.midtone`), `strayLight` (the stray light the browser resolved, as
linear scan RGB) and `source` (what the RAW decoder says of the scan's camera,
white and matrix). The browser's builder carries no measured cameras, so the request brings the
record of the camera its scan names (`cameraProfile`). The first reading's fields are
the clear film as three linear scan values, the framed picture's densest end
(`ApproximateNegativeScan.channelEnds`, and `denseEnd` for the current reading, or nothing for
a frame too small to read), the edit's
`ev`, `temperature` and `tint`, which the enlarger or the scan takes, and the crosstalk correction
and the light it is computed for (0 and `white` when absent). It prepares the print
profile `NegativeScanPrint.Reading.printing` describes, which enters the WebGPU or SIMD renderer
with the framed scan as its input, bypassing exposure and development. The renderer writes
highlights, shadows, saturation and vibrance into the print's finish
(`FOTUFILM_CONFIG_PRINT_FINISH`) at render time. A scan read without a film goes through the scan
preparation module (`tools/build-negative-wasm.sh`). Color and monochrome print kernels warm
independently from positive-photo kernels.

To compare the shipped browser kernels against native scan printing, generate synthetic
references, start the web development server, then run the pixel check:

```sh
FOTUFILM_SCAN_REFERENCE_DIRECTORY="$PWD/build/negative-reference" \
  swift test -c release --parallel --filter WebNegativeProfileRequestTests
node tools/test-negative-kernels.mjs http://127.0.0.1:5173/
```

The check requires actual WebGPU, compares linear output before display encoding, and checks
16-bit Display P3 delivery through the background worker. References and build output stay in
the ignored build directory.

## Film suggestions

`NegativeFilmSuggestions` ranks the installed negative films a scan could be, from the colour of
its clear film base. Each film's base is predicted from its spectral model through the scan's
`NegativeScanSetup` — lamp spectrum, measured or median CMOS camera channels and RAW decoding
matrix (`NegativeScanModel.clear`) — or as a lamp-balanced colorimetric scan when no setup is
supplied. `read(preview:)` finds the base in a linear Rec.2020 preview as the thinnest density
plateau. When a neutral light shows past the film's edge with an orange base under it, the base
is read against that light. `suggest(_:)` fits each scan's residual colour saturation around the
setup's prediction and returns suggestions with a likelihood share.

A light frame of the bare light source, captured like the scan, also fixes the base's overall
density. Only then can black-and-white films, whose bases differ only in density, be told apart.
Films with the same predicted base are suggested together. Suggestions are a starting point:
fading, fog, processing and a scanner's own channel response move a real base as far as films of
one family sit apart. A scan white-balanced on the film border shows no mask, like
black-and-white film. Its picture tells them apart: silver has no colour at any density. Such a
scan of black-and-white film is suggested the black-and-white films, and one of colour film none.
Tone-mapped JPEG or PNG captures distort the base's colour; use raw or
linear captures.

```sh
swift run -c release fotufilm --suggest-film scan.dng [--light-frame light.dng]
swift run -c release fotufilm --list-film-bases
```

## Trichromatic scans

A trichromatic scan photographs each frame three times, under red, green and blue light, so
each exposure records one dye layer without the camera's broad channels mixing them. **Import
Trichromatic Scan…** merges the exposures into one scan per frame, then opens each as a scanned
negative.

- **Light.** Each exposure's light is measured from its colour. Under one narrow light every
  pixel is that light's colour scaled by the film's transmittance, whatever the camera's
  balance or matrix did, so that scale is the exposure's layer (`TrichromaticScan`).
- **Decoding.** Camera RAW files are decoded through a fixed daylight balance rather than
  the shot's, and at half size, since each colour has only a quarter of the photosites. Each
  exposure is decoded once, several side by side, and only its layer is kept until the
  exposures are grouped.
- **Blank exposures.** Exposures of no picture are left out: a light frame, or the film's
  leader.
- **White light.** White light through a colour negative's orange mask is mostly red too, but
  its colour changes across the picture with the dyes, where a red light's holds: such
  exposures are left out.
- **Repeats.** An exposure that a later one under the same light repeats, the same film in the
  same place, is left out for the later one, as a frame retaken.
- **Grouping.** The remaining exposures are grouped into frames in the order of their names.
  They may come frame by frame, each frame's three lights in any order, or in whole passes of a
  roll, one light at a time.
  Passes of unequal length stop the merge with a count of each light.
- **Registration.** Green and blue are lined up with red by an affine fit. Phase correlation
  runs on patches across the middle of the frame, and patches that disagree, such as a speck
  on one layer, are dropped. Exposures of different frames share too little detail to line up
  and are not merged. Layers that line up only loosely, as film that bowed between exposures
  does, are merged and named, since their colours may fringe.
- **The file.** The three layers are merged into an untagged 16-bit TIFF, each scaled so its
  clear end sits near the top of the range. The desktop saves it beside the red exposure as
  `<name>-rgb.tif`; the browser downloads it; iOS keeps it on the shelf.

A merged scan has the same balance under each light, so its film base shows no orange mask and
often gets no film suggestion; it opens on Portra 400 like any other, and you can choose the film.

```sh
swift run -c release fotufilm --merge-trichromatic exposures/*.ARW
```

## Editor

Choose **Import Scanned Negative…** and open unconverted negatives. Each opens as
a photo of its own, read as a film and printed through the same print stage a simulated
photo uses. Supported camera RAW files are decoded with every rendering choice off; TIFF,
PNG and other images use their file colour profile, and a file without one is read as
linear samples. Sixteen-bit storage alone does not establish linearity. Use unadjusted
scans: automatic levels, local contrast, clipping and prior inversion cannot be undone.

**Read as Scanned Negative** (More options, the Mac's Film menu, the photo strip's menu) does the
same for a scan already open as a photograph, and goes back. The two decode differently, so the
file is imported again in place; its crop, orientation and lens correction stay.

The film chosen under **Negative** is the film the scan is read as; only negative films
are offered. A black-and-white scan starts on a black-and-white film. Any other starts on the
film already chosen, else on Portra 400, with the films its clear base looks like suggested
beside it. The scan is measured against its clear film base: estimated from the thinnest film of the scan, or
sampled from a patch of developed, unexposed film, avoiding the holder, sprocket holes,
edge numbers and image detail. Each record's density above the base is balanced on the
frame's densest end and mapped onto the film model, restoring its base density.
Monochrome uses the green density for all records. In the desktop app, a photograph of the
bare light source divides out uneven scanning light.

A library folder can be kept as a folder of scanned negatives. Its photos open as negatives, and
its thumbnails show each scan read without a film, its clear base estimated from the thumbnail.
Each directory of the folder is a roll; a subfolder is a roll of its own. Opening one photo from
the library brings every picture of its roll into the strip below the photograph, in the
library's order; choosing several opens just those. A frame opened for the first time starts
from the film, film settings, clear film, light frame and roll balance of its roll's frame
edited last, as frames of one roll share them.

In the Negative panel, **Picture Area** says what part of the scan the frame is measured on.
**Select Picture Area** shows the whole frame with four corners over it: drag each to the
picture's own corner, inside the film's edge and the holder, and press Done or Return. The
frame's colour and exposure are then measured on all of that area and nothing around it,
whatever the frame is cropped to; rotating or flipping the frame turns the area with it.
**Auto** beside the Print panel's **Print Exposure** meters the print inside the same area
(`PrintTiming.autoPrintExposure`): the desktop and browser editors print the area by itself for
it, and the native apps read it where the shown print shows it (`PictureAreaFraming`).
**Use on Every Frame of the Roll** gives the same area to every frame of the roll turned the
same way, as a holder shows each frame in one place, and **Clear Picture Area** returns to the
middle of the cropped frame. Measure the roll again after changing it.

The **Roll** panel works on the whole roll. **Measure Roll** develops every frame of the roll in
the strip and reads each one's clear film, its average, its densest end and the rises across
its tonal steps. The roll keeps the colour of its clear film, the average its frames come to
and how steep its colours read against each other, each a median over its frames; a frame
filled by one colour, such as a sunset, moves a median little. Scans imported together into one
folder are measured as they open. What the roll measured is kept with each frame's edit and
travels with Copy Settings; the shown frame's change can be undone. A frame of a measured roll
is balanced on what the roll's frames come to instead of its own tones, unless its **Balance**
says otherwise: it is still timed on its own highlights so a darker frame does not print
darker, and a frame under warmer light than the rest stays warmer. **Frame** balances it on
its own tones, and **None** leaves the film as it reads. With six frames' tonal steps or more,
the roll's contrast is used on every frame balanced on its frame or its roll. Measure again
after cropping frames or adding them to the roll. Fewer than two frames with readable
highlights cannot be measured. A folder holding more than one film or light is better kept as
a folder for each. On an edit saved with the first reading, measuring the roll
balances every frame on it, and **Balance This Frame Alone** and **Balance Every Frame Alone**
return one frame or the whole roll to their own colour.

With **Normal**, the scan is read without a film and edited as a plain positive photograph.
Each channel's density above the clear base is balanced on the frame's neutral and taken back
to scene light along a negative of gamma 0.6 with a toe, the densest end landing on diffuse
white and the clear film on black (`PlainNegativeScan`). The holder, which passes no light, is
white, and light clearer than the clear film black. An edit saved with the first
reading runs along a straight line. Every photo control then applies; no print simulation does.

Those densities then take the print exactly as a simulated negative does: every output
medium, lamp, screen conversion and print frame applies, and an enlarged paper is timed
to the negative's density, as a lab times each frame: on the frame's highlights, or four
stops over its mid-tones where a lamp, a window or the sun's glint is all that is brighter.
Development and grain act before the
negative existed and do not apply. Crop, rotation and straightening are the editor's own and
are saved with the edit; the scan itself is never changed.

**Print Exposure** in the Print panel (`FotufilmEngine.Options.printExposureEV`,
`PrintExposure`) is the print's own exposure on every timed medium, for a scan and a simulated
photograph alike, and what **Auto** beside it sets; on a scan it joins the light's exposure below.

The light controls act on the print (`NegativeScanPrint.printing`). On an enlarged paper,
exposure and white balance are the enlarger's (`PrinterMatching`): exposure scales printing light
through the stock-and-paper sensitivity curve, and warmth and tint solve YMC filtration trims so
mid-grey lands on the target warmth and tint through the paper's actual dyes. On a cinema release
print film, exposure and white balance adjust additive `PrinterLights` before the print stock's
characteristic curves. On Digital Reference and Lab Scan, exposure and white balance adjust
pre-curve `screenExposureEV` and `screenCMY` density trims (`SpectralRuntime.screenCMY`). Whatever
the receiver cannot carry, and highlights, shadows, saturation and vibrance, finish the printed
picture before the grade (`PrintFinish`): gains, then the ends of its luminance moved by up to
0.75 stops, easing in over three stops above mid-grey and four below, then chroma. A
black-and-white print takes no colour. Lens, source illuminant and regional tone shape scene
light the scan never had and do not apply.

The conversion is approximate. RAW decoding disables tone boosts, highlight recovery,
lens correction and noise reduction, but retains the decoder's colour processing. These
are not sensor-channel measurements. No measured scanner profile is fitted or included.
Flare and colour cross-talk remain uncorrected. Nonpositive, nonfinite and out-of-range
pixels print black, but for those too dark to be film, commonly the holder, which print
white. Crop away the holder.

In **Crop**, drag each of the four circular handles independently. The selection must
remain convex and cannot cross itself. Leaving Crop (or pressing Return) straightens
the selected quadrilateral into a rectangle. Preview and full-resolution export use
the same normalized corners. **Four-Corner Crop** also enables this mode for ordinary
photos; choosing an aspect ratio returns to a rectangular crop. Reset Crop clears the
selection. Rotating and flipping move the four corners with the image. Undo and redo
restore corner edits. While dragging, the crop uses a cached display preview and
keeps changes local to the canvas. Releasing the handle commits one undoable edit;
film thumbnails refresh after leaving Crop. Export uses the full-resolution source.
