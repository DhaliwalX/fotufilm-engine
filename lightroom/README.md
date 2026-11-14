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
| Edit in Fotufilm Desktop | Each photo's own file, in the Fotufilm editor. |
| Edit Negative in Fotufilm Desktop | Each scan's own file, in the Fotufilm editor. |

The first three open a Fotufilm panel inside Lightroom: a picture of the first selected photo
beside Fotufilm's controls in Film, Light and Print tabs. **Apply** writes each selected photo
as a 16-bit TIFF beside its original, named after it with `-Fotufilm`, and Lightroom Classic
adds it to the catalogue stacked on the original. The last two open the photos in the Fotufilm
editor, for crop, selective edits and the other tools the panel does not carry; **Export…**
there brings each photo back the same way. See the
[user guide](../docs/documentation.html#lightroom-classic) for the details.

## How it works

The plugin is Lua source in `Fotufilm.lrplugin`. `RoundTrip.lua` writes the request and brings
results into the catalogue; `Panel.lua` is the panel.

Both start from a request, a JSON file with the extension `.fotufilmroundtrip` among the
temporary files. It names each photo to open and the TIFF its result goes to. Fotufilm never
writes over a file that was there before the request; the plugin chooses a name nothing has.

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

**The editor.** The plugin opens the request in Fotufilm Desktop
(`flutter/lib/model/round_trip.dart`) and waits. A result that exists is finished, because
Fotufilm writes it under another name and moves it into place. A photo closed without being
exported leaves a marker file, which ends the wait for it.

## Build and test

```sh
lightroom/build.sh          # build/lightroom/Fotufilm.lrplugin, with the app's version
lightroom/build.sh --test   # runs the round trip and the panel against stand-ins
```

The tests need LuaJIT or Lua 5.1 (`brew install luajit`). They run the plugin's own files over
real files in a temporary folder, with Lightroom's SDK and Fotufilm stood in for, so they
check the plugin's logic and not Lightroom Classic itself.
