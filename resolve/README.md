# Fotufilm for DaVinci Resolve

Default builds include all 49 free
[film profiles](../licenses/FILM-PROFILES.txt), licensed under CC BY-SA 4.0.

This plugin adds Fotufilm to a Resolve node. It uses the same engine and stock
files as the Mac app and command-line tool.

## Build and install

Run these commands from the repository root. You need Xcode 26 or newer and Halide.

```sh
brew install halide
resolve/build.sh --test
```

This creates `build/resolve/Fotufilm.ofx.bundle` and runs a small test host that
renders frames without opening Resolve.

Rebuilds reuse objects whose compiler inputs and contents still match. The host
harness links the same optimized engine objects as the plugin; every requested
host test still runs. Set `FOTUFILM_BUILD_CACHE=0` to force recompilation.

To install the plugin:

```sh
resolve/build.sh --install
```

The plugin is installed in `/Library/OFX/Plugins`. Restart Resolve, then find
**Fotufilm** under **OpenFX**. You can also install it through the Fotufilm Mac app.

### Linux (alpha)

The Linux AppImage of Fotufilm Desktop carries the plugin. To install it where DaVinci Resolve
looks for plugins, `/usr/OFX/Plugins`, run:

```sh
./Fotufilm-1.10-x86_64.AppImage --install-ofx-plugin
```

It asks for your password to write there. Restart Resolve afterwards. The plugin develops on
NVIDIA GPUs through CUDA and on other GPUs through Vulkan, and converts the timeline's colour
there too. With CUDA it takes Resolve's frames straight from GPU memory. If a frame comes out
wrong, start Resolve with `FOTUFILM_HOST_CUDA=0` to hand frames over in host memory and see
whether that is the cause. The Halation Model control has no effect on Linux yet.

To build it from source instead, you need the same Halide build and packages as the Linux app
(`flutter/README.md`):

```sh
HALIDE_ROOT=… resolve/build-linux.sh --test --install
```

## Use the plugin

To add a pack, open the Fotufilm Mac app and choose **Load custom pack…**.
Restart your video editor after importing or updating it. Its films appear in the
plugin automatically on the same Mac and user account. Keep the app and plugins
updated together; packs that need a newer version are skipped.

1. Add **Fotufilm** to a node.
2. Choose a film. **Match Film** selects that film's default gauge.
3. Choose **Color Management** under **Input**: **Timeline** for the existing timeline workflow,
   or **Fotufilm** to select **Input Color Space** and **Output Color Space** independently.
4. Leave **Stage** (under **Pipeline**) on **Full** to render the complete film and print process.
5. Adjust light and colour, lens filters, development, grain, halation, and output medium.

The plugin includes all 68 film profiles and example print models. No activation
is needed. If a control is unavailable for your film, the status line explains why.

The inspector groups controls in the order the light passes through them: Input, Film,
Light & Colour, Lens & Filters, Development, Grain, Halation, Colour Separation, Output, and
Pipeline. Input, Film, and Output start open; Pipeline holds **Stage** and **Render Mode** and
starts closed. Start with these settings:

<table>
<thead><tr><th>Control</th><th>Group</th><th>What it does</th></tr></thead>
<tbody data-controls="resolve-controls">
  <tr><td>Color Management</td><td>Input</td><td>Timeline reads and returns Timeline Color Space, preserving existing grades.</td></tr>
  <tr><td>Timeline Color Space</td><td>Input</td><td>What this node is being handed — the one control that is not taste.</td></tr>
  <tr><td>Input Color Space</td><td>Input</td><td>The actual input pixels, after any upstream nodes or host color management.</td></tr>
  <tr><td>Output Color Space</td><td>Input</td><td>Encode the finished print into this space without another tone map.</td></tr>
  <tr><td>Stock</td><td>Film</td><td>The emulsion.</td></tr>
  <tr><td>Film Format</td><td>Film</td><td>The gauge the frame is exposed on.</td></tr>
  <tr><td>Film Frame Coverage (%)</td><td>Film</td><td>Short edge of the film frame retained after cropping.</td></tr>
  <tr><td>Exposure</td><td>Light &amp; Colour</td><td>Camera exposure, in stops.</td></tr>
  <tr><td>Temperature (K)</td><td>Light &amp; Colour</td><td>Spectral scene temperature.</td></tr>
  <tr><td>Tint</td><td>Light &amp; Colour</td><td>Green/magenta balance of the illuminant.</td></tr>
  <tr><td>Highlights</td><td>Light &amp; Colour</td><td>Scene-referred highlight recovery, applied before the film model.</td></tr>
  <tr><td>Shadows</td><td>Light &amp; Colour</td><td>The same shift, fading in below mid-grey.</td></tr>
  <tr><td>Regional Tone Mask</td><td>Light &amp; Colour</td><td>Off, the highlight and shadow shifts key to each pixel's own luminance instead of to the region it sits in.</td></tr>
  <tr><td>Camera Preflash</td><td>Light &amp; Colour</td><td>Pre-exposure of the taking film in linear scene radiance units, lifting shadows without shifting highlights.</td></tr>
  <tr><td>Saturation</td><td>Light &amp; Colour</td><td>Chroma multiplier applied to the scene before the film responds.</td></tr>
  <tr><td>Vibrance</td><td>Light &amp; Colour</td><td>Chroma boost weighted toward the least colourful pixels; already-vivid colours are left alone.</td></tr>
  <tr><td>Source Illuminant</td><td>Light &amp; Colour</td><td>Light presented to the film; Stock Native follows the selected film's reference.</td></tr>
  <tr><td>Source Illuminant (K)</td><td>Light &amp; Colour</td><td>Custom source light before Temperature and Tint; used only when Source Illuminant is Custom.</td></tr>
  <tr><td>Filter 1</td><td>Lens &amp; Filters</td><td>An absorbing filter on the front of the lens.</td></tr>
  <tr><td>Filter 2</td><td>Lens &amp; Filters</td><td>A second filter, behind the first.</td></tr>
  <tr><td>Filter 3</td><td>Lens &amp; Filters</td><td>A third filter, behind the second.</td></tr>
  <tr><td>Metering</td><td>Lens &amp; Filters</td><td>How the exposure was set with those filters fitted.</td></tr>
  <tr><td>Diffusion</td><td>Lens &amp; Filters</td><td>A diffusion filter on the front of the lens.</td></tr>
  <tr><td>Diffusion Grade</td><td>Lens &amp; Filters</td><td>The particle loading a product line's 1/8, 1/4, 1/2, 1 and 2 name: one formulation more heavily loaded, so the grade moves how much light takes part and never how far it goes.</td></tr>
  <tr><td>Focal Length</td><td>Lens &amp; Filters</td><td>The taking lens's focal length in millimetres, read only by the diffusion filter: a ray deviated by an angle ahead of the lens lands focal length times that angle off its unscattered position, so the same filter glows bigger on a longer lens, exactly as it does in the world.</td></tr>
  <tr><td>Veiling Glare</td><td>Lens &amp; Filters</td><td>Veiling glare from the taking lens, as a multiplier on the stock's figure.</td></tr>
  <tr><td>Lens Softness</td><td>Lens &amp; Filters</td><td>The blur and highlight glare of a taking lens in front of the film.</td></tr>
  <tr><td>Filter Coating</td><td>Lens &amp; Filters</td><td>Coating on every fitted absorbing and diffusion filter.</td></tr>
  <tr><td>Push / Pull</td><td>Development</td><td>Push or pull conditions for this film's stated developer and process: measured from its own published curves, carried from a sister film's published curves, or estimated from the process's published push response.</td></tr>
  <tr><td>Bleach Bypass</td><td>Development</td><td>How much of the developed silver the bleach leaves in the negative.</td></tr>
  <tr><td>Film Age (years)</td><td>Development</td><td>Years the roll sat past its process-by date.</td></tr>
  <tr><td>Long Exposure (s)</td><td>Development</td><td>Exposure duration for the stock's measured reciprocity response.</td></tr>
  <tr><td>Grain</td><td>Grain</td><td>Multiplier on the stock's measured granularity.</td></tr>
  <tr><td>Mottle</td><td>Grain</td><td>Use the stock's coarse grain mixture, or set a custom share.</td></tr>
  <tr><td>Mottle Amount (%)</td><td>Grain</td><td>Share of grain variance carried by coarse clumping.</td></tr>
  <tr><td>Grain Animation</td><td>Grain</td><td>Timeline changes grain each frame.</td></tr>
  <tr><td>Grain Model</td><td>Grain</td><td>Standard uses the calibrated clump field.</td></tr>
  <tr><td>Grain Size</td><td>Grain</td><td>Film grain model only.</td></tr>
  <tr><td>Colour Grain</td><td>Grain</td><td>Film grain model only.</td></tr>
  <tr><td>Red Layer</td><td>Grain</td><td>Film grain model only.</td></tr>
  <tr><td>Green Layer</td><td>Grain</td><td>Film grain model only.</td></tr>
  <tr><td>Blue Layer</td><td>Grain</td><td>Film grain model only.</td></tr>
  <tr><td>Scan Softness</td><td>Grain</td><td>Film grain model only.</td></tr>
  <tr><td>Grain Seed</td><td>Grain</td><td>Same seed and same frame give the same grain.</td></tr>
  <tr><td>Halation Model</td><td>Halation</td><td>Legacy or layered optical transport.</td></tr>
  <tr><td>Halation</td><td>Halation</td><td>Multiplier on the fraction of light the base returns.</td></tr>
  <tr><td>Emulsion Glow</td><td>Halation</td><td>Multiplier on the light the emulsion scatters sideways before it is developed.</td></tr>
  <tr><td>Estimated Halation Shape</td><td>Halation</td><td>Renders halation through the stock's provisional annular profile — the reflex ring at the base's critical angle — where no independently calibrated profile exists.</td></tr>
  <tr><td>Halo Colour</td><td>Halation</td><td>How much the halo keeps the source's own colour instead of the film's layered red.</td></tr>
  <tr><td>Return Spectrum</td><td>Halation</td><td>Gain over the stock's halation return spectrum.</td></tr>
  <tr><td>DIR Couplers</td><td>Colour Separation</td><td>Multiplier on inter-image inhibition, the mechanism behind the stock's colour separation and its Mackie lines.</td></tr>
  <tr><td>Separation</td><td>Colour Separation</td><td>Interlayer inhibitor reach.</td></tr>
  <tr><td>Edge Contrast</td><td>Colour Separation</td><td>Within-layer inhibition.</td></tr>
  <tr><td>Fringe Amount</td><td>Colour Separation</td><td>Broad inter-layer transport fraction, 0-1.</td></tr>
  <tr><td>Fringe Radius (µm)</td><td>Colour Separation</td><td>Broad transport Gaussian sigma on the film, 20-300 micrometers.</td></tr>
  <tr><td>Red–Green Reach</td><td>Colour Separation</td><td>Additional multiplier on Separation for the red–green interlayer.</td></tr>
  <tr><td>Green–Blue Reach</td><td>Colour Separation</td><td>Additional multiplier on Separation for the green–blue interlayer.</td></tr>
  <tr><td>Output Medium</td><td>Output</td><td>Choose where the finished image lives.</td></tr>
  <tr><td>Viewing Illuminant</td><td>Output</td><td>Choose the light used to judge a physical print or transparent reversal slide.</td></tr>
  <tr><td>Print Exposure</td><td>Output</td><td>The print's own exposure in stops on any timed medium: positive prints lighter.</td></tr>
  <tr><td>Print Cyan / Red</td><td>Output</td><td>The print's own cyan/red in CC filter units on any colour print: positive prints more cyan, negative more red.</td></tr>
  <tr><td>Print Magenta / Green</td><td>Output</td><td>The print's own magenta/green in CC filter units on any colour print: positive prints more magenta, negative more green.</td></tr>
  <tr><td>Print Yellow / Blue</td><td>Output</td><td>The print's own yellow/blue in CC filter units on any colour print: positive prints more yellow, negative more blue.</td></tr>
  <tr><td>Enlarger</td><td>Output</td><td>The lamp house a reflection print is enlarged under.</td></tr>
  <tr><td>Screen Conversion</td><td>Output</td><td>Reference Exposure holds calibrated exposure; Graded Print softens highlights; Auto Levels meters frame highlights.</td></tr>
  <tr><td>Paper Grade</td><td>Output</td><td>Variable-contrast paper grade 0–5 for Graded Print and Auto Levels on Digital Reference: grade 2 is the calibrated curve, softer grades lower contrast in the highlights and shadows, harder grades raise it.</td></tr>
  <tr><td>Scan Exposure</td><td>Output</td><td>Exposure of the Digital Reference conversion in stops on top of the chosen style, or of a Lab Scan at mid-grey; positive lightens.</td></tr>
  <tr><td>Scan Cyan / Red</td><td>Output</td><td>Digital Reference and Lab Scan colour negatives: positive adds cyan, negative adds red.</td></tr>
  <tr><td>Channel Contrast Match</td><td>Output</td><td>Digital correction of channel-contrast mismatch, not physical printer timing.</td></tr>
  <tr><td>Scan Magenta / Green</td><td>Output</td><td>Digital Reference and Lab Scan colour negatives: positive adds magenta, negative adds green.</td></tr>
  <tr><td>Scan Yellow / Blue</td><td>Output</td><td>Digital Reference and Lab Scan colour negatives: positive adds yellow, negative adds blue.</td></tr>
  <tr><td>Dodging</td><td>Output</td><td>Lab Scan negatives: the scanner's regional dodging, 0 off, 1 its own, 2 double.</td></tr>
  <tr><td>Scanner Look</td><td>Output</td><td>Lab Scan negatives: 0 is the neutral scan, 1 the minilab scanner's finish.</td></tr>
  <tr><td>Red Light</td><td>Output</td><td>Cinema print film only: the release printer's red light in printer points, 25 at the stock's aim.</td></tr>
  <tr><td>Green Light</td><td>Output</td><td>Cinema print film only: the release printer's green light in printer points, 25 at the stock's aim.</td></tr>
  <tr><td>Printer Preflash</td><td>Output</td><td>Pre-exposure of the print paper in relative log exposure units, softening highlights without lifting maximum density.</td></tr>
  <tr><td>Blue Light</td><td>Output</td><td>Cinema print film only: the release printer's blue light in printer points, 25 at the stock's aim.</td></tr>
  <tr><td>Highlight Detail</td><td>Output</td><td>Print the highlights darker, keeping their detail and colour: 0 off, 1 full.</td></tr>
  <tr><td>Shadow Detail</td><td>Output</td><td>Print the shadows lighter, keeping their detail and colour: 0 off, 1 full.</td></tr>
  <tr><td>Output Softness</td><td>Output</td><td>Multiplier on the blur of the print, paper or scanner.</td></tr>
  <tr><td>Negative Viewing</td><td>Output</td><td>How the developed negative is read when Output Medium is Negative.</td></tr>
  <tr><td>Stage</td><td>Pipeline</td><td>Which span of the pipeline this node performs.</td></tr>
  <tr><td>Texture Stages</td><td>Pipeline</td><td>Whether Texture Only carries this stage.</td></tr>
  <tr><td>Render Mode</td><td>Pipeline</td><td>Default preserves the launch-time renderer setting.</td></tr>
</tbody>
</table>

A smaller film format makes grain and other spatial effects larger in the image.
**Output Medium** selects how the developed film is viewed or printed. The status
fields show the format, medium, and renderer actually in use. At the top of the
inspector, **Render Engine** lets you switch between the default **Vogel (Beta)** GPU
engine and the **Halide** engine.

Vogel renders every stage and medium, including Cineon Log, with the same film settings as
the Fotufilm app. Emulsion Glow, Lens Softness and Output
Softness work on Vogel only. Halation Model, Estimated Halation Shape, Grain Model, Regional
Tone Mask and Render Mode work on Halide only. A control that the chosen engine, film or
medium does not use is greyed out.

## Color management

**Timeline** is the default and preserves saved grades. Fotufilm reads and returns
**Timeline Color Space**. Keep your existing CST nodes or host conversions in this mode.

**Auto (from host)** uses the color information Resolve provides. Check the status
line to see the space it selected. In an unmanaged Resolve YRGB project, an image
tagged Raw is treated as DaVinci Wide Gamut / Intermediate. Select the input space
manually if your node receives a different space.

**Fotufilm** exposes two separate menus:

- **Input Color Space** describes the pixels actually arriving at the node. It supports the
  eight working spaces below plus Apple Log / Rec.2020, Apple Log 2 / Apple Wide Gamut,
  S-Log3 / S-Gamut3.Cine, S-Log3 / S-Gamut3, S-Log2 / S-Gamut, F-Log / F-Gamut,
  F-Log2 / F-Gamut, F-Log2 C / F-Gamut C, HLG / Rec.2020, V-Log / V-Gamut,
  D-Log / D-Gamut, D-Log 2 / D-Gamut 2, and N-Log / Rec.2020.
- **Output Color Space** independently selects Rec.709 / Gamma 2.4, sRGB,
  DaVinci Wide Gamut / Intermediate, ACEScct (AP1), ACEScg (AP1), Linear Rec.709,
  Linear Display P3, or Linear Rec.2020.

For a direct Apple Log to SDR workflow, use an unmanaged **DaVinci YRGB** project,
choose **Fotufilm**, **Apple Log / Rec.2020** input, and **Rec.709 / Gamma 2.4** output.
An input or output CST is unnecessary. Set Resolve's timeline/monitoring and delivery
color and gamma settings to match the output. The plugin changes image pixels; it
does not change the project's settings or the file's export tags.

Input means the image reaching this node, not necessarily the camera original. If an
upstream node or color-managed project already converted Apple Log to DWG / Intermediate,
select DWG / Intermediate instead. Fotufilm requests unconverted OFX pixels in this mode
and declares its output Raw to avoid another OFX conversion. This does not undo other
nodes or a project's output transform.

The film model always works in scene-linear Rec.2020. Full and Print Only deliver an
already finished print; disable additional output tone mapping and OOTFs after them,
even when the selected output encoding is log. Finished prints are fitted to narrower
output primaries without changing in-gamut colors or adding another tone curve.

### Cineon Log

**Output Medium → Cineon Log** delivers the developed negative as a flat film scan for
grading, the way a scanner hands film to a grading suite. Each channel holds printing density
as Cineon code values (code value / 1023), 0.002 D a code value, read through the SMPTE RP 180
printing-density bands. Like a scanner set up on the stock's laboratory aim density, a
normally exposed grey reads 445 in every channel, so it comes out grey; the film base lands
near 95. The film's own contrast stays in the scan. No print, timing, grade, finish or
display transform is applied.

A Cineon scan has no output color space of its own: its channels are the negative's printing
densities, not light in any set of primaries. So Output Color Space does not apply. The menu
is dimmed, the status line reads **… -> Cineon log**, and the node declares its output Raw so
Resolve does not convert the code values. The input side still applies: Timeline Color
Space, or Input Color Space in Fotufilm mode, still decodes the clip arriving at the node.
Treat what follows the node as Cineon log:

- Resolve's Kodak 2383 and Fujifilm 3513 film-look LUTs expect Cineon log. Apply one after
  the node to print the scan.
- A Color Space Transform node can also read the scan with input gamma **Cineon Film Log**.

The scan looks flat and pale until it is printed; that is expected. For a still, export
**DPX · Cineon 10-bit** from the Fotufilm editor, or run
`fotufilm in.dng out.dpx --paper cineon-log` on the command line. Resolve reads either as
a Cineon scan.

Negative Only ignores Output Color Space and writes density data. Print Only ignores
Input Color Space and reads density directly. Texture Only converts scene light into
the selected output space, even when no texture stages are enabled. Mode and space
choices are saved per node and cannot be animated. Switching modes retains each mode's choices.

In Timeline Auto, unknown named spaces produce an error and hosts without color tags use
Rec.709 Gamma 2.4. Fotufilm mode requires explicit supported choices; it never guesses
a camera format from file metadata. On Apple silicon Macs, the plugin accepts Resolve's
Metal frames directly by default (set `FOTUFILM_HOST_METAL=0` to use host-memory frames
instead; on Intel Macs, set `FOTUFILM_HOST_METAL=1` to opt in); camera log curves decode
on Metal when rendering at full resolution without resampling, falling back to the shared
core curves on CPU otherwise, while the film renderer follows Render Mode.

A Metal frame the kernels take whole — including full-stage Layered Transport without lens flare
or diffusion — is encoded on Resolve's queue and left to run; the render call does not wait for it.
A frame that needs the CPU along the way — an anamorphic clip, a camera curve the kernels do not
carry, texture-stage or lens-optics Layered Transport, or a frame whose Auto Levels or regional
tone is measured — waits on Resolve's queue for at most `FOTUFILM_HOST_QUEUE_PATIENCE_MS`
milliseconds (250 by default). Resolve can hold its
queue until the render call returns, as it does when it refreshes the viewer after a
delivery; such a frame is then developed as soon as the call has returned, ahead of
anything Resolve queues after it. What a Metal frame's decode finds — input above 1.0
under a display-referred label, repaired NaN or infinity — and a GPU error on a frame
already handed back are reported on the node's next frame.

## Pipeline stages

| Stage | What it does |
| --- | --- |
| Full | Develops the film and produces the final image. |
| Negative Only | Produces optical-density data for a Print Only node. |
| Print Only | Turns that density data into the final image. |
| Texture Only | Adds selected spatial effects to the input image. |

Place **Negative Only** immediately before **Print Only**. Use the same render engine, film,
gauge, output medium, and development settings in both nodes. Do not put grading, resizing, blur,
or a color conversion between them: the intermediate values are data, not an image.
Use a 32-bit float path to preserve them. The pair reproduces Full, except that Lab
Scan levels and Auto Levels' color balance are read from the scene, which Print Only never sees.

## Test a built bundle

After `resolve/build.sh --test`, the test host can load a bundle directly:

```sh
build/resolve/host-harness build/resolve/Fotufilm.ofx.bundle/Contents/MacOS/Fotufilm.ofx
```

Use `--parity-dump <path>` to save the shared test frame for comparison with the
Final Cut test host. These tests do not replace checking the plugin inside Resolve.

`FOTUFILM_BENCHMARK_4K=30` times thirty UHD frames through the plugin
(`FOTUFILM_BENCHMARK_STOCK` picks the film). With `FOTUFILM_BENCHMARK_METAL=1` the frames
are handed over as Metal buffers, and each is timed until the GPU has finished it, since
the render call itself returns as soon as the frame is encoded; the frames are then
queued back to back with one wait at the end, as a host that does not read each frame
sees them.

## Build for distribution

`--universal` builds for Apple silicon and Intel Macs. Local builds use an ad-hoc
signature. To sign with a Developer ID certificate:

```sh
FOTUFILM_CODESIGN_IDENTITY="Developer ID Application: …" resolve/build.sh --universal
```

Notarization is a separate step. The build checks the signature, bundled resources,
dynamic-library dependencies, and exported symbols. Halide compiles the kernels
during the build; users do not need to install Halide.

Desktop version numbers come from `version.env`. Keep the plugin identifier and
OFX major version stable so saved projects can find the effect: from Fotufilm 2.0
the plug-in reports OFX version 1.<major × 100 + minor> (2.0 reports 1.200), while
its bundle carries the product version.

## Code and custom packs

`FotufilmPlugin.cpp` handles Resolve's plugin interface. `FotufilmBridge.swift` and
`FotufilmBridge.h` connect it to the engine. `WorkingSpace.cpp` handles color-space
conversions and is shared with the Final Cut plugin.

Set `FOTUFILM_STOCKS` to a folder of stock JSON files to load custom films. A
custom film with the same ID as a bundled one replaces it.
See [How to use](../docs/how-to-use.html), [Build support](../docs/support.html), and
[Licensing](../LICENSING.md) for more information.

The **Halation Model** menu selects **Legacy** (the default for older projects) or
**Layered Transport**. Layered Transport uses an illustrative construction when the
stock has no measured stack. **Estimated Halation Shape** affects Legacy only.
