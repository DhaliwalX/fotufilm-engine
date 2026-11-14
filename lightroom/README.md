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

| Command | What Fotufilm opens |
| --- | --- |
| Simulate Film | Each photo's own file. A camera RAW is developed from the light it recorded; Lightroom's adjustments are not applied. |
| Simulate Film with Lightroom Adjustments | A full-size 16-bit copy of each photo with its Lightroom adjustments and crop. |
| Convert Negative | Each scan's own file, as a scanned negative. |

Edit a photo in Fotufilm Desktop, then choose **Export…** in the toolbar. The dialog starts on
**Export To: Lightroom Classic**; **File → Export to Lightroom Classic** (Command-S) does the
same without the dialog. Fotufilm writes a 16-bit TIFF beside the original, named after it with
`-Fotufilm`, and Lightroom Classic adds it to the catalogue stacked on the original. See the
[user guide](../docs/documentation.html#lightroom-classic) for the details.

## How it works

The plugin is Lua source in `Fotufilm.lrplugin`; `RoundTrip.lua` holds the logic.

1. It writes a request, a JSON file with the extension `.fotufilmroundtrip`, among the
   temporary files. The request names each photo to open, the TIFF its result goes to, and
   a file that marks the photo as closed.
2. It opens the request in Fotufilm Desktop. The editor's side is
   `flutter/lib/model/round_trip.dart`.
3. It waits. A result that exists is finished, because Fotufilm writes it under another
   name and moves it into place. A photo closed without being exported leaves its closed
   marker, which ends the wait for it.
4. It adds each result to the catalogue, stacked on its original, and copies the original's
   rating, flag, colour label, title, caption, copyright and keywords.

Fotufilm never writes over a file that was there before the request; the plugin chooses a
name nothing has.

## Build and test

```sh
lightroom/build.sh          # build/lightroom/Fotufilm.lrplugin, with the app's version
lightroom/build.sh --test   # runs the round trip against a stand-in for Lightroom
```

The test needs LuaJIT or Lua 5.1 (`brew install luajit`). It runs the plugin's own files over
real files in a temporary folder, with Lightroom's SDK and Fotufilm stood in for, so it
checks the plugin's logic and not Lightroom Classic itself.
