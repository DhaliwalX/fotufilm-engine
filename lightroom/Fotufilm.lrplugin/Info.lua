-- Fotufilm for Lightroom Classic. The first three commands open Fotufilm's controls and picture
-- in a panel in Lightroom (Panel.lua); Apply Saved Look runs a .fotufilmlook file across selected
-- photos (BatchLook.lua); the last two send the photos to the Fotufilm editor and bring back what
-- it exports (RoundTrip.lua). The Export post-process action (ExportFilter.lua) applies a saved
-- look during Lightroom Export.
local items = {
  { title = 'Simulate Film…', file = 'SimulateFilm.lua', enabledWhen = 'photosSelected' },
  {
    title = 'Simulate Film with Lightroom Adjustments…',
    file = 'SimulateFilmAdjusted.lua',
    enabledWhen = 'photosSelected',
  },
  { title = 'Convert Negative…', file = 'ConvertNegative.lua', enabledWhen = 'photosSelected' },
  { title = 'Apply Saved Look…', file = 'ApplySavedLook.lua', enabledWhen = 'photosSelected' },
  { title = 'Edit in Fotufilm Desktop', file = 'EditInFotufilm.lua', enabledWhen = 'photosSelected' },
  {
    title = 'Edit Negative in Fotufilm Desktop',
    file = 'EditNegativeInFotufilm.lua',
    enabledWhen = 'photosSelected',
  },
}

return {
  LrSdkVersion = 12.0,
  LrSdkMinimumVersion = 6.0,
  LrToolkitIdentifier = 'com.muastudio.fotufilm.lightroom',
  LrPluginName = 'Fotufilm',
  LrPluginInfoUrl = 'https://fotufilm.com/support.html',
  -- Library › Plug-in Extras and File › Plug-in Extras.
  LrLibraryMenuItems = items,
  LrExportMenuItems = items,
  -- Export › Post-Process Actions.
  LrExportFilterProvider = {
    title = 'Fotufilm',
    file = 'ExportFilter.lua',
    id = 'fotufilmExportFilter',
  },
  -- lightroom/build.sh writes the app's version here; a checkout's own copy stays at 0.
  VERSION = { major = 0, minor = 0, revision = 0, build = '0' },
}
