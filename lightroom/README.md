# Fotufilm for Lightroom Classic

This plugin sends photos from a Lightroom Classic catalogue to Fotufilm Desktop and brings
the results back. It runs on the Mac, where Fotufilm Desktop does.

## Install

In Fotufilm Desktop, choose **Plugins → Install Lightroom Classic Plug-in…**, then restart
Lightroom Classic. The plugin is copied to
`~/Library/Application Support/Adobe/Lightroom/Modules`, which Lightroom Classic loads
plugins from as it starts.

From a checkout, run this from the repository root:

```sh
lightroom/build.sh --install
```

## Use

Select photos in the Library and choose a command under **Library → Plug-in Extras**:

| Command | What it works on |
| --- | --- |
| Simulate Film… | Each photo's own file. A camera RAW is developed from the light it recorded; Lightroom's adjustments are not applied. |
| Simulate Film with Lightroom Adjustments… | A full-size 16-bit copy of each photo with its Lightroom adjustments and crop. |
| Convert Negative… | Each scan's own file, as a scanned negative. |
| Apply Saved Look… | Batch-applies a saved `.fotufilmlook` preset (exported from Fotufilm Desktop under **Presets → Export Look…**) across all selected photos, using either their original files, Lightroom-adjusted 16-bit ProPhoto copies, or scanned negatives. |
| Edit in Fotufilm Desktop | Each photo's own file, in the Fotufilm editor. |
| Edit Negative in Fotufilm Desktop | Each scan's own file, in the Fotufilm editor. |

The first three open a Fotufilm panel inside Lightroom: Fotufilm's controls in Film, Light and
Print tabs, with the first selected photo in a small Fotufilm window beside it. **Apply** writes each selected photo
as a 16-bit TIFF beside its original, named after it with `-Fotufilm`, and Lightroom Classic
adds it to the catalogue stacked on the original. **Apply Saved Look…** runs a saved
`.fotufilmlook` file across every selected photo without opening the panel and brings each
result into the catalogue the same way. The last two open the photos in the Fotufilm editor,
for crop, selective edits and the other tools the panel does not carry; **Export…** there
brings each photo back the same way.

### Export post-process action

In Lightroom Classic's **Export…** dialog, add **Fotufilm** under **Post-Process Actions**:

1. Choose a saved `.fotufilmlook` file (exported from Fotufilm Desktop under **Presets → Export Look…**) and, if the file contains several presets, pick which preset to apply. (If a saved Export Preset refers to a preset that was later renamed or removed from the look file, Lightroom blocks export until you choose another preset.)
2. Choose **Input**:
   - **Lightroom Adjustments (16-bit ProPhoto TIFF)** renders each photo with your Lightroom adjustments, crop, resize, and metadata exclusions as an uncompressed 16-bit ProPhoto RGB TIFF before Fotufilm develops it. If Lightroom Watermarking is enabled, the watermark is baked into the upstream TIFF before film simulation (so film colour and grain apply over it). Note that Lightroom's *Export with Previous* may bypass `filterSettings` in some Lightroom versions; open the Export dialog when you need guaranteed 16-bit ProPhoto handoff.
   - **Original File (RAW / Scene Light)** redirects Lightroom's upstream render to a throwaway stub and passes the photo's own file directly to Fotufilm so camera RAW highlights reach the film intact. Supports Long Edge (or square Width & Height) pixel downscaling (never enlarges; other resize modes are blocked rather than silently exported full size), skips Lightroom watermarks, and preserves full capture EXIF under *All Metadata* (narrower metadata policies strip source EXIF so camera details are not leaked; Lightroom catalog-only fields such as keywords, title, caption, and copyright are only embedded under *Lightroom Adjustments*).
   - **Scanned Negative (Original File)** passes each scan directly to Fotufilm as a scanned negative with the same sizing and metadata rules.
3. Choose **JPEG**, **TIFF**, or **PNG** under **File Settings** and export (or save the setup as a Lightroom Export Preset). Fotufilm writes files in the **Color Space** chosen in Fotufilm Desktop, Display P3 unless changed (16-bit for TIFF, chosen quality for JPEG, or PNG), directly into Lightroom's export destination so renaming, catalogue re-import, and stacking work with Lightroom's export pipeline. Output sharpening, Lightroom's own color space choice, TIFF compression, and file-size limits are not re-applied after Fotufilm.

See the [user guide](../docs/documentation.html#lightroom-classic) for the details.

## How it works

The plugin is Lua source in `Fotufilm.lrplugin`. `RoundTrip.lua` writes the request and brings
results into the catalogue; `Panel.lua` is the interactive panel; `Look.lua`, `BatchLook.lua`
and `ExportFilter.lua` read `.fotufilmlook` files and stream photos through one hidden copy of
Fotufilm Desktop.

Both start from a request, a JSON file with the extension `.fotufilmroundtrip` among the
temporary files. In panel and editor modes it names each photo to open and the TIFF its result
goes to, and Fotufilm never writes over a file that was there before the request.

**The panel.** The plugin starts a copy of Fotufilm Desktop out of sight
(`--panel=<request>`, skipping interactive startup checks and pausing Auto Film), and the two
talk through the request's folder (`flutter/lib/model/panel_session.dart`):

1. Fotufilm opens the first photo, shows it in a floating window of its own (`PanelPicture` in
   the Mac runner) and writes `state.json`: its `pid`, the photo's controls as the editor has
   them (`flutter/lib/model/panel_controls.dart`) and `"picture": "window"`.
2. The panel is built from that list, so it never has a list of its own to fall behind. A
   change is written as `command-<n>.json`; Fotufilm applies it, develops a new picture and
   answers with a new `state.json`. The picture is not in the panel because Lightroom Classic
   keeps every picture a plug-in's dialog has shown until it quits (about 43 MB for each
   720 × 480 one on 15.3). With a Fotufilm from before the window, the panel shows the picture
   itself and sends a slider's drag once, where it comes to rest.
3. Apply asks Fotufilm to export every photo of the request. The plugin adds each result to
   the catalogue, stacked on its original, and copies the original's rating, flag, colour
   label, title, caption, copyright and keywords. Temporary adjusted 16-bit TIFFs are deleted
   once the session finishes.
4. Closing the panel before Apply writes nothing; closing during Apply writes a `cancel` marker
   so Fotufilm aborts remaining photos while any already finished are still added to the
   catalogue. Fotufilm also quits if the plugin stops rewriting the `alive` file, so a Lightroom
   that has gone leaves nothing behind.

**Saved looks and Export post-process.** `Apply Saved Look…` (`BatchLook.lua`) and the Export
post-process action (`ExportFilter.lua`) start one hidden Fotufilm Desktop session with
`"mode": "export"` and `"look": {"path": …, "preset": …}`. A background task keeps `alive`
refreshed while Lightroom blocks in upstream renders or catalogue writes, and the child `pid`
is monitored so an unexpected exit fails promptly. Fotufilm loads and validates the
`.fotufilmlook` file once, pauses kept edits and film-suggestion learning so Fotufilm Desktop's
own state is untouched, streams one `{"develop": …}` command per photo (closing each document
immediately after export), cleans up temporary 16-bit TIFFs, and quits on `{"close": true}` or
a `cancel` marker.

**The editor.** The plugin opens the request in Fotufilm Desktop
(`flutter/lib/model/round_trip.dart`) and waits. A result that exists is finished, because
Fotufilm writes it under another name and moves it into place. A photo closed without being
exported leaves a marker file, which ends the wait for it.

## Build and test

```sh
lightroom/build.sh          # build/lightroom/Fotufilm.lrplugin, with the app's version
lightroom/build.sh --test   # runs the round trip, panel, saved-look batch and export filter tests
```

The tests need LuaJIT or Lua 5.1 (`brew install luajit`). They run the plugin's own files over
real files in a temporary folder, with Lightroom's SDK and Fotufilm stood in for, so they
check the plugin's logic and not Lightroom Classic itself.
