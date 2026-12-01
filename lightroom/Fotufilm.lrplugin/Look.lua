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

-- The time in seconds; tests substitute their own clock.
Look.clock = os.time
local function now() return Look.clock() end

local function plain(value)
  if value == Json.null then return nil end
  return value
end

local function write(path, text)
  local file = assert(io.open(path, 'w'))
  file:write(text)
  file:close()
end

-- Reads and validates a .fotufilmlook file. Answers `{ path, presets }`, where each preset is
-- `{ name, stock, sections }`, or nil and a plain reason when the file cannot be used.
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
    local settings = type(entry) == 'table' and type(entry.settings) == 'table' and entry.settings
    local sections = settings and type(settings.sections) == 'table' and settings.sections
    local edit = settings and type(settings.edit) == 'table' and settings.edit
    if name == '' or not sections or #sections == 0 or not edit then
      return nil, 'This look file is damaged.'
    end
    local stock = plain(edit.stock)
    if stock ~= nil and type(stock) ~= 'string' then
      return nil, 'This look file is damaged.'
    end
    presets[#presets + 1] = { name = name, stock = stock, sections = #sections }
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

-- Finds `presetName` in `look`, falling back to its first preset.
function Look.findPreset(look, presetName)
  for _, preset in ipairs(look.presets) do
    if preset.name == presetName then return preset end
  end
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
-- Returns a session with `develop(item, isCanceled)` and `close()`, or nil and a reason
-- ('notInstalled', 'canceled', or a user-facing error message).
function Look.openSession(options)
  local folder = options.folder or RoundTrip.requestFolder()
  local sent, revision, lived, closed = 0, 0, nil, false
  local function path(name) return LrPathUtils.child(folder, name) end

  local function alive()
    if lived == now() then return end
    lived = now()
    write(path('alive'), tostring(lived))
  end

  local function send(command)
    sent = sent + 1
    local name = 'command-' .. sent .. '.json'
    write(path(name .. '.writing'), Json.encode(command))
    LrFileUtils.move(path(name .. '.writing'), path(name))
    return sent
  end

  local function readState()
    local file = path('state.json')
    if not LrFileUtils.exists(file) then return nil end
    local state = Json.decode(LrFileUtils.readFile(file) or '')
    if type(state) ~= 'table' or type(state.revision) ~= 'number'
        or state.revision <= revision then
      return nil
    end
    revision = state.revision
    return state
  end

  local function close()
    if closed then return end
    closed = true
    send { close = true }
  end

  local request = path('Lightroom Classic.' .. RoundTrip.extension)
  local lookSpec = { path = options.lookPath }
  if options.preset and options.preset ~= '' then lookSpec.preset = options.preset end
  write(request, Json.encode {
    fotufilmRoundTrip = 1,
    sender = 'Lightroom Classic',
    kind = options.kind or 'film',
    mode = 'export',
    look = lookSpec,
    photos = {},
  })

  alive()
  if not RoundTrip.open(request, true) then
    return nil, 'notInstalled'
  end

  local began, state = now(), nil
  while not state and now() - began < startSeconds do
    if options.isCanceled and options.isCanceled() then
      close()
      return nil, 'canceled'
    end
    alive()
    state = readState()
    if not state then LrTasks.sleep(0.1) end
  end
  if not state then
    close()
    return nil, 'Fotufilm Desktop did not answer. Update it and try again.'
  end
  local problem = plain(state.error)
  if problem or state.status == 'error' then
    close()
    return nil, problem or 'Fotufilm could not load the look file.'
  end

  local session = { folder = folder, request = request, look = plain(state.look) }

  function session.develop(item, isCanceled)
    local seq = send { develop = item }
    local asked = now()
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
      if isCanceled and isCanceled() then return false, 'canceled' end
      if now() - asked > exportSeconds then
        return false, 'Fotufilm stopped answering while exporting ' .. (item.name or 'the photo') .. '.'
      end
      LrTasks.sleep(tick)
    end
  end

  session.close = close
  return session
end

return Look
