-- The round trip: the selected photos go to Fotufilm Desktop with a request that says what each
-- is and where its result belongs, and every photo Fotufilm saves comes into the catalogue,
-- stacked with the one it came from.
--
-- The request is a JSON file Fotufilm opens (flutter/lib/model/round_trip.dart reads it):
--
--   { "fotufilmRoundTrip": 1, "sender": "Lightroom Classic", "kind": "film" | "negative",
--     "photos": [ { "source": …, "result": …, "closed": …, "name": … } ] }
--
-- `source` is the file Fotufilm opens: the photo's own file, or a 16-bit copy with its Lightroom
-- adjustments. `result` is the TIFF Fotufilm writes beside the original when the photo is saved;
-- it appears whole, so a result that exists is finished. `closed` is an empty file Fotufilm
-- makes when the photo is closed without ever being saved, which ends the wait for it.
local LrApplication = import 'LrApplication'
local LrDialogs = import 'LrDialogs'
local LrExportSession = import 'LrExportSession'
local LrFileUtils = import 'LrFileUtils'
local LrFunctionContext = import 'LrFunctionContext'
local LrPathUtils = import 'LrPathUtils'
local LrProgressScope = import 'LrProgressScope'
local LrTasks = import 'LrTasks'

local Json = require 'Json'

local RoundTrip = {}

local extension = 'fotufilmroundtrip'
-- Requests, and the adjusted copies sent with them, are kept this long: Fotufilm reads a copy
-- again when its photo is reopened or saved a second time.
local keptSeconds = 14 * 24 * 60 * 60

-- Results promised to Fotufilm and not written yet, so two photos never share a name.
local reserved = {}

local function quoted(text)
  return "'" .. (text:gsub("'", "'\\''")) .. "'"
end

-- The Fotufilm that installed this plug-in (Application.lua, written by its installer), then
-- the released app and a build from source.
local function applications()
  local list = {}
  local found, installer = pcall(require, 'Application')
  if found and type(installer) == 'table' then list[#list + 1] = installer end
  list[#list + 1] = { identifier = 'com.muastudio.fotufilm' }
  list[#list + 1] = { identifier = 'com.muastudio.fotufilm.source' }
  return list
end

-- Opens the request in Fotufilm, starting it if need be. False when no Fotufilm answers. An
-- app is asked for where it is before by its identifier, which several copies can share.
-- `hidden` starts a copy of Fotufilm of the request's own, out of sight, to serve the panel in
-- Lightroom (Panel.lua); otherwise the request opens in the editor.
local function open(request, hidden)
  local function run(how, application)
    if hidden then
      return LrTasks.execute('/usr/bin/open -n -g ' .. how .. ' ' .. quoted(application)
        .. ' --args ' .. quoted('--panel=' .. request)) == 0
    end
    return LrTasks.execute(
      '/usr/bin/open ' .. how .. ' ' .. quoted(application) .. ' ' .. quoted(request)) == 0
  end
  for _, application in ipairs(applications()) do
    if application.path and LrFileUtils.exists(application.path)
        and run('-a', application.path) then
      return true
    end
    if application.identifier and run('-b', application.identifier) then return true end
  end
  return false
end

-- Where a photo's result goes: beside the original, as Edit In's copies are, under a name
-- nothing has.
local function resultPath(original)
  local folder = LrPathUtils.parent(original)
  local stem = LrPathUtils.removeExtension(LrPathUtils.leafName(original))
  local number = 1
  while true do
    local name = stem .. '-Fotufilm' .. (number > 1 and ('-' .. number) or '') .. '.tif'
    local path = LrPathUtils.child(folder, name)
    if not reserved[path] and not LrFileUtils.exists(path) then
      reserved[path] = true
      return path
    end
    number = number + 1
  end
end

-- A folder of this request's own among the temporary files, after clearing out old ones.
local function requestFolder()
  local root = LrPathUtils.child(LrPathUtils.getStandardFilePath('temp'), 'Fotufilm Round Trips')
  LrFileUtils.createAllDirectories(root)
  local now = os.time()
  for path in LrFileUtils.directoryEntries(root) do
    local made = tonumber(LrPathUtils.leafName(path):match('^(%d+)-'))
    if made and now - made > keptSeconds then LrFileUtils.delete(path) end
  end
  local folder
  repeat
    folder = LrPathUtils.child(root, string.format('%d-%06d', now, math.random(0, 999999)))
  until not LrFileUtils.exists(folder)
  LrFileUtils.createAllDirectories(folder)
  return folder
end

-- The photos that can go, and why the others cannot.
local function sendable(photos, adjusted)
  local entries, skipped, seen = {}, {}, {}
  for _, photo in ipairs(photos) do
    local original = photo:getRawMetadata('path')
    local name = LrPathUtils.leafName(original)
    local folder = LrPathUtils.parent(original)
    if photo:getRawMetadata('isVideo') then
      skipped[#skipped + 1] = name .. ' is a video.'
    elseif not folder or not LrFileUtils.exists(folder) then
      skipped[#skipped + 1] = name .. "'s folder is offline or unavailable."
    elseif not adjusted and not LrFileUtils.exists(original) then
      skipped[#skipped + 1] = name .. ' is missing or offline.'
    elseif not adjusted and seen[original] then
      skipped[#skipped + 1] = name
        .. ' is a virtual copy of an already selected file (use Lightroom Adjustments to include virtual copies separately).'
    else
      if not adjusted then seen[original] = true end
      entries[#entries + 1] = { photo = photo, original = original, name = name, source = original }
    end
  end
  return entries, skipped
end

-- Renders each photo with its Lightroom adjustments into `folder`: 16-bit ProPhoto RGB TIFFs,
-- full size, unsharpened, with their metadata. Photos that fail to render are skipped.
local function renderAdjusted(entries, folder, skipped)
  local byPhoto, photos = {}, {}
  for _, entry in ipairs(entries) do
    byPhoto[entry.photo] = entry
    photos[#photos + 1] = entry.photo
  end
  local session = LrExportSession {
    photosToExport = photos,
    exportSettings = {
      LR_exportServiceProvider = 'com.adobe.ag.export.file',
      LR_export_destinationType = 'specificFolder',
      LR_export_destinationPathPrefix = folder,
      LR_export_useSubfolder = false,
      LR_collisionHandling = 'rename',
      LR_renamingTokensOn = false,
      LR_format = 'TIFF',
      LR_tiff_compressionMethod = 'compressionMethod_None',
      LR_tiff_preserveTransparency = false,
      LR_export_bitDepth = 16,
      LR_export_colorSpace = 'ProPhotoRGB',
      LR_size_doConstrain = false,
      LR_outputSharpeningOn = false,
      LR_embeddedMetadataOption = 'all',
      LR_minimizeEmbeddedMetadata = false,
      LR_removeLocationMetadata = false,
      LR_useWatermark = false,
      LR_includeVideoFiles = false,
      LR_reimportExportedPhoto = false,
    },
  }
  session:doExportOnCurrentTask()
  local rendered = {}
  for _, rendition in session:renditions() do
    local entry = byPhoto[rendition.photo]
    local success, pathOrMessage = rendition:waitForRender()
    if entry and success then
      entry.source = pathOrMessage
      rendered[#rendered + 1] = entry
    elseif entry then
      skipped[#skipped + 1] = entry.name .. ' could not be rendered. ' .. tostring(pathOrMessage)
    end
  end
  return rendered
end

local function write(path, text)
  local file = assert(io.open(path, 'w'))
  file:write(text)
  file:close()
end

-- What the catalogue records of a photo beyond its file: carried to its result as Edit In
-- carries it to a copy. One field that cannot be set does not stop the others.
local function copyMetadata(from, to)
  for _, key in ipairs { 'rating', 'pickStatus' } do
    LrTasks.pcall(function()
      local value = from:getRawMetadata(key)
      if value ~= nil then to:setRawMetadata(key, value) end
    end)
  end
  for _, key in ipairs { 'label', 'title', 'caption', 'copyright' } do
    LrTasks.pcall(function()
      local value = from:getFormattedMetadata(key)
      if value and value ~= '' then to:setRawMetadata(key, value) end
    end)
  end
  LrTasks.pcall(function()
    for _, keyword in ipairs(from:getRawMetadata('keywords') or {}) do to:addKeyword(keyword) end
  end)
end

-- Adds a saved result to the catalogue, on top of the photo it came from in a stack. Where the
-- two cannot be stacked it is added on its own. Nil when the catalogue would not take it.
local function bringBack(catalog, entry)
  local photo
  local function add(stacked)
    catalog:withWriteAccessDo('Add Photo from Fotufilm', function()
      photo = catalog:findPhotoByPath(entry.result)
      if photo then return end
      if stacked then
        photo = catalog:addPhoto(entry.result, entry.photo, 'above')
      else
        photo = catalog:addPhoto(entry.result)
      end
    end, { timeout = 30 })
  end
  if not LrTasks.pcall(add, true) or not photo then LrTasks.pcall(add, false) end
  if not photo then return nil end
  -- A photo can be changed only once the write that added it is over, and as the catalogue
  -- then gives it.
  photo = catalog:findPhotoByPath(entry.result) or photo
  LrTasks.pcall(function()
    catalog:withWriteAccessDo('Copy Metadata to Fotufilm Photo', function()
      copyMetadata(entry.photo, photo)
    end, { timeout = 30 })
  end)
  return photo
end

local function waitingCaption(count)
  return count == 1 and 'In Fotufilm, choose Export to Lightroom Classic'
    or ('In Fotufilm, choose Export to Lightroom Classic · ' .. count .. ' photos to go')
end

-- Waits for Fotufilm: each result comes into the catalogue as it is saved, and a photo closed
-- unsaved is let go. Cancelling stops the wait; a photo saved later is beside its original.
local function collect(context, catalog, entries)
  local progress = LrProgressScope { title = 'Waiting for Fotufilm', functionContext = context }
  progress:setCancelable(true)
  local total, pending, added, failed = #entries, entries, {}, {}
  while #pending > 0 and not progress:isCanceled() do
    local waiting = {}
    for _, entry in ipairs(pending) do
      if LrFileUtils.exists(entry.result) then
        local photo = bringBack(catalog, entry)
        if photo then added[#added + 1] = photo else failed[#failed + 1] = entry.result end
        reserved[entry.result] = nil
      elseif LrFileUtils.exists(entry.closed) then
        reserved[entry.result] = nil
      else
        waiting[#waiting + 1] = entry
      end
    end
    pending = waiting
    progress:setPortionComplete(total - #pending, total)
    if #pending > 0 then
      progress:setCaption(waitingCaption(#pending))
      LrTasks.sleep(1)
    end
  end
  for _, entry in ipairs(pending) do reserved[entry.result] = nil end
  progress:done()
  if #added > 0 then catalog:setSelectedPhotos(added[1], added) end
  if #failed > 0 then
    LrDialogs.message('Some photos from Fotufilm were not added to the catalogue',
      'They are saved beside their originals:\n' .. table.concat(failed, '\n'), 'warning')
  end
end

-- Writes the request for the selected photos and answers `{ entries, folder, request }`, each
-- entry a photo with its `source`, `result` and `closed`; nil, having said why, when no photo
-- can go. options.kind: 'film' develops the photos on a film; 'negative' opens them as scanned
-- negatives. options.adjusted sends copies with their Lightroom adjustments, not the files.
-- options.picture is 'window' for a panel that leaves the picture to Fotufilm.
function RoundTrip.prepare(catalog, options)
  local entries, skipped = sendable(catalog:getTargetPhotos(), options.adjusted)
  local folder
  if #entries > 0 then
    folder = requestFolder()
    if options.adjusted then entries = renderAdjusted(entries, folder, skipped) end
  end
  if #entries == 0 then
    LrDialogs.message('No photos were sent to Fotufilm',
      #skipped > 0 and table.concat(skipped, '\n') or 'Select photos first.', 'info')
    return nil
  end

  local photos = {}
  for index, entry in ipairs(entries) do
    entry.result = resultPath(entry.original)
    entry.closed = LrPathUtils.child(folder, index .. '.closed')
    photos[index] = {
      source = entry.source, result = entry.result, closed = entry.closed, name = entry.name,
    }
  end
  local request = LrPathUtils.child(folder, 'Lightroom Classic.' .. extension)
  write(request, Json.encode {
    fotufilmRoundTrip = 1,
    sender = 'Lightroom Classic',
    kind = options.kind,
    temporarySources = options.adjusted == true,
    -- 'window' asks Fotufilm to show the photograph in a window of its own (Panel.lua).
    picture = options.picture,
    photos = photos,
  })
  if #skipped > 0 then
    LrDialogs.message('Some photos were not sent to Fotufilm', table.concat(skipped, '\n'), 'info')
  end
  return { entries = entries, folder = folder, request = request }
end

-- Lets go of one reserved result path, or every result promised for `entries`.
function RoundTrip.releaseResult(path)
  if path then reserved[path] = nil end
end

function RoundTrip.release(entries)
  for _, entry in ipairs(entries) do reserved[entry.result] = nil end
end

-- Says that no Fotufilm answered.
function RoundTrip.notInstalled()
  LrDialogs.message('Fotufilm Desktop could not be opened',
    'Install Fotufilm Desktop from fotufilm.com, open it once, then choose this again.',
    'warning')
end

RoundTrip.extension = extension
RoundTrip.requestFolder = requestFolder
RoundTrip.resultPath = resultPath
RoundTrip.sendable = sendable
RoundTrip.renderAdjusted = renderAdjusted
RoundTrip.open = open
RoundTrip.bringBack = bringBack

-- Says that this plug-in needs the Mac; true where it runs.
function RoundTrip.supported()
  if MAC_ENV then return true end
  LrDialogs.message('Fotufilm Desktop is needed',
    'This plug-in hands photos to Fotufilm Desktop, which runs on the Mac.', 'info')
  return false
end

-- Sends the selected photos to the Fotufilm editor and waits for what it exports.
function RoundTrip.run(options)
  LrFunctionContext.postAsyncTaskWithContext('Fotufilm', function(context)
    LrDialogs.attachErrorDialogToFunctionContext(context)
    if not RoundTrip.supported() then return end
    local catalog = LrApplication.activeCatalog()
    local prepared = RoundTrip.prepare(catalog, options)
    if not prepared then return end
    if not open(prepared.request) then
      RoundTrip.release(prepared.entries)
      RoundTrip.notInstalled()
      return
    end
    collect(context, catalog, prepared.entries)
  end)
end

return RoundTrip
