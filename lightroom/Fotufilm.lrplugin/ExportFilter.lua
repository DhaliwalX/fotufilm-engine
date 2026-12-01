-- Lightroom Classic Export post-process filter (LrExportFilterProvider): applies a saved
-- Fotufilm look (.fotufilmlook) during Export, so Lightroom's Export presets, destination
-- folders, file naming, catalogue re-import, stacking and Publish Services can apply Fotufilm
-- film simulation automatically.
--
-- For Lightroom Adjustments input, upstream renditions are requested as uncompressed 16-bit
-- ProPhoto RGB TIFFs into a temporary folder and developed by one hidden Fotufilm Desktop
-- session directly into each rendition's chosen destination format (JPEG, TIFF, or PNG). For
-- Original File or Scanned Negative input, upstream renditions are redirected to a tiny 64px
-- temporary stub (so Lightroom never touches `destinationPath` and `skipRender()` is never
-- called inside the render loop) and the original file is handed directly to Fotufilm so camera
-- RAWs keep their full scene-referred highlight range.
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

local unsupportedResizeMessage =
  'Original/Negative input only supports Long Edge (or square W×H) pixel resizing. '
  .. 'Choose Long Edge in pixels under Image Sizing, or switch Input to Lightroom Adjustments.'

ExportFilter.exportPresetFields = {
  { key = 'fotufilmLookPath', default = '' },
  { key = 'fotufilmLookPreset', default = '' },
  { key = 'fotufilmInput', default = 'adjusted' },
}

-- Maps Lightroom's export metadata settings to Fotufilm's metadata policy:
-- - Adjusted mode: Lightroom has already applied `LR_embeddedMetadataOption` (including copyright,
--   contact, person, and camera info stripping) to the upstream 16-bit TIFF, so Fotufilm keeps
--   what Lightroom left (respecting `LR_removeLocationMetadata`) instead of stripping twice.
-- - Original/Negative mode: Fotufilm reads the raw source file directly, so any policy narrower
--   than 'all' maps to 'strip' to avoid leaking camera EXIF the user asked Lightroom to remove.
local function metadataPolicy(settings, input)
  if input == 'adjusted' then
    return settings.LR_removeLocationMetadata and 'preserveWithoutLocation' or 'preserve'
  end
  local option = settings.LR_embeddedMetadataOption
  if option == nil or option == 'all' then
    return settings.LR_removeLocationMetadata and 'preserveWithoutLocation' or 'preserve'
  end
  return 'strip'
end

-- Maps Lightroom's JPEG quality (0..1) to Fotufilm's 1..100 integer quality.
local function jpegQuality(settings)
  local q = tonumber(settings.LR_jpeg_quality)
  if not q then return 90 end
  if q <= 1 then q = q * 100 end
  return math.max(1, math.min(100, math.floor(q + 0.5)))
end

-- Maps Lightroom's pixel resize constraint to a long-edge limit when bypassing Lightroom's render.
-- Only exact long-edge pixel sizing (or a square width-and-height box) maps cleanly to `maxEdge`;
-- other resize modes (short edge, asymmetric box, megapixels, percentage, physical units) return
-- nil, true so both the Export dialog and non-interactive exports reject them cleanly rather than
-- silently exporting full size. Lightroom's own default for `LR_size_resizeType` is `'wh'`.
local function resizeMaxEdge(settings)
  if not settings.LR_size_doConstrain then return nil, false end
  if settings.LR_size_units and settings.LR_size_units ~= 'pixels' then return nil, true end
  local kind = settings.LR_size_resizeType or 'wh'
  local w = tonumber(settings.LR_size_maxWidth) or 0
  local h = tonumber(settings.LR_size_maxHeight) or 0
  if kind == 'longEdge' then
    local edge = math.max(w, h)
    if edge >= 1 then return math.floor(edge + 0.5), false end
    return nil, true
  end
  if kind == 'wh' and w >= 1 and w == h then
    return math.floor(w + 0.5), false
  end
  return nil, true
end

-- Tracks the last `LR_cantExportBecause` string we set per property table so we never clear a
-- block reason written by another export filter, and tracks which dialogs are currently active so
-- observers never re-assert a block after `endDialog`.
local ownedBlockReasons = setmetatable({}, { __mode = 'k' })
local activeDialogs = setmetatable({}, { __mode = 'k' })
local observedDialogs = setmetatable({}, { __mode = 'k' })

local function setBlockReason(propertyTable, reason)
  if reason then
    ownedBlockReasons[propertyTable] = reason
    propertyTable.LR_cantExportBecause = reason
  elseif ownedBlockReasons[propertyTable]
      and propertyTable.LR_cantExportBecause == ownedBlockReasons[propertyTable] then
    ownedBlockReasons[propertyTable] = nil
    propertyTable.LR_cantExportBecause = nil
  end
end

local function refreshDialog(propertyTable)
  if not activeDialogs[propertyTable] then return end
  local path = type(propertyTable.fotufilmLookPath) == 'string' and propertyTable.fotufilmLookPath or ''
  propertyTable.fotufilmLookFileName = path ~= '' and LrPathUtils.leafName(path) or 'No look selected'

  local input = propertyTable.fotufilmInput or 'adjusted'
  local maxEdge, unsupportedResize = nil, false
  if input ~= 'adjusted' then
    maxEdge, unsupportedResize = resizeMaxEdge(propertyTable)
  end

  local look, err = Look.read(path)
  if look then
    local items, first = Look.presetItems(look)
    propertyTable.fotufilmLookPresets = items
    local current = type(propertyTable.fotufilmLookPreset) == 'string'
      and propertyTable.fotufilmLookPreset or ''
    if current == '' then
      propertyTable.fotufilmLookPreset = first
      current = first
    end
    local found = Look.findPreset(look, current)
    if not found then
      propertyTable.fotufilmLookError =
        'The preset “' .. current .. '” is not in this look file. Choose another preset.'
      propertyTable.fotufilmLookSummary = propertyTable.fotufilmLookError
    else
      local summary = Look.summary(look, found.name)
      if unsupportedResize then
        summary = unsupportedResizeMessage
      elseif maxEdge and propertyTable.LR_size_doNotEnlarge == false then
        summary = summary .. ' · Long Edge limit never enlarges smaller photos.'
      end
      propertyTable.fotufilmLookSummary = summary
      propertyTable.fotufilmLookError = nil
      local prefs = LrPrefs.prefsForPlugin()
      prefs.lastLookPath = path
      prefs.lastLookPreset = found.name
    end
  else
    propertyTable.fotufilmLookPresets = {}
    propertyTable.fotufilmLookSummary =
      err .. ' Export looks from Fotufilm Desktop under Presets → Export Look…'
    propertyTable.fotufilmLookError = err
  end

  if not MAC_ENV then
    setBlockReason(propertyTable, 'Fotufilm Desktop is needed and runs on macOS.')
  elseif propertyTable.LR_format and not supportedFormats[propertyTable.LR_format] then
    setBlockReason(propertyTable,
      'Fotufilm supports JPEG, TIFF, and PNG exports. Choose one under File Settings.')
  elseif propertyTable.fotufilmLookError then
    setBlockReason(propertyTable, propertyTable.fotufilmLookError)
  elseif unsupportedResize then
    setBlockReason(propertyTable, unsupportedResizeMessage)
  else
    setBlockReason(propertyTable, nil)
  end
end

function ExportFilter.startDialog(propertyTable)
  activeDialogs[propertyTable] = true
  if propertyTable.fotufilmLookPath == nil or propertyTable.fotufilmLookPath == '' then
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
  if not observedDialogs[propertyTable] then
    observedDialogs[propertyTable] = true
    for _, key in ipairs {
      'fotufilmLookPath', 'fotufilmLookPreset', 'fotufilmInput',
      'LR_format', 'LR_size_doConstrain', 'LR_size_resizeType', 'LR_size_units',
      'LR_size_maxWidth', 'LR_size_maxHeight', 'LR_size_doNotEnlarge',
    } do
      propertyTable:addObserver(key, refreshDialog)
    end
  end
  refreshDialog(propertyTable)
end

function ExportFilter.endDialog(propertyTable)
  activeDialogs[propertyTable] = nil
  setBlockReason(propertyTable, nil)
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
            local chosenLook = Look.read(chosen)
            local first = chosenLook and select(2, Look.presetItems(chosenLook)) or ''
            propertyTable.fotufilmLookPath = chosen
            propertyTable.fotufilmLookPreset = first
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

  -- Fails every downstream rendition before starting any upstream renders (never calls skipRender
  -- inside the rendering loop).
  local function failAll(reason)
    if type(filterContext.renditionsToSatisfy) == 'table' then
      for _, renditionToSatisfy in ipairs(filterContext.renditionsToSatisfy) do
        renditionToSatisfy:renditionIsDone(false, reason)
      end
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
  if not chosenPreset then
    failAll('The preset “' .. lookPreset .. '” was not found in '
      .. LrPathUtils.leafName(lookPath) .. '.')
    return
  end
  local presetName = chosenPreset.name

  local maxEdge, unsupportedResize = nil, false
  if input ~= 'adjusted' then
    maxEdge, unsupportedResize = resizeMaxEdge(settings)
    if unsupportedResize then
      failAll(unsupportedResizeMessage)
      return
    end
  end

  -- Lazily allocate staging and session folders so video-only exports leave nothing on disk, and
  -- track loop completion so Lightroom cancellation/abort always signals `session.cancel()`.
  local stagingFolder = nil
  local function ensureStagingFolder()
    if not stagingFolder then stagingFolder = RoundTrip.requestFolder() end
    return stagingFolder
  end

  local tempFiles = {}
  local session, sessionFailed = nil, nil
  local consecutiveDeaths = 0
  local completed = false
  local function trackTemp(path)
    if path then tempFiles[path] = true end
  end
  local function deleteTemp(path)
    if not path then return end
    tempFiles[path] = nil
    if LrFileUtils.exists(path) then LrFileUtils.delete(path) end
  end
  local function removeFolder(dir)
    if dir and LrFileUtils.exists(dir) then LrFileUtils.delete(dir) end
  end

  if functionContext and functionContext.addCleanupHandler then
    functionContext:addCleanupHandler(function()
      if session then
        local sessionFolder = session.folder
        if completed then
          session.close()
          if session.waitExit(2) then removeFolder(sessionFolder) end
        else
          session.cancel()
          if session.waitExit(1) then removeFolder(sessionFolder) end
        end
        session = nil
      end
      for path in pairs(tempFiles) do
        if LrFileUtils.exists(path) then LrFileUtils.delete(path) end
      end
      tempFiles = {}
      removeFolder(stagingFolder)
      stagingFolder = nil
    end)
  end

  -- Lazily starts Fotufilm on the first still photo, and transparently restarts a fresh session
  -- after an isolated crash/timeout so one poison file does not fail the rest of the batch (capped
  -- at 2 consecutive crashes without a success to avoid infinite respawn loops).
  local function ensureSession()
    if session and not session.isClosed() then return session end
    if session and session.isClosed() then
      if session.waitExit(1) then removeFolder(session.folder) end
      session = nil
    end
    if sessionFailed then return nil, sessionFailed end
    local opened, err = Look.openSession {
      lookPath = lookPath,
      preset = presetName,
      kind = input == 'negative' and 'negative' or 'film',
    }
    if not opened then
      sessionFailed = err == 'notInstalled'
        and 'Fotufilm Desktop could not be opened. Install Fotufilm Desktop from fotufilm.com and open it once.'
        or tostring(err)
      return nil, sessionFailed
    end
    session = opened
    return session
  end

  local function developPhoto(item)
    local activeSession, openErr = ensureSession()
    if not activeSession then return false, openErr end
    local ok, problem, sessionDead = activeSession.develop(item)
    if ok then
      consecutiveDeaths = 0
      return true
    end
    if sessionDead then
      if activeSession.waitExit(1) then removeFolder(activeSession.folder) end
      session = nil
      consecutiveDeaths = consecutiveDeaths + 1
      if consecutiveDeaths >= 2 then
        sessionFailed = tostring(problem)
      end
    end
    return false, problem
  end

  local quality = mimeType == 'image/jpeg' and jpegQuality(settings) or nil
  local metadata = metadataPolicy(settings, input)
  local upstreamCount = 0

  local renditionOptions = {
    plugin = _PLUGIN,
    renditionsToSatisfy = filterContext.renditionsToSatisfy,
    filterSettings = function(renditionToSatisfy, exportSettings)
      if renditionToSatisfy.photo:getRawMetadata('isVideo') then return nil end
      upstreamCount = upstreamCount + 1
      local dir = ensureStagingFolder()
      if input == 'adjusted' then
        exportSettings.LR_format = 'TIFF'
        exportSettings.LR_tiff_compressionMethod = 'compressionMethod_None'
        exportSettings.LR_tiff_preserveTransparency = false
        exportSettings.LR_export_bitDepth = 16
        exportSettings.LR_export_colorSpace = 'ProPhotoRGB'
        exportSettings.LR_outputSharpeningOn = false
        local path = LrPathUtils.child(dir, 'upstream-' .. upstreamCount .. '.tif')
        trackTemp(path)
        return path
      end
      -- Original/Negative input: redirect upstream render to a tiny throwaway stub so Lightroom
      -- never writes onto `destinationPath` and `skipRender()` is never called mid-loop.
      exportSettings.LR_format = 'JPEG'
      exportSettings.LR_jpeg_quality = 0.1
      exportSettings.LR_size_doConstrain = true
      exportSettings.LR_size_resizeType = 'longEdge'
      exportSettings.LR_size_units = 'pixels'
      exportSettings.LR_size_maxWidth = 64
      exportSettings.LR_size_maxHeight = 64
      exportSettings.LR_outputSharpeningOn = false
      exportSettings.LR_embeddedMetadataOption = 'copyrightOnly'
      local stub = LrPathUtils.child(dir, 'stub-' .. upstreamCount .. '.jpg')
      trackTemp(stub)
      return stub
    end,
  }

  local stagedCount = 0
  for sourceRendition, renditionToSatisfy in filterContext:renditions(renditionOptions) do
    if session and not session.isClosed() then session.touch() end
    local photo = renditionToSatisfy.photo
    local destination = renditionToSatisfy.destinationPath
    local name = LrPathUtils.leafName(photo:getRawMetadata('path') or destination)

    if photo:getRawMetadata('isVideo') then
      local ok, pathOrMessage = sourceRendition:waitForRender()
      -- Lightroom Classic can return (false, nil) from waitForRender() on videos even when the
      -- video exported cleanly; only tolerate that quirk when no error reason was returned and
      -- the exported video exists.
      if not ok then
        local harmlessQuirk = (pathOrMessage == nil or pathOrMessage == '')
          and LrFileUtils.exists(destination)
        if not harmlessQuirk then
          renditionToSatisfy:renditionIsDone(false, pathOrMessage or 'Video export failed.')
        end
      end
    elseif input == 'original' or input == 'negative' then
      local _, stubPath = sourceRendition:waitForRender()
      if type(stubPath) == 'string' and stubPath ~= destination then deleteTemp(stubPath) end
      local sourcePath = photo:getRawMetadata('path')
      if not sourcePath or not LrFileUtils.exists(sourcePath) then
        renditionToSatisfy:renditionIsDone(false, name .. ' is missing or offline.')
      else
        local ok, problem = developPhoto {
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
        local stageErr = nil
        if sourcePath == destination then
          -- Fallback if the host ignored filterSettings's temp path (e.g. Export with Previous):
          -- stage the rendered file aside so source ~= result, checking move success.
          stagedCount = stagedCount + 1
          local ext = LrPathUtils.extension(sourcePath)
          if not ext or ext == '' then ext = 'tif' end
          local staged = LrPathUtils.child(ensureStagingFolder(), 'staged-' .. stagedCount .. '.' .. ext)
          local moved, moveErr = LrFileUtils.move(sourcePath, staged)
          if not moved then
            stageErr = 'Could not stage rendered file for Fotufilm: ' .. tostring(moveErr)
          else
            trackTemp(staged)
            sourcePath = staged
            cleanupSource = true
          end
        end
        if stageErr then
          renditionToSatisfy:renditionIsDone(false, stageErr)
        else
          local developed, problem = developPhoto {
            source = sourcePath,
            result = destination,
            name = name,
            negative = false,
            type = mimeType,
            quality = quality,
            metadata = metadata,
            overwrite = true,
          }
          if cleanupSource then deleteTemp(sourcePath) end
          if developed then
            renditionToSatisfy:renditionIsDone(true)
          else
            renditionToSatisfy:renditionIsDone(false, problem)
          end
        end
      end
    end
  end

  completed = true
  if session then
    local sessionFolder = session.folder
    session.close()
    if session.waitExit(2) then removeFolder(sessionFolder) end
    session = nil
  end
  removeFolder(stagingFolder)
  stagingFolder = nil
end

return ExportFilter
