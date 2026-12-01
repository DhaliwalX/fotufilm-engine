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

The first three open a Fotufilm panel inside Lightroom: a picture of the first selected photo
beside Fotufilm's controls in Film, Light and Print tabs. **Apply** writes each selected photo
as a 16-bit TIFF beside its original, named after it with `-Fotufilm`, and Lightroom Classic
adds it to the catalogue stacked on the original. **Apply Saved Look…** runs a saved
`.fotufilmlook` file across every selected photo without opening the panel and brings each
result into the catalogue the same way. The last two open the photos in the Fotufilm editor,
for crop, selective edits and the other tools the panel does not carry; **Export…** there
brings each photo back the same way.

### Export post-process action

In Lightroom Classic's **Export…** dialog, add **Fotufilm** under **Post-Process Actions**:

1. Choose a saved `.fotufilmlook` file (exported from Fotufilm Desktop under **Presets → Export Look…**) and, if the file contains several presets, pick which preset to apply.
2. Choose **Input**:
   - **Lightroom Adjustments (16-bit ProPhoto TIFF)** renders each photo with your Lightroom adjustments, crop and resize as an uncompressed 16-bit ProPhoto RGB TIFF before Fotufilm develops it.
   - **Original File (RAW / Scene Light)** skips Lightroom's render and passes the photo's own file directly to Fotufilm so camera RAW highlights reach the film intact.
   - **Scanned Negative (Original File)** passes each scan directly to Fotufilm as a scanned negative.
3. Choose **JPEG**, **TIFF**, or **PNG** under **File Settings** and export (or save the setup as a Lightroom Export Preset). Fotufilm writes each developed file directly into Lightroom's export destination so renaming, catalogue re-import, stacking and Publish Services work as usual.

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
(`--panel=<request>`), and the two talk through the request's folder
(`flutter/lib/model/panel_session.dart`):

1. Fotufilm opens the first photo and writes `state.json`: the photo's controls as the editor
   has them (`flutter/lib/model/panel_controls.dart`) and a picture to show.
2. The panel is built from that list, so it never has a list of its own to fall behind. A
   change is written as `command-<n>.json`; Fotufilm applies it, develops a new picture and
   answers with a new `state.json`.
3. Apply asks Fotufilm to export every photo of the request. The plugin adds each result to
   the catalogue, stacked on its original, and copies the original's rating, flag, colour
   label, title, caption, copyright and keywords.
4. Closing the panel ends the session and the hidden Fotufilm quits. It also quits if the
   plugin stops rewriting the `alive` file, so a Lightroom that has gone leaves nothing behind.

**Saved looks and Export post-process.** `Apply Saved Look…` (`BatchLook.lua`) and the Export
post-process action (`ExportFilter.lua`) start one hidden Fotufilm Desktop session with
`"mode": "export"` and `"look": {"path": …, "preset": …}`. Fotufilm loads and validates the
`.fotufilmlook` file once, then streams one `{"develop": …}` command per photo — closing each
document after export and leaving Fotufilm Desktop's saved per-photo edits untouched — and
quits when the plugin sends `{"close": true}`.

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
