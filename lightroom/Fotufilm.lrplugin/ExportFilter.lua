-- Lightroom Classic Export post-process filter (LrExportFilterProvider): applies a saved
-- Fotufilm look (.fotufilmlook) during Export, so Lightroom's Export presets, destination
-- folders, file naming, catalogue re-import, stacking and Publish Services all carry Fotufilm
-- film simulation automatically.
--
-- For Lightroom Adjustments input, upstream renditions are requested as uncompressed 16-bit
-- ProPhoto RGB TIFFs into a temporary folder and developed by one hidden Fotufilm Desktop
-- session directly into each rendition's chosen destination format (JPEG, TIFF, or PNG). For
-- Original File or Scanned Negative input, upstream rendering is skipped and the source file
-- is handed directly to Fotufilm so camera RAWs keep their full scene-referred highlight range.
local LrFileUtils = import 'LrFileUtils'
local LrPathUtils = import 'LrPathUtils'
local LrPrefs = import 'LrPrefs'
local LrView = import 'LrView'

local Look = require 'Look'
local RoundTrip = require 'RoundTrip'

local ExportFilter = {}

local supportedFormats = {
  JPEG = 'image/jpeg',
  TIFF = 'image/tiff',
  PNG = 'image/png',
}

ExportFilter.exportPresetFields = {
  { key = 'fotufilmLookPath', default = '' },
  { key = 'fotufilmLookPreset', default = '' },
  { key = 'fotufilmInput', default = 'adjusted' },
}

-- Maps Lightroom's export metadata settings to Fotufilm's metadata policy.
local function metadataPolicy(settings)
  local option = settings.LR_embeddedMetadataOption
  if option == 'copyrightOnly' or option == 'copyrightAndContactInfoOnly' then
    return 'strip'
  end
  if settings.LR_removeLocationMetadata then
    return 'preserveWithoutLocation'
  end
  return 'preserve'
end

-- Maps Lightroom's JPEG quality (0..1) to Fotufilm's 1..100 integer quality.
local function jpegQuality(settings)
  local q = tonumber(settings.LR_jpeg_quality)
  if not q then return 90 end
  if q <= 1 then q = q * 100 end
  return math.max(1, math.min(100, math.floor(q + 0.5)))
end

-- Maps Lightroom's pixel resize constraint to a long-edge limit when bypassing Lightroom's render.
local function resizeMaxEdge(settings)
  if not settings.LR_size_doConstrain then return nil end
  if settings.LR_size_units and settings.LR_size_units ~= 'pixels' then return nil end
  local w = tonumber(settings.LR_size_maxWidth) or 0
  local h = tonumber(settings.LR_size_maxHeight) or 0
  local edge = math.max(w, h)
  if edge >= 1 then return math.floor(edge + 0.5) end
  return nil
end

local function refreshDialog(propertyTable)
  local path = type(propertyTable.fotufilmLookPath) == 'string' and propertyTable.fotufilmLookPath or ''
  propertyTable.fotufilmLookFileName = path ~= '' and LrPathUtils.leafName(path) or 'No look selected'

  local look, err = Look.read(path)
  if look then
    local items, first = Look.presetItems(look)
    propertyTable.fotufilmLookPresets = items
    local found = Look.findPreset(look, propertyTable.fotufilmLookPreset)
    local nextPreset = found and found.name or first
    if propertyTable.fotufilmLookPreset ~= nextPreset then
      propertyTable.fotufilmLookPreset = nextPreset
    end
    propertyTable.fotufilmLookSummary = Look.summary(look, nextPreset)
    propertyTable.fotufilmLookError = nil
    local prefs = LrPrefs.prefsForPlugin()
    prefs.lastLookPath = path
    prefs.lastLookPreset = nextPreset
  else
    propertyTable.fotufilmLookPresets = {}
    propertyTable.fotufilmLookSummary =
      err .. ' Export looks from Fotufilm Desktop under Presets → Export Look…'
    propertyTable.fotufilmLookError = err
  end

  if not MAC_ENV then
    propertyTable.LR_cantExportBecause = 'Fotufilm Desktop is needed and runs on macOS.'
  elseif propertyTable.LR_format and not supportedFormats[propertyTable.LR_format] then
    propertyTable.LR_cantExportBecause =
      'Fotufilm supports JPEG, TIFF, and PNG exports. Choose one under File Settings.'
  elseif propertyTable.fotufilmLookError then
    propertyTable.LR_cantExportBecause = propertyTable.fotufilmLookError
  else
    propertyTable.LR_cantExportBecause = nil
  end
end

function ExportFilter.startDialog(propertyTable)
  if (propertyTable.fotufilmLookPath == nil or propertyTable.fotufilmLookPath == '') then
    local prefs = LrPrefs.prefsForPlugin()
    if type(prefs.lastLookPath) == 'string' and prefs.lastLookPath ~= ''
        and LrFileUtils.exists(prefs.lastLookPath) then
      propertyTable.fotufilmLookPath = prefs.lastLookPath
      if (propertyTable.fotufilmLookPreset == nil or propertyTable.fotufilmLookPreset == '')
          and type(prefs.lastLookPreset) == 'string' then
        propertyTable.fotufilmLookPreset = prefs.lastLookPreset
      end
    end
  end
  propertyTable:addObserver('fotufilmLookPath', refreshDialog)
  propertyTable:addObserver('fotufilmLookPreset', refreshDialog)
  propertyTable:addObserver('LR_format', refreshDialog)
  refreshDialog(propertyTable)
end

function ExportFilter.sectionForFilterInDialog(f, propertyTable)
  local bind = LrView.bind
  return {
    title = 'Fotufilm',
    f:row {
      f:static_text { title = 'Look File:', alignment = 'right', width = LrView.share('fotufilm_filter_label') },
      f:static_text { title = bind('fotufilmLookFileName'), fill_horizontal = 1, truncation = 'middle' },
      f:push_button {
        title = 'Choose…',
        action = function()
          local chosen = Look.chooseFile()
          if chosen then
            propertyTable.fotufilmLookPath = chosen
            local prefs = LrPrefs.prefsForPlugin()
            prefs.lastLookPath = chosen
          end
        end,
      },
    },
    f:row {
      f:static_text { title = 'Preset:', alignment = 'right', width = LrView.share('fotufilm_filter_label') },
      f:popup_menu {
        value = bind('fotufilmLookPreset'),
        items = bind('fotufilmLookPresets'),
        enabled = bind {
          key = 'fotufilmLookPresets',
          transform = function(items) return type(items) == 'table' and #items > 0 end,
        },
        fill_horizontal = 1,
      },
    },
    f:row {
      f:static_text { title = 'Input:', alignment = 'right', width = LrView.share('fotufilm_filter_label') },
      f:popup_menu {
        value = bind('fotufilmInput'),
        items = {
          { title = 'Lightroom Adjustments (16-bit ProPhoto TIFF)', value = 'adjusted' },
          { title = 'Original File (RAW / Scene Light)', value = 'original' },
          { title = 'Scanned Negative (Original File)', value = 'negative' },
        },
        fill_horizontal = 1,
      },
    },
    f:row {
      f:static_text { title = '', width = LrView.share('fotufilm_filter_label') },
      f:static_text {
        title = bind('fotufilmLookSummary'),
        fill_horizontal = 1,
        height_in_lines = 2,
      },
    },
  }
end

function ExportFilter.postProcessRenderedPhotos(functionContext, filterContext)
  local settings = filterContext.propertyTable
  local input = settings.fotufilmInput or 'adjusted'
  local mimeType = supportedFormats[settings.LR_format or 'TIFF']
  local lookPath = settings.fotufilmLookPath or ''
  local lookPreset = settings.fotufilmLookPreset or ''

  local function failAll(reason)
    for sourceRendition, renditionToSatisfy in filterContext:renditions() do
      sourceRendition:skipRender()
      renditionToSatisfy:renditionIsDone(false, reason)
    end
  end

  if not MAC_ENV then
    failAll('Fotufilm Desktop is needed and runs on macOS.')
    return
  end
  if not mimeType then
    failAll('Fotufilm supports JPEG, TIFF, and PNG exports. Choose one under File Settings.')
    return
  end
  local look, lookErr = Look.read(lookPath)
  if not look then
    failAll(lookErr)
    return
  end
  local chosenPreset = Look.findPreset(look, lookPreset)
  local presetName = chosenPreset and chosenPreset.name or ''

  local folder = RoundTrip.requestFolder()
  local session, sessionErr = Look.openSession {
    lookPath = lookPath,
    preset = presetName,
    kind = input == 'negative' and 'negative' or 'film',
    folder = folder,
  }
  if not session then
    local message = sessionErr == 'notInstalled'
      and 'Fotufilm Desktop could not be opened. Install Fotufilm Desktop from fotufilm.com and open it once.'
      or tostring(sessionErr)
    failAll(message)
    return
  end
  if functionContext and functionContext.addCleanupHandler then
    functionContext:addCleanupHandler(function() session.close() end)
  end

  local quality = mimeType == 'image/jpeg' and jpegQuality(settings) or nil
  local metadata = metadataPolicy(settings)
  local maxEdge = input ~= 'adjusted' and resizeMaxEdge(settings) or nil
  local upstreamCount = 0

  local renditionOptions = {
    plugin = _PLUGIN,
    renditionsToSatisfy = filterContext.renditionsToSatisfy,
    filterSettings = function(renditionToSatisfy, exportSettings)
      if renditionToSatisfy.photo:getRawMetadata('isVideo') then return nil end
      if input == 'adjusted' then
        upstreamCount = upstreamCount + 1
        exportSettings.LR_format = 'TIFF'
        exportSettings.LR_tiff_compressionMethod = 'compressionMethod_None'
        exportSettings.LR_tiff_preserveTransparency = false
        exportSettings.LR_export_bitDepth = 16
        exportSettings.LR_export_colorSpace = 'ProPhotoRGB'
        exportSettings.LR_outputSharpeningOn = false
        return LrPathUtils.child(folder, 'upstream-' .. upstreamCount .. '.tif')
      end
      return nil
    end,
  }

  local stagedCount = 0
  for sourceRendition, renditionToSatisfy in filterContext:renditions(renditionOptions) do
    local photo = renditionToSatisfy.photo
    local destination = renditionToSatisfy.destinationPath
    local name = LrPathUtils.leafName(photo:getRawMetadata('path') or destination)

    if photo:getRawMetadata('isVideo') then
      local ok, pathOrMessage = sourceRendition:waitForRender()
      if not ok then renditionToSatisfy:renditionIsDone(false, pathOrMessage) end
    elseif input == 'original' or input == 'negative' then
      sourceRendition:skipRender()
      local sourcePath = photo:getRawMetadata('path')
      if not sourcePath or not LrFileUtils.exists(sourcePath) then
        renditionToSatisfy:renditionIsDone(false, name .. ' is missing or offline.')
      else
        local ok, problem = session.develop {
          source = sourcePath,
          result = destination,
          name = name,
          negative = input == 'negative',
          type = mimeType,
          quality = quality,
          metadata = metadata,
          maxEdge = maxEdge,
          overwrite = true,
        }
        if ok then
          renditionToSatisfy:renditionIsDone(true)
        else
          renditionToSatisfy:renditionIsDone(false, problem)
        end
      end
    else
      local ok, pathOrMessage = sourceRendition:waitForRender()
      if not ok then
        renditionToSatisfy:renditionIsDone(false, pathOrMessage)
      else
        local sourcePath = pathOrMessage
        local cleanupSource = sourcePath ~= destination
        if sourcePath == destination then
          -- Some hosts ignore filterSettings's temp path; stage the input aside so source ~= result.
          stagedCount = stagedCount + 1
          local ext = LrPathUtils.extension(sourcePath)
          if not ext or ext == '' then ext = 'tif' end
          local staged = LrPathUtils.child(folder, 'staged-' .. stagedCount .. '.' .. ext)
          LrFileUtils.move(sourcePath, staged)
          sourcePath = staged
          cleanupSource = true
        end
        local developed, problem = session.develop {
          source = sourcePath,
          result = destination,
          name = name,
          negative = false,
          type = mimeType,
          quality = quality,
          metadata = metadata,
          overwrite = true,
        }
        if cleanupSource and LrFileUtils.exists(sourcePath) then
          LrFileUtils.delete(sourcePath)
        end
        if developed then
          renditionToSatisfy:renditionIsDone(true)
        else
          renditionToSatisfy:renditionIsDone(false, problem)
        end
      end
    end
  end

  session.close()
end

return ExportFilter
