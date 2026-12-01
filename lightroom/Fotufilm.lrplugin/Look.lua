-- Saved Fotufilm look files (.fotufilmlook) and the headless Fotufilm Desktop session that
-- applies a look across a batch of photos or an Export post-process action.
--
-- A look file is JSON exported from Fotufilm Desktop under Presets › Export Look…
-- (flutter/lib/model/edit_settings.dart):
--
--   { "format": "fotufilm-look", "version": 1,
--     "presets": [ { "name": "…", "settings": { "sections": […], "edit": {…} } } ] }
--
-- A streaming export session starts Fotufilm Desktop once out of sight (`--panel=<request>`) with
-- `"mode": "export"` and `"look": {"path": …, "preset": …}`, then sends one `{"develop": …}`
-- command per photo and `{"close": true}` when done (flutter/lib/model/panel_session.dart).
local LrDialogs = import 'LrDialogs'
local LrFileUtils = import 'LrFileUtils'
local LrPathUtils = import 'LrPathUtils'
local LrTasks = import 'LrTasks'

local Json = require 'Json'
local RoundTrip = require 'RoundTrip'

local Look = {}

local startSeconds, exportSeconds = 90, 300
local tick = 0.05
local nameLimit = 100

-- The time in seconds, and whether a process id is still running; tests may substitute either.
Look.clock = os.time
local function now() return Look.clock() end

function Look.processAlive(pid)
  if type(pid) ~= 'number' or pid <= 0 then return true end
  return LrTasks.execute('/bin/kill -0 ' .. tostring(math.floor(pid))) == 0
end

local function plain(value)
  if value == Json.null then return nil end
  return value
end

local function tryWrite(path, text)
  local file = io.open(path, 'w')
  if not file then return false end
  file:write(text)
  file:close()
  return true
end

-- Reads and validates a .fotufilmlook file, matching flutter/lib/model/edit_settings.dart.
-- Answers `{ path, presets }`, where each preset is `{ name, stock, sections }`, or nil and a
-- plain reason when the file cannot be used.
function Look.read(path)
  if type(path) ~= 'string' or path == '' then
    return nil, 'Choose a Fotufilm look file (.fotufilmlook).'
  end
  if not LrFileUtils.exists(path) then
    return nil, 'The look file could not be found.'
  end
  local text = LrFileUtils.readFile(path)
  local data = text and Json.decode(text)
  if type(data) ~= 'table' or data.format ~= 'fotufilm-look' or type(data.presets) ~= 'table' then
    return nil, 'This file is not a Fotufilm look.'
  end
  if data.version ~= 1 then
    return nil, 'This look was saved by a newer version of Fotufilm.'
  end
  local presets = {}
  for _, entry in ipairs(data.presets) do
    local name = type(entry) == 'table' and type(entry.name) == 'string'
      and entry.name:match('^%s*(.-)%s*$') or ''
    if #name > nameLimit then name = name:sub(1, nameLimit) end
    local settings = type(entry) == 'table' and type(entry.settings) == 'table' and entry.settings
    local rawSections = settings and type(settings.sections) == 'table' and settings.sections
    local sectionCount = 0
    if rawSections then
      for _, section in ipairs(rawSections) do
        if type(section) == 'string' and section ~= '' then
          sectionCount = sectionCount + 1
        end
      end
    end
    local edit = settings and type(settings.edit) == 'table' and settings.edit
    if name == '' or sectionCount == 0 or not edit then
      return nil, 'This look file is damaged.'
    end
    local stock = plain(edit.stock)
    if stock ~= nil and type(stock) ~= 'string' then
      return nil, 'This look file is damaged.'
    end
    presets[#presets + 1] = { name = name, stock = stock, sections = sectionCount }
  end
  if #presets == 0 then
    return nil, 'This look file holds no presets.'
  end
  return { path = path, presets = presets }
end

-- Popup menu items for the presets inside `look`, plus the first preset's name.
function Look.presetItems(look)
  local items = {}
  for _, preset in ipairs(look.presets) do
    items[#items + 1] = { title = preset.name, value = preset.name }
  end
  return items, look.presets[1] and look.presets[1].name or ''
end

-- Exact lookup for `presetName` inside `look`. Returns nil if `presetName` is non-empty and not
-- found (never silently substitutes another preset).
function Look.findPreset(look, presetName)
  if type(presetName) ~= 'string' or presetName == '' then return look.presets[1] end
  for _, preset in ipairs(look.presets) do
    if preset.name == presetName then return preset end
  end
  return nil
end

-- The first preset in `look`, for UI defaults when no preset has been chosen yet.
function Look.defaultPreset(look)
  return look.presets[1]
end

-- A short line describing the selected preset in `look`.
function Look.summary(look, presetName)
  local preset = Look.findPreset(look, presetName)
  if not preset then return '' end
  local film = preset.stock and ('Film: ' .. preset.stock) or 'No film change'
  local count = preset.sections == 1 and '1 section' or (preset.sections .. ' sections')
  return film .. ' · ' .. count
end

-- Lets the user choose a .fotufilmlook file; returns its path or nil if cancelled.
function Look.chooseFile()
  local files = LrDialogs.runOpenPanel {
    title = 'Choose a Fotufilm Look',
    prompt = 'Choose',
    canChooseFiles = true,
    canChooseDirectories = false,
    allowsMultipleSelection = false,
    fileTypes = { 'fotufilmlook' },
  }
  return files and files[1] or nil
end

-- Starts one hidden copy of Fotufilm Desktop in streaming export mode for `options`:
--   { lookPath, preset, kind = 'film'|'negative', folder = optional, isCanceled = optional fn }
-- Keeps a background heartbeat running while open so blocking Lightroom calls (waitForRender,
-- catalogue writes) never starve the 30-second abandonment watchdog, and checks the child PID so
-- a crashed process fails immediately rather than waiting 300 seconds.
-- Returns a session with `develop(item, isCanceled)`, `cancel()` and `close()`, or nil and a
-- reason ('notInstalled', 'canceled', or a user-facing error message).
function Look.openSession(options)
  local folder = options.folder or RoundTrip.requestFolder()
  local sent, revision, lived, closed = 0, 0, nil, false
  local lastRaw, childPid = nil, nil
  local function path(name) return LrPathUtils.child(folder, name) end

  local function alive()
    if lived == now() then return end
    lived = now()
    tryWrite(path('alive'), tostring(lived))
  end

  local function send(command)
    sent = sent + 1
    local name = 'command-' .. sent .. '.json'
    if tryWrite(path(name .. '.writing'), Json.encode(command)) then
      LrFileUtils.move(path(name .. '.writing'), path(name))
    end
    return sent
  end

  local function readState()
    local file = path('state.json')
    if not LrFileUtils.exists(file) then return nil end
    local raw = LrFileUtils.readFile(file) or ''
    if raw == '' or raw == lastRaw then return nil end
    local state = Json.decode(raw)
    if type(state) ~= 'table' or type(state.revision) ~= 'number'
        or state.revision <= revision then
      return nil
    end
    lastRaw = raw
    revision = state.revision
    local pid = plain(state.pid)
    if type(pid) == 'number' and pid > 0 then childPid = pid end
    return state
  end

  local function close()
    if closed then return end
    closed = true
    send { close = true }
  end

  -- Writes an immediate `cancel` marker, sends `close`, and waits briefly for Fotufilm to abort
  -- any in-flight export so no orphan file appears after returning.
  local function cancel()
    tryWrite(path('cancel'), '1')
    close()
    if childPid then
      local began = now()
      while now() - began < 5 and Look.processAlive(childPid) do
        LrTasks.sleep(tick)
      end
    end
  end

  local request = path('Lightroom Classic.' .. RoundTrip.extension)
  local lookSpec = { path = options.lookPath }
  if options.preset and options.preset ~= '' then lookSpec.preset = options.preset end
  if not tryWrite(request, Json.encode {
    fotufilmRoundTrip = 1,
    sender = 'Lightroom Classic',
    kind = options.kind or 'film',
    mode = 'export',
    look = lookSpec,
    photos = Json.emptyArray,
  }) then
    return nil, 'Could not write the Fotufilm request file.'
  end

  alive()
  if not RoundTrip.open(request, true) then
    return nil, 'notInstalled'
  end

  -- Keep `alive` fresh in the background while the caller blocks in waitForRender / catalogue I/O.
  if LrTasks.startAsyncTask then
    LrTasks.startAsyncTask(function()
      while not closed do
        alive()
        LrTasks.sleep(1)
      end
    end)
  end

  local began, state = now(), nil
  while not state and now() - began < startSeconds do
    if options.isCanceled and options.isCanceled() then
      cancel()
      return nil, 'canceled'
    end
    alive()
    state = readState()
    if not state then LrTasks.sleep(0.1) end
  end
  if not state then
    cancel()
    return nil, 'Fotufilm Desktop did not answer. Update it and try again.'
  end
  local problem = plain(state.error)
  if problem or state.status == 'error' then
    close()
    return nil, problem or 'Fotufilm could not load the look file.'
  end

  local session = { folder = folder, request = request, look = plain(state.look) }

  function session.develop(item, isCanceled)
    if closed then return false, 'The Fotufilm session has closed.' end
    if childPid and not Look.processAlive(childPid) then
      closed = true
      return false, 'Fotufilm Desktop closed unexpectedly.'
    end
    local seq = send { develop = item }
    local asked, checkedPid = now(), now()
    while true do
      alive()
      local nextState = readState()
      if nextState and type(nextState.seq) == 'number' and nextState.seq >= seq then
        local err = plain(nextState.error)
        if err then return false, err end
        if not LrFileUtils.exists(item.result) then
          return false, (item.name or 'The photo') .. ' was not exported.'
        end
        return true
      end
      if isCanceled and isCanceled() then
        cancel()
        return false, 'canceled'
      end
      if childPid and now() - checkedPid >= 2 then
        checkedPid = now()
        if not Look.processAlive(childPid) then
          closed = true
          return false, 'Fotufilm Desktop closed unexpectedly.'
        end
      end
      if now() - asked > exportSeconds then
        cancel()
        return false, 'Fotufilm stopped answering while exporting ' .. (item.name or 'the photo') .. '.'
      end
      LrTasks.sleep(tick)
    end
  end

  session.cancel = cancel
  session.close = close
  return session
end

return Look
