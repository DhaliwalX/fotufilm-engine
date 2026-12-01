-- Batch apply a saved Fotufilm look (.fotufilmlook) across selected Library photos without
-- opening Fotufilm Desktop interactively. Each developed 16-bit TIFF is written beside its
-- original and added to the catalogue stacked on the original with its metadata copied.
local LrApplication = import 'LrApplication'
local LrBinding = import 'LrBinding'
local LrDialogs = import 'LrDialogs'
local LrFileUtils = import 'LrFileUtils'
local LrFunctionContext = import 'LrFunctionContext'
local LrPathUtils = import 'LrPathUtils'
local LrPrefs = import 'LrPrefs'
local LrProgressScope = import 'LrProgressScope'
local LrView = import 'LrView'

local Look = require 'Look'
local RoundTrip = require 'RoundTrip'

local BatchLook = {}

-- Modal dialog to pick a .fotufilmlook file, preset (when a file holds several), and input path.
-- Returns `{ lookPath, preset, input }` or nil when cancelled.
local function chooseOptions(context, photoCount)
  local prefs = LrPrefs.prefsForPlugin()
  local props = LrBinding.makePropertyTable(context)
  props.lookPath = type(prefs.lastLookPath) == 'string' and prefs.lastLookPath or ''
  props.preset = type(prefs.lastLookPreset) == 'string' and prefs.lastLookPreset or ''
  props.input = type(prefs.lastLookInput) == 'string' and prefs.lastLookInput or 'original'
  props.presets = {}
  props.fileName = 'No look selected'
  props.summary = ''
  props.valid = false

  local function refresh()
    if props.lookPath ~= '' then
      props.fileName = LrPathUtils.leafName(props.lookPath)
    else
      props.fileName = 'No look selected'
    end
    local look, err = Look.read(props.lookPath)
    if look then
      local items, first = Look.presetItems(look)
      props.presets = items
      local found = Look.findPreset(look, props.preset) or Look.defaultPreset(look)
      props.preset = found and found.name or first
      props.summary = Look.summary(look, props.preset)
      props.valid = true
    else
      props.presets = {}
      props.preset = ''
      props.summary = err .. ' Export looks from Fotufilm Desktop under Presets → Export Look…'
      props.valid = false
    end
  end

  props:addObserver('lookPath', refresh)
  props:addObserver('preset', function()
    local look = Look.read(props.lookPath)
    if look then props.summary = Look.summary(look, props.preset) end
  end)
  refresh()

  local f = LrView.osFactory()
  local bind = LrView.bind
  local action = LrDialogs.presentModalDialog {
    title = photoCount == 1 and 'Apply Saved Fotufilm Look'
      or ('Apply Saved Fotufilm Look to ' .. photoCount .. ' Photos'),
    actionVerb = photoCount == 1 and 'Apply' or ('Apply to ' .. photoCount .. ' Photos'),
    actionBinding = {
      enabled = bind { key = 'valid', bind_to_object = props },
    },
    contents = f:column {
      bind_to_object = props,
      spacing = f:control_spacing(),
      f:row {
        f:static_text { title = 'Look File:', alignment = 'right', width = LrView.share('batch_label') },
        f:static_text { title = bind('fileName'), width = 280, truncation = 'middle' },
        f:push_button {
          title = 'Choose…',
          action = function()
            local chosen = Look.chooseFile()
            if chosen then props.lookPath = chosen end
          end,
        },
      },
      f:row {
        f:static_text { title = 'Preset:', alignment = 'right', width = LrView.share('batch_label') },
        f:popup_menu {
          value = bind('preset'),
          items = bind('presets'),
          enabled = bind('valid'),
          width = 360,
        },
      },
      f:row {
        f:static_text { title = 'Input:', alignment = 'right', width = LrView.share('batch_label') },
        f:popup_menu {
          value = bind('input'),
          items = {
            { title = 'Original Files (RAW / Scene Light)', value = 'original' },
            { title = 'Lightroom Adjustments (16-bit ProPhoto TIFF)', value = 'adjusted' },
            { title = 'Scanned Negatives (Original Files)', value = 'negative' },
          },
          width = 360,
        },
      },
      f:row {
        f:static_text { title = '', width = LrView.share('batch_label') },
        f:static_text { title = bind('summary'), width = 360, height_in_lines = 2 },
      },
    },
  }
  if action ~= 'ok' or not props.valid then return nil end

  prefs.lastLookPath = props.lookPath
  prefs.lastLookPreset = props.preset
  prefs.lastLookInput = props.input
  return { lookPath = props.lookPath, preset = props.preset, input = props.input }
end

function BatchLook.run()
  LrFunctionContext.postAsyncTaskWithContext('FotufilmBatchLook', function(context)
    LrDialogs.attachErrorDialogToFunctionContext(context)
    if not RoundTrip.supported() then return end

    local catalog = LrApplication.activeCatalog()
    local selected = catalog:getTargetPhotos()
    if #selected == 0 then
      LrDialogs.message('No photos selected', 'Select photos first.', 'info')
      return
    end

    local chosen = chooseOptions(context, #selected)
    if not chosen then return end

    local adjusted = chosen.input == 'adjusted'
    local negative = chosen.input == 'negative'
    local entries, skipped = RoundTrip.sendable(selected, adjusted)
    if #entries == 0 then
      LrDialogs.message('No photos were processed',
        #skipped > 0 and table.concat(skipped, '\n') or 'Select photos first.', 'info')
      return
    end

    local stagingFolder = adjusted and RoundTrip.requestFolder() or nil
    local session, progress
    local completed = false
    local cleaned = false

    local function cleanupTempCopies()
      if cleaned then return end
      cleaned = true
      for _, entry in ipairs(entries) do
        if entry.source ~= entry.original and LrFileUtils.exists(entry.source) then
          LrFileUtils.delete(entry.source)
        end
      end
      if stagingFolder and LrFileUtils.exists(stagingFolder) then
        LrFileUtils.delete(stagingFolder)
      end
    end

    if context and context.addCleanupHandler then
      context:addCleanupHandler(function()
        if session then
          if completed then session.close() else session.cancel() end
          session = nil
        end
        cleanupTempCopies()
        RoundTrip.release(entries)
        if progress then progress:done() end
      end)
    end

    for _, entry in ipairs(entries) do
      entry.result = RoundTrip.resultPath(entry.original)
    end

    progress = LrProgressScope {
      title = 'Applying ' .. (chosen.preset ~= '' and chosen.preset or 'Fotufilm Look'),
      functionContext = context,
    }
    progress:setCancelable(true)
    progress:setCaption('Starting Fotufilm…')

    local isCanceled = function() return progress:isCanceled() end
    local openedOnce, consecutiveDeaths = false, 0

    local function ensureSession()
      if session and not session.isClosed() then return session end
      session = nil
      local opened, err = Look.openSession {
        lookPath = chosen.lookPath,
        preset = chosen.preset,
        kind = negative and 'negative' or 'film',
        isCanceled = isCanceled,
      }
      if not opened then return nil, err end
      openedOnce = true
      session = opened
      return session
    end

    -- For Original/Negative inputs, open Fotufilm up front; for Adjusted input, stream one
    -- rendered 16-bit TIFF at a time so temp disk usage stays O(1) instead of the entire batch.
    if not adjusted then
      local opened, err = ensureSession()
      if not opened then
        completed = true
        progress:done()
        progress = nil
        cleanupTempCopies()
        RoundTrip.release(entries)
        if err == 'notInstalled' then
          RoundTrip.notInstalled()
        elseif err ~= 'canceled' then
          LrDialogs.message('Fotufilm could not apply the look', err, 'warning')
        end
        return
      end
    end

    local added, failed, uncatalogued = {}, {}, {}
    local startupErr = nil
    for index, entry in ipairs(entries) do
      if progress:isCanceled() then
        if session then session.cancel() end
        break
      end

      local skipEntry = false
      if adjusted then
        progress:setCaption('Rendering ' .. entry.name .. ' (' .. index .. ' of ' .. #entries .. ')')
        if session and not session.isClosed() then session.touch() end
        local rendered = RoundTrip.renderAdjusted({ entry }, stagingFolder, skipped)
        if #rendered == 0 then
          RoundTrip.releaseResult(entry.result)
          progress:setPortionComplete(index, #entries)
          skipEntry = true
        elseif progress:isCanceled() then
          if entry.source ~= entry.original and LrFileUtils.exists(entry.source) then
            LrFileUtils.delete(entry.source)
          end
          if session then session.cancel() end
          break
        end
      end

      if not skipEntry then
        local activeSession, openErr = ensureSession()
        if not activeSession then
          if entry.source ~= entry.original and LrFileUtils.exists(entry.source) then
            LrFileUtils.delete(entry.source)
          end
          if not openedOnce then
            startupErr = openErr
          elseif openErr ~= 'canceled' then
            local remaining = #entries - index + 1
            failed[#failed + 1] = tostring(openErr) .. ' (' .. remaining .. ' remaining photo'
              .. (remaining == 1 and '' or 's') .. ' not processed.)'
          end
          break
        end

        progress:setCaption('Developing ' .. entry.name .. ' (' .. index .. ' of ' .. #entries .. ')')
        local ok, problem, sessionDead = activeSession.develop({
          source = entry.source,
          result = entry.result,
          name = entry.name,
          negative = negative,
          type = 'image/tiff',
          metadata = 'preserve',
          overwrite = false,
        }, isCanceled)
        if entry.source ~= entry.original and LrFileUtils.exists(entry.source) then
          LrFileUtils.delete(entry.source)
        end
        if ok then
          consecutiveDeaths = 0
          local photo = RoundTrip.bringBack(catalog, entry)
          if photo then added[#added + 1] = photo else uncatalogued[#uncatalogued + 1] = entry.result end
          RoundTrip.releaseResult(entry.result)
        elseif problem == 'canceled' then
          break
        else
          failed[#failed + 1] = entry.name .. ': ' .. tostring(problem)
          RoundTrip.releaseResult(entry.result)
          if sessionDead then
            session = nil
            consecutiveDeaths = consecutiveDeaths + 1
            if consecutiveDeaths >= 2 then
              local remaining = #entries - index
              if remaining > 0 then
                failed[#failed + 1] = remaining .. ' remaining photo'
                  .. (remaining == 1 and '' or 's') .. ' were not processed after Fotufilm stopped repeatedly.'
              end
              break
            end
          end
        end
        progress:setPortionComplete(index, #entries)
      end
    end

    completed = true
    if session then
      session.close()
      session = nil
    end
    cleanupTempCopies()
    RoundTrip.release(entries)
    progress:done()
    progress = nil

    if startupErr then
      if startupErr == 'notInstalled' then
        RoundTrip.notInstalled()
      elseif startupErr ~= 'canceled' then
        LrDialogs.message('Fotufilm could not apply the look', startupErr, 'warning')
      end
      return
    end

    if #added > 0 then catalog:setSelectedPhotos(added[1], added) end
    if #skipped > 0 then
      LrDialogs.message('Some photos were skipped', table.concat(skipped, '\n'), 'info')
    end
    if #failed > 0 then
      LrDialogs.message('Some photos were not exported', table.concat(failed, '\n'), 'warning')
    end
    if #uncatalogued > 0 then
      LrDialogs.message('Some photos from Fotufilm were not added to the catalogue',
        'They are saved beside their originals:\n' .. table.concat(uncatalogued, '\n'), 'warning')
    end
  end)
end

return BatchLook
