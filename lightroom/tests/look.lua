-- Runs Look.lua, BatchLook.lua, and ExportFilter.lua without Lightroom or Fotufilm:
-- `luajit lightroom/tests/look.lua` from the repository root (lightroom/build.sh --test does).
local plugin = arg[1] or 'lightroom/Fotufilm.lrplugin'
package.path = plugin .. '/?.lua;' .. package.path

local root = os.tmpname()
os.remove(root)
local function shell(command) return os.execute(command) end
local function quoted(text) return "'" .. text:gsub("'", "'\\''") .. "'" end
local function exists(path)
  if shell('test -d ' .. quoted(path)) == 0 then return 'directory' end
  if shell('test -f ' .. quoted(path)) == 0 then return 'file' end
  return false
end
local function read(path)
  local file = io.open(path)
  if not file then return nil end
  local text = file:read('*a')
  file:close()
  return text
end
local function write(path, text)
  local file = assert(io.open(path, 'w'))
  file:write(text or '')
  file:close()
end
shell('mkdir -p ' .. quoted(root .. '/Photos') .. ' ' .. quoted(root .. '/Exports')
  .. ' ' .. quoted(root .. '/Looks') .. ' ' .. quoted(root .. '/temp'))

local failures = 0
local function check(condition, what)
  if condition then return end
  failures = failures + 1
  io.stderr:write('FAILED: ' .. what .. '\n')
end
local function equal(actual, expected, what)
  check(actual == expected,
    what .. ': expected ' .. tostring(expected) .. ', got ' .. tostring(actual))
end

-- ── Lightroom stand-in ──────────────────────────────────────────────────────────────────────
local state, fotufilm
local pluginPrefs = {}

local function newPhoto(path, extra)
  local photo = { path = path, raw = extra or {}, formatted = {} }
  function photo:getRawMetadata(key)
    if key == 'path' then return self.path end
    return self.raw[key]
  end
  function photo:getFormattedMetadata(key) return self.formatted[key] end
  function photo:setRawMetadata(key, value) self.raw[key] = value end
  function photo:addKeyword(word)
    self.raw.keywords = self.raw.keywords or {}
    self.raw.keywords[#self.raw.keywords + 1] = word
  end
  return photo
end

local catalog = {}
function catalog:getTargetPhotos() return state.selected end
function catalog:findPhotoByPath(path) return state.catalogued[path] end
function catalog:withWriteAccessDo(_, action) action() return 'executed' end
function catalog:addPhoto(path, stackWith, position)
  assert(exists(path) == 'file', 'only a file that exists is added')
  local photo = newPhoto(path)
  photo.stackedWith, photo.position = stackWith, position
  state.catalogued[path] = photo
  return photo
end
function catalog:setSelectedPhotos(first, all) state.shown = { first = first, all = all } end

local function propertyTable()
  local values, observers = {}, {}
  local props = {}
  function props:addObserver(key, observer)
    observers[key] = observers[key] or {}
    table.insert(observers[key], observer)
  end
  return setmetatable(props, {
    __index = values,
    __newindex = function(self, key, value)
      if values[key] == value then return end
      values[key] = value
      for _, observer in ipairs(observers[key] or {}) do observer(self, key, value) end
    end,
  })
end

local factory = setmetatable({}, {
  __index = function(_, kind)
    return function(_, arguments)
      if type(arguments) ~= 'table' then return kind end
      arguments.kind = kind
      return arguments
    end
  end,
})

local function find(view, kind, found)
  found = found or {}
  if type(view) ~= 'table' then return found end
  if view.kind == kind then found[#found + 1] = view end
  for _, child in ipairs(view) do find(child, kind, found) end
  return found
end

local modules = {
  LrApplication = { activeCatalog = function() return catalog end },
  LrBinding = {
    makePropertyTable = function()
      local p = propertyTable()
      state.props = p
      return p
    end,
  },
  LrDialogs = {
    attachErrorDialogToFunctionContext = function() end,
    message = function(title, detail) state.messages[#state.messages + 1] = { title, detail } end,
    runOpenPanel = function(args)
      state.openPanels[#state.openPanels + 1] = args
      return state.chosenFiles
    end,
    presentModalDialog = function(args)
      state.modal = args
      if state.onModal then state.onModal(args, state.props) end
      return state.modalResult or 'ok'
    end,
  },
  LrExportSession = function(args)
    state.exportSessions[#state.exportSessions + 1] = args
    if state.onExportSession then state.onExportSession(args) end
    local rendered = {}
    return {
      doExportOnCurrentTask = function()
        local folder = args.exportSettings.LR_export_destinationPathPrefix
        for index, photo in ipairs(args.photosToExport) do
          state.adjustedRenderSeq = (state.adjustedRenderSeq or 0) + 1
          local path = folder .. '/adjusted-' .. state.adjustedRenderSeq .. '.tif'
          write(path, 'adjusted 16-bit tiff')
          state.adjustedPaths[#state.adjustedPaths + 1] = path
          rendered[index] = {
            photo = photo,
            waitForRender = function() return true, path end,
          }
        end
      end,
      renditions = function()
        local i = 0
        return function()
          i = i + 1
          if rendered[i] then return i, rendered[i] end
        end
      end,
    }
  end,
  LrFileUtils = {
    exists = exists,
    createAllDirectories = function(path) shell('mkdir -p ' .. quoted(path)) end,
    delete = function(path) shell('rm -rf ' .. quoted(path)) end,
    readFile = read,
    move = function(from, to)
      if state.moveReturnsNil then return nil, 'io error' end
      if state.moveFails then return false, 'permission denied' end
      return shell('mv ' .. quoted(from) .. ' ' .. quoted(to)) == 0
    end,
    directoryEntries = function(path)
      local listing = io.popen('ls ' .. quoted(path))
      local names = {}
      for name in listing:lines() do names[#names + 1] = path .. '/' .. name end
      listing:close()
      local index = 0
      return function()
        index = index + 1
        return names[index]
      end
    end,
  },
  LrFunctionContext = {
    postAsyncTaskWithContext = function(_, task)
      local handlers = {}
      local ctx = {
        addCleanupHandler = function(_, fn) handlers[#handlers + 1] = fn end,
      }
      local ok, err = pcall(task, ctx)
      for _, fn in ipairs(handlers) do fn() end
      if not ok then error(err, 0) end
    end,
  },
  LrPathUtils = {
    parent = function(path) return path:match('^(.*)/[^/]+$') end,
    leafName = function(path) return path:match('([^/]+)$') end,
    removeExtension = function(path) return (path:gsub('%.[^./]+$', '')) end,
    extension = function(path) return path:match('%.([^./]+)$') end,
    child = function(folder, name) return folder .. '/' .. name end,
    getStandardFilePath = function() return root .. '/temp' end,
  },
  LrPrefs = {
    prefsForPlugin = function() return pluginPrefs end,
  },
  LrProgressScope = function(args)
    local progress = { title = args.title, captions = {}, portion = 0 }
    state.progress = progress
    function progress:setCancelable(v) self.cancelable = v end
    function progress:isCanceled() return state.cancelAfter and state.developedCount >= state.cancelAfter end
    function progress:setPortionComplete(done, total) self.portion = done / total end
    function progress:setCaption(text) self.captions[#self.captions + 1] = text end
    function progress:done() self.finished = true end
    return progress
  end,
  LrTasks = {
    pcall = pcall,
    startAsyncTask = function(fn)
      state.asyncTasks = state.asyncTasks + 1
      state.lastAsyncTask = fn
      if state.runAsyncCoroutine then
        state.heartbeatCo = coroutine.create(fn)
      end
    end,
    execute = function(command)
      state.commands[#state.commands + 1] = command
      if not state.installed then return 1 end
      local request = command:match("%-%-panel=(.-)'$")
      if request then fotufilm.start(request) end
      return 0
    end,
    sleep = function(seconds)
      if state.heartbeatCo and coroutine.running() == state.heartbeatCo then
        state.clock = state.clock + seconds
        coroutine.yield(seconds)
        return
      end
      state.clock = state.clock + seconds
      state.slept = state.slept + 1
      assert(state.slept < 5000, 'waited too long')
      fotufilm.work()
    end,
  },
  LrView = {
    osFactory = function() return factory end,
    bind = function(key) return { bound = key } end,
    share = function(name) return { shared = name } end,
  },
}
function import(name) return assert(modules[name], 'no stand-in for ' .. name) end
MAC_ENV, WIN_ENV = true, false
_PLUGIN = {}

local Json = require 'Json'
local Look = require 'Look'
local BatchLook = require 'BatchLook'
local ExportFilter = require 'ExportFilter'
local Info = dofile(plugin .. '/Info.lua')
Look.clock = function() return math.floor(state.clock) end
Look.processAlive = function() return fotufilm.running == true end

-- ── Fotufilm export-session stand-in ────────────────────────────────────────────────────────
fotufilm = {}

local function writeState(body)
  fotufilm.revision = fotufilm.revision + 1
  body.revision = fotufilm.revision
  body.seq = fotufilm.seq
  body.pid = 4242
  write(fotufilm.folder .. '/state.json.writing', Json.encode(body))
  shell('mv ' .. quoted(fotufilm.folder .. '/state.json.writing') .. ' '
    .. quoted(fotufilm.folder .. '/state.json'))
end

function fotufilm.start(request)
  local folder = request:match('^(.*)/[^/]+$')
  fotufilm.folder = folder
  fotufilm.request = request
  fotufilm.requestRaw = read(request)
  fotufilm.requestBody = Json.decode(fotufilm.requestRaw)
  fotufilm.seq, fotufilm.revision = 0, 0
  fotufilm.taken, fotufilm.saved = {}, {}
  fotufilm.running = true
  fotufilm.ready = false
end

function fotufilm.work()
  if not fotufilm.running then return end
  if not fotufilm.ready then
    if not state.answers then return end
    fotufilm.ready = true
    if state.lookError then
      writeState { status = 'error', error = state.lookError, saved = {} }
      fotufilm.running = false
      return
    end
    writeState {
      status = 'ready',
      look = { name = fotufilm.requestBody.look and fotufilm.requestBody.look.preset or 'Default' },
      saved = {},
    }
    return
  end
  if exists(fotufilm.folder .. '/cancel') then
    fotufilm.canceled = true
    fotufilm.running = false
    return
  end
  local text = read(fotufilm.folder .. '/command-' .. (fotufilm.seq + 1) .. '.json')
  if not text then return end
  fotufilm.seq = fotufilm.seq + 1
  local command = assert(Json.decode(text))
  fotufilm.taken[#fotufilm.taken + 1] = command
  if command.close then
    fotufilm.running = false
  elseif command.develop then
    if state.crashOnDevelop or (state.crashOnName and command.develop.name == state.crashOnName) then
      fotufilm.running = false
      return
    end
    local item = command.develop
    state.developedCount = state.developedCount + 1
    if state.failOn and state.failOn[item.name] then
      writeState { status = 'ready', error = state.failOn[item.name], saved = {} }
    else
      write(item.result, 'developed:' .. item.type .. ':' .. item.source)
      fotufilm.saved[#fotufilm.saved + 1] = item.result
      writeState { status = 'ready', saved = { item.result } }
    end
  end
end

local function begin(selected)
  state = {
    selected = selected or {},
    catalogued = {},
    messages = {},
    commands = {},
    openPanels = {},
    exportSessions = {},
    adjustedPaths = {},
    asyncTasks = 0,
    slept = 0,
    clock = 0,
    developedCount = 0,
    installed = true,
    answers = true,
  }
end

-- ── Fixtures ────────────────────────────────────────────────────────────────────────────────
local photos = root .. '/Photos'
local exports = root .. '/Exports'
local looks = root .. '/Looks'
write(photos .. '/a.ARW', 'raw-a')
write(photos .. '/b.ARW', 'raw-b')
write(photos .. '/c.ARW', 'raw-c')
write(photos .. '/clip.MOV', 'video')

local lookPath = looks .. '/Gold.fotufilmlook'
write(lookPath, Json.encode {
  format = 'fotufilm-look',
  version = 1,
  presets = {
    {
      name = 'Warm Gold',
      settings = { sections = { 'filmStock', 'lightExposure' }, edit = { stock = 'gold200' } },
    },
    {
      name = 'Neutral Grade',
      settings = { sections = { 'lightGrade' }, edit = { stock = Json.null } },
    },
    {
      name = 'Normal Film',
      settings = { sections = { 'filmStock' }, edit = { stock = Json.null } },
    },
  },
})

local otherLookPath = looks .. '/Other.fotufilmlook'
write(otherLookPath, Json.encode {
  format = 'fotufilm-look',
  version = 1,
  presets = {
    {
      name = 'Only Other',
      settings = { sections = { 'filmStock' }, edit = { stock = 'gold200' } },
    },
  },
})

-- ── 1. Info.lua manifest & Json hardening checks ────────────────────────────────────────────
equal(Info.LrExportFilterProvider.file, 'ExportFilter.lua', 'ExportFilter is registered in Info.lua')
equal(Info.LrExportFilterProvider.id, 'fotufilmExportFilter', 'with a stable filter id')
local hasBatchMenu = false
for _, item in ipairs(Info.LrLibraryMenuItems) do
  if item.file == 'ApplySavedLook.lua' then hasBatchMenu = true end
end
check(hasBatchMenu, 'Apply Saved Look is registered in Library Plug-in Extras')
equal(Json.encode { photos = Json.emptyArray }, '{"photos":[]}', 'emptyArray encodes as []')
equal(Json.encode { x = 0 / 0, y = math.huge }, '{"x":null,"y":null}', 'nan and inf encode as null')

-- ── 2. Look.read validation & exact preset matching ─────────────────────────────────────────
do
  local parsed, err = Look.read(lookPath)
  check(parsed ~= nil and err == nil, 'valid .fotufilmlook parses cleanly')
  equal(#parsed.presets, 3, 'all three presets are read')
  equal(parsed.presets[1].name, 'Warm Gold', 'first preset name')
  equal(parsed.presets[1].stock, 'gold200', 'first preset film stock')
  equal(parsed.presets[2].stock, nil, 'null stock reads as nil')
  equal(Look.findPreset(parsed, 'Neutral Grade').name, 'Neutral Grade', 'exact preset lookup works')
  equal(Look.findPreset(parsed, 'Renamed Preset'), nil, 'stale preset name never falls back silently')
  equal(Look.summary(parsed, 'Warm Gold'), 'Film: gold200 · 2 sections', 'summary with film')
  equal(Look.summary(parsed, 'Neutral Grade'), 'Adjustments only (no film stock) · 1 section',
    'summary without film section is accurate')
  equal(Look.summary(parsed, 'Normal Film'), 'No film (Normal) · 1 section',
    'summary with filmStock=null says No film (Normal)')

  -- Non-ASCII preset names truncate at 100 UTF-16 code units (matching Dart), never mid-UTF-8 byte.
  local accented = string.rep('\195\169', 105) -- 105 'é' = 210 UTF-8 bytes, 105 UTF-16 units
  local utfLook = looks .. '/utf.fotufilmlook'
  write(utfLook, Json.encode {
    format = 'fotufilm-look',
    version = 1,
    presets = {
      { name = accented, settings = { sections = { 'filmStock' }, edit = { stock = 'gold200' } } },
    },
  })
  local utfParsed = assert(Look.read(utfLook))
  equal(utfParsed.presets[1].name, string.rep('\195\169', 100),
    'non-ASCII preset name truncates at 100 UTF-16 units without splitting UTF-8 characters')

  local bad, msg = Look.read('')
  check(bad == nil and msg:find('Choose a Fotufilm look', 1, true) ~= nil, 'empty path prompts to choose')
  bad, msg = Look.read(looks .. '/missing.fotufilmlook')
  check(bad == nil and msg:find('not be found', 1, true) ~= nil, 'missing file is reported')

  local notLook = looks .. '/other.json'
  write(notLook, '{"hello":true}')
  bad, msg = Look.read(notLook)
  check(bad == nil and msg:find('not a Fotufilm look', 1, true) ~= nil, 'non-look JSON is rejected')

  local newer = looks .. '/v2.fotufilmlook'
  write(newer, '{"format":"fotufilm-look","version":2,"presets":[]}')
  bad, msg = Look.read(newer)
  check(bad == nil and msg:find('newer version', 1, true) ~= nil, 'future version is rejected')

  local empty = looks .. '/empty.fotufilmlook'
  write(empty, '{"format":"fotufilm-look","version":1,"presets":[]}')
  bad, msg = Look.read(empty)
  check(bad == nil and msg:find('no presets', 1, true) ~= nil, 'empty presets list is rejected')
end

-- ── 3. BatchLook.run (Library -> Apply Saved Look…) ─────────────────────────────────────────
do
  local first = newPhoto(photos .. '/a.ARW', { rating = 4, keywords = { 'film' } })
  first.formatted.title = 'Sunset'
  local virtualCopy = newPhoto(photos .. '/a.ARW')
  local second = newPhoto(photos .. '/b.ARW')
  local video = newPhoto(photos .. '/clip.MOV', { isVideo = true })
  local offlineDrive = newPhoto('/Volumes/OfflineDrive/c.ARW')

  pluginPrefs = {}
  begin { first, virtualCopy, second, video, offlineDrive }
  state.chosenFiles = { lookPath }
  state.onModal = function(modal, props)
    equal(props.valid, false, 'Apply starts disabled before a look is chosen')
    equal(modal.actionBinding.enabled.bound.key, 'valid', 'actionBinding binds valid')
    equal(modal.actionBinding.enabled.bound.bind_to_object, props, 'against the dialog property table')
    local chooseBtn = find(modal.contents, 'push_button')[1]
    chooseBtn.action()
    equal(props.valid, true, 'choosing a valid look enables Apply')
    equal(props.preset, 'Warm Gold', 'first preset is selected by default')
    props.preset = 'Neutral Grade'
    props.input = 'original'
  end
  BatchLook.run()
  fotufilm.work()

  check(fotufilm.requestRaw:find('"photos":[]', 1, true) ~= nil, 'request encodes empty photos array as []')
  equal(fotufilm.requestBody.mode, 'export', 'batch look runs in streaming export mode')
  equal(fotufilm.requestBody.look.path, lookPath, 'passes the chosen look path')
  equal(fotufilm.requestBody.look.preset, 'Neutral Grade', 'passes the chosen preset')
  equal(state.asyncTasks, 1, 'starts background heartbeat task')
  equal(#fotufilm.taken, 3, 'two develops (virtual copy deduplicated) plus close')
  equal(fotufilm.taken[1].develop.source, photos .. '/a.ARW', 'original RAW sent directly')
  equal(fotufilm.taken[1].develop.overwrite, false, 'batch mode never overwrites existing files')
  equal(fotufilm.taken[3].close, true, 'session is closed cleanly')
  check(state.catalogued[photos .. '/a-Fotufilm.tif'] ~= nil, 'first TIFF added to catalogue')
  equal(state.catalogued[photos .. '/a-Fotufilm.tif'].stackedWith, first, 'stacked on original')
  equal(state.catalogued[photos .. '/a-Fotufilm.tif'].raw.rating, 4, 'rating copied')
  equal(state.catalogued[photos .. '/a-Fotufilm.tif'].raw.title, 'Sunset', 'title copied')
  check(state.catalogued[photos .. '/b-Fotufilm.tif'] ~= nil, 'second TIFF added to catalogue')
  equal(state.messages[1] and state.messages[1][1], 'Some photos were skipped', 'skips reported')
  check(state.messages[1][2]:find('virtual copy', 1, true) ~= nil, 'virtual copy skip explained')
  check(state.messages[1][2]:find('offline or unavailable', 1, true) ~= nil, 'offline folder skip explained')
  equal(pluginPrefs.lastLookPath, lookPath, 'look path remembered in prefs')
  equal(pluginPrefs.lastLookPreset, 'Neutral Grade', 'preset remembered in prefs')

  -- Lightroom adjustments stream ONE photo at a time (deleting temp 16-bit TIFF before rendering
  -- the next), and cancel after first photo cleans up temp files and writes cancel marker.
  begin { first, second }
  local prevDeletedBeforeNext = true
  state.onExportSession = function(args)
    equal(#args.photosToExport, 1, 'BatchLook adjusted streams one photo per LrExportSession')
    for _, prev in ipairs(state.adjustedPaths) do
      if exists(prev) then prevDeletedBeforeNext = false end
    end
  end
  state.onModal = function(_, props)
    equal(props.lookPath, lookPath, 'prefs prefill the look path')
    equal(props.preset, 'Neutral Grade', 'and preset')
    props.input = 'adjusted'
  end
  BatchLook.run()
  fotufilm.work()
  equal(#state.exportSessions, 2, 'streams adjusted renders one photo at a time')
  equal(state.exportSessions[1].exportSettings.LR_export_bitDepth, 16, '16-bit depth')
  equal(state.exportSessions[1].exportSettings.LR_export_colorSpace, 'ProPhotoRGB', 'ProPhoto RGB')
  check(prevDeletedBeforeNext, 'deletes previous temp adjusted TIFF before rendering the next photo')
  for _, tempPath in ipairs(state.adjustedPaths) do
    check(not exists(tempPath), 'temporary adjusted 16-bit TIFF cleaned up: ' .. tempPath)
  end

  -- Cancel after first photo in adjusted mode: cancel marker written, photo 2 never rendered.
  begin { first, second }
  state.cancelAfter = 1
  state.onModal = function(_, props) props.input = 'adjusted' end
  BatchLook.run()
  fotufilm.work()
  equal(#state.exportSessions, 1, 'cancelled batch never renders photo 2')
  check(exists(fotufilm.folder .. '/cancel') == 'file', 'cancel marker written on cancel')
  check(state.catalogued[photos .. '/a-Fotufilm-3.tif'] ~= nil, 'completed photo kept in catalogue')
  equal(state.catalogued[photos .. '/b-Fotufilm-3.tif'], nil, 'cancelled photo not written')

  -- Poison photo crashes Fotufilm on photo 1 -> session restarts cleanly and photo 2 succeeds.
  local third = newPhoto(photos .. '/c.ARW')
  begin { first, second }
  state.crashOnName = 'a.ARW'
  state.onModal = function(_, props) props.input = 'original' end
  BatchLook.run()
  fotufilm.work()
  equal(#state.commands, 2, 'restarts a fresh Fotufilm session after one poison-file crash')
  check(state.catalogued[photos .. '/b-Fotufilm-3.tif'] ~= nil,
    'photo 2 succeeds after session restart')
  equal(state.messages[1] and state.messages[1][1], 'Some photos were not exported', 'reports failed photo 1')

  -- Repeated crashes stop the batch after 2 consecutive deaths with one summary line.
  begin { first, second, third }
  state.crashOnDevelop = true
  state.onModal = function(_, props) props.input = 'original' end
  BatchLook.run()
  equal(#state.commands, 2, 'stops restarting after 2 consecutive crashes without a success')
  check(state.messages[1] and state.messages[1][2]:find('1 remaining photo', 1, true) ~= nil,
    'summarizes remaining photos instead of failing every photo individually')
end

-- ── 3b. Bounded dead-man's-switch heartbeat actually executes and stops on idle/close ───────
do
  begin()
  state.runAsyncCoroutine = true
  local oldMax = Look.heartbeatMaxIdle
  Look.heartbeatMaxIdle = 5
  local session = assert(Look.openSession { lookPath = lookPath, preset = 'Warm Gold' })
  check(state.heartbeatCo ~= nil, 'heartbeat coroutine created')
  -- Step heartbeat twice: refreshes alive while within heartbeatMaxIdle.
  assert(coroutine.resume(state.heartbeatCo))
  local alive1 = read(session.folder .. '/alive')
  assert(coroutine.resume(state.heartbeatCo))
  local alive2 = read(session.folder .. '/alive')
  check(alive1 ~= nil and alive2 ~= nil and alive2 ~= alive1,
    'heartbeat coroutine actively refreshes alive on disk')
  -- Advance clock past heartbeatMaxIdle with no caller touch -> dead-man's switch terminates task.
  state.clock = state.clock + 10
  assert(coroutine.resume(state.heartbeatCo))
  equal(coroutine.status(state.heartbeatCo), 'dead',
    'heartbeat dead-man switch terminates automatically when caller stalls')
  session.close()
  fotufilm.work()
  Look.heartbeatMaxIdle = oldMax
end

-- ── 4. ExportFilter dialog validation (including stale preset & other filter blocks) ────────
do
  pluginPrefs = {}
  begin()
  local props = propertyTable()
  props.fotufilmLookPath = ''
  props.fotufilmLookPreset = ''
  props.fotufilmInput = 'adjusted'
  props.LR_format = 'JPEG'
  ExportFilter.startDialog(props)
  check(props.LR_cantExportBecause ~= nil, 'blocks export when no look is selected')

  props.fotufilmLookPath = lookPath
  equal(props.LR_cantExportBecause, nil, 'allows JPEG export once a valid look is chosen')
  equal(props.fotufilmLookPreset, 'Warm Gold', 'defaults to first preset when empty')

  -- Stale preset name in a saved Export Preset blocks export instead of silently substituting.
  props.fotufilmLookPreset = 'Deleted Preset'
  check(props.LR_cantExportBecause and props.LR_cantExportBecause:find('Deleted Preset', 1, true) ~= nil,
    'blocks export when preset name is missing from look file')
  props.fotufilmLookPreset = 'Warm Gold'
  equal(props.LR_cantExportBecause, nil, 'clears block when valid preset chosen')

  -- Does not clear another filter's block reason.
  props.LR_cantExportBecause = 'Another filter requires attention.'
  props.fotufilmInput = 'original'
  equal(props.LR_cantExportBecause, 'Another filter requires attention.',
    'preserves another export filter block reason')
  props.LR_cantExportBecause = nil

  -- Unsupported resize on Original input blocks export (never silently exports full size).
  props.LR_size_doConstrain = true
  props.LR_size_units = 'pixels'
  props.LR_size_resizeType = 'shortEdge'
  props.LR_size_maxWidth = 1000
  check(props.LR_cantExportBecause and props.LR_cantExportBecause:find('Only supports Long Edge', 1, true) ~= nil
      or (props.LR_cantExportBecause and props.LR_cantExportBecause:find('Long Edge', 1, true) ~= nil),
    'blocks export when Original input uses unsupported shortEdge resize')
  -- Clear resize constraint before format checks.
  props.LR_size_doConstrain = false
  equal(props.LR_cantExportBecause, nil, 'clears resize block when constraint disabled')

  props.LR_format = 'PSD'
  check(props.LR_cantExportBecause and props.LR_cantExportBecause:find('JPEG, TIFF, and PNG', 1, true) ~= nil,
    'blocks unsupported PSD format')
  props.LR_format = 'PNG'
  equal(props.LR_cantExportBecause, nil, 'allows PNG export')

  MAC_ENV = false
  props.LR_format = 'TIFF'
  check(props.LR_cantExportBecause and props.LR_cantExportBecause:find('macOS', 1, true) ~= nil,
    'blocks export on non-macOS')
  MAC_ENV = true
  props.LR_format = 'JPEG'
  equal(props.LR_cantExportBecause, nil, 'clears block on macOS')

  -- Choose… button switching to a different look file with different preset names never blocks on the old preset.
  local section = ExportFilter.sectionForFilterInDialog(factory, props)
  equal(section.title, 'Fotufilm', 'Export dialog section is titled Fotufilm')
  equal(#find(section, 'popup_menu'), 2, 'has Preset and Input popup menus')
  state.chosenFiles = { otherLookPath }
  local chooseBtn = find(section, 'push_button')[1]
  chooseBtn.action()
  equal(props.fotufilmLookPath, otherLookPath, 'Choose… updates look path')
  equal(props.fotufilmLookPreset, 'Only Other', 'Choose… selects first preset of new look file')
  equal(props.LR_cantExportBecause, nil, 'Choose… does not leave stale preset block when switching look files')

  -- endDialog deactivates observers so later format changes never re-assert Fotufilm block reasons.
  ExportFilter.endDialog(props)
  props.LR_format = 'DNG'
  equal(props.LR_cantExportBecause, nil, 'observers do not re-assert block reason after endDialog')
end

-- ── 5. ExportFilter.postProcessRenderedPhotos ───────────────────────────────────────────────
local function makeFilterContext(settings, items, options)
  options = options or {}
  local ctx = {
    propertyTable = settings,
    renditionsToSatisfy = {},
    upstreamSettings = {},
    upstreamPaths = {},
    done = {},
    skipRenderCalled = false,
  }
  for idx, item in ipairs(items) do
    ctx.renditionsToSatisfy[idx] = {
      photo = item.photo,
      destinationPath = item.destinationPath,
      renditionIsDone = function(_, ok, msg)
        ctx.done[idx] = { ok = ok, message = msg }
      end,
    }
  end
  function ctx:renditions(renditionOptions)
    local i = 0
    return function()
      i = i + 1
      local item = items[i]
      if not item then return nil end
      if item.abortLoop then error('Lightroom canceled export') end
      local es = {}
      for k, v in pairs(settings) do es[k] = v end
      local upstreamPath = item.destinationPath
      if renditionOptions and renditionOptions.filterSettings then
        local override = renditionOptions.filterSettings(item, es)
        ctx.upstreamSettings[i] = es
        if override and not options.ignoreOverridePath then upstreamPath = override end
      end
      ctx.upstreamPaths[i] = upstreamPath
      local sourceRendition = {
        photo = item.photo,
        skipRender = function()
          ctx.skipRenderCalled = true
          error('skipRender() must not be called inside filterContext:renditions()')
        end,
        waitForRender = function()
          if item.videoNilQuirk then
            write(upstreamPath, 'video-bytes')
            return false, nil
          end
          if item.videoRealFailWithStale then
            write(upstreamPath, 'stale-old-video')
            return false, 'Disk full'
          end
          if item.upstreamFail then return false, item.upstreamFail end
          write(upstreamPath, 'lr-rendered')
          return true, upstreamPath
        end,
      }
      return sourceRendition, ctx.renditionsToSatisfy[i]
    end
  end
  return ctx
end

-- 5a. Adjusted JPEG export: upstream overridden to 16-bit ProPhoto TIFF, copyrightOnly NOT
-- double-stripped in Adjusted mode, temp & session folders cleaned up, video (false, nil) quirk
-- tolerated while real video error with stale file is NOT swallowed.
do
  local first = newPhoto(photos .. '/a.ARW')
  local videoOk = newPhoto(photos .. '/clip.MOV', { isVideo = true })
  local videoFail = newPhoto(photos .. '/clip.MOV', { isVideo = true })
  begin()
  local fc = makeFilterContext({
    fotufilmLookPath = lookPath,
    fotufilmLookPreset = 'Warm Gold',
    fotufilmInput = 'adjusted',
    LR_format = 'JPEG',
    LR_jpeg_quality = 0.85,
    LR_embeddedMetadataOption = 'copyrightOnly',
    LR_removeLocationMetadata = true,
  }, {
    { photo = first, destinationPath = exports .. '/a.jpg' },
    { photo = videoOk, destinationPath = exports .. '/clip.MOV', videoNilQuirk = true },
    { photo = videoFail, destinationPath = exports .. '/clip-fail.MOV', videoRealFailWithStale = true },
  })
  local cleanups = {}
  ExportFilter.postProcessRenderedPhotos({ addCleanupHandler = function(_, fn) cleanups[#cleanups + 1] = fn end }, fc)
  for _, fn in ipairs(cleanups) do fn() end
  fotufilm.work()

  equal(fc.skipRenderCalled, false, 'never calls skipRender inside renditions loop')
  equal(fc.upstreamSettings[1].LR_format, 'TIFF', 'upstream forced to TIFF for Lightroom adjustments')
  equal(fc.upstreamSettings[1].LR_export_bitDepth, 16, 'upstream forced to 16-bit')
  equal(fc.upstreamSettings[1].LR_export_colorSpace, 'ProPhotoRGB', 'upstream forced to ProPhotoRGB')
  equal(fc.upstreamSettings[1].LR_outputSharpeningOn, false, 'upstream sharpening disabled')
  check(not exists(fc.upstreamPaths[1]), 'temporary upstream TIFF is cleaned up')
  check(not exists(fotufilm.folder), 'session folder is removed after Fotufilm exits')
  equal(#fotufilm.taken, 2, '1 photo developed (videos bypassed) + close')
  equal(fotufilm.taken[1].develop.type, 'image/jpeg', 'writes final JPEG')
  equal(fotufilm.taken[1].develop.quality, 85, 'maps 0.85 JPEG quality to 85')
  equal(fotufilm.taken[1].develop.metadata, 'preserveWithoutLocation',
    'Adjusted mode keeps upstream-filtered copyright metadata instead of double-stripping')
  equal(fc.done[1] and fc.done[1].ok, true, 'JPEG rendition marked done')
  equal(fc.done[2], nil, 'video with (false, nil) quirk not falsely failed when file exists')
  equal(fc.done[3] and fc.done[3].ok, false, 'real video failure is NOT swallowed by stale destination file')
  equal(fc.done[3] and fc.done[3].message, 'Disk full', 'preserves real video error message')
  check(exists(exports .. '/a.jpg') == 'file', 'final JPEG exists at destinationPath')
  check(exists(exports .. '/clip.MOV') == 'file', 'video exported normally')

  -- Video-only export launches nothing and creates zero request folders.
  shell('rm -rf ' .. quoted(root .. '/temp/Fotufilm Round Trips'))
  begin()
  local fcVideoOnly = makeFilterContext({
    fotufilmLookPath = lookPath,
    fotufilmLookPreset = 'Warm Gold',
    fotufilmInput = 'adjusted',
    LR_format = 'JPEG',
  }, {
    { photo = videoOk, destinationPath = exports .. '/video-only.MOV' },
  })
  ExportFilter.postProcessRenderedPhotos({}, fcVideoOnly)
  equal(#state.commands, 0, 'video-only export never starts Fotufilm')
  check(not exists(root .. '/temp/Fotufilm Round Trips'), 'video-only export creates no request folder')
end

-- 5b. Adjusted export when host ignores filterSettings temp path (source == destination) + move nil/false failure.
do
  local first = newPhoto(photos .. '/a.ARW')
  begin()
  local fc = makeFilterContext({
    fotufilmLookPath = lookPath,
    fotufilmLookPreset = 'Warm Gold',
    fotufilmInput = 'adjusted',
    LR_format = 'TIFF',
  }, {
    { photo = first, destinationPath = exports .. '/same.tif' },
  }, { ignoreOverridePath = true })
  ExportFilter.postProcessRenderedPhotos({}, fc)
  fotufilm.work()

  check(fotufilm.taken[1].develop.source ~= exports .. '/same.tif', 'stages input aside when source == destination')
  check(not exists(fotufilm.taken[1].develop.source), 'staged temp file deleted afterwards')
  equal(fc.done[1] and fc.done[1].ok, true, 'rendition succeeds cleanly')

  -- Move returning `nil, err` surfaces cleanly (not just `false, err`).
  begin()
  state.moveReturnsNil = true
  local fcMoveFail = makeFilterContext({
    fotufilmLookPath = lookPath,
    fotufilmLookPreset = 'Warm Gold',
    fotufilmInput = 'adjusted',
    LR_format = 'TIFF',
  }, {
    { photo = first, destinationPath = exports .. '/same-fail.tif' },
  }, { ignoreOverridePath = true })
  ExportFilter.postProcessRenderedPhotos({}, fcMoveFail)
  equal(fcMoveFail.done[1] and fcMoveFail.done[1].ok, false, 'staging move returning nil fails rendition')
  check(fcMoveFail.done[1].message:find('io error', 1, true) ~= nil, 'reports nil-move error')
end

-- 5c. Original RAW input: redirects upstream to 64px temp stub (no skipRender!), strips EXIF
-- when policy is narrower than 'all', applies Long Edge / square W&H resize, rejects unsupported resize.
do
  local first = newPhoto(photos .. '/a.ARW')
  local second = newPhoto(photos .. '/b.ARW')
  local offline = newPhoto(photos .. '/missing.ARW')
  begin()
  local fc = makeFilterContext({
    fotufilmLookPath = lookPath,
    fotufilmLookPreset = 'Neutral Grade',
    fotufilmInput = 'original',
    LR_format = 'PNG',
    LR_size_doConstrain = true,
    LR_size_units = 'pixels',
    LR_size_resizeType = 'longEdge',
    LR_size_maxWidth = 2048,
    LR_size_maxHeight = 2048,
    LR_embeddedMetadataOption = 'allExceptCameraInfo',
  }, {
    { photo = first, destinationPath = exports .. '/raw.png' },
    { photo = offline, destinationPath = exports .. '/missing.png' },
  })
  ExportFilter.postProcessRenderedPhotos({}, fc)
  fotufilm.work()

  equal(fc.skipRenderCalled, false, 'Original input does not call skipRender mid-loop')
  equal(fc.upstreamSettings[1].LR_size_maxWidth, 64, 'upstream stub is tiny 64px JPEG')
  check(not exists(fc.upstreamPaths[1]), 'upstream stub deleted immediately')
  equal(fotufilm.taken[1].develop.source, photos .. '/a.ARW', 'passes RAW directly to Fotufilm')
  equal(fotufilm.taken[1].develop.type, 'image/png', 'writes PNG')
  equal(fotufilm.taken[1].develop.maxEdge, 2048, 'maps Long Edge pixel resize to maxEdge')
  equal(fotufilm.taken[1].develop.metadata, 'strip',
    'Original mode strips metadata for allExceptCameraInfo so camera EXIF is never leaked')
  equal(fc.done[1] and fc.done[1].ok, true, 'first rendition succeeds')
  equal(fc.done[2] and fc.done[2].ok, false, 'offline original fails rendition')
  check(fc.done[2].message:find('missing or offline', 1, true) ~= nil, 'with clear reason')

  -- Asymmetric W&H (even with nil LR_size_resizeType, which defaults to 'wh') is rejected cleanly
  -- instead of silently exporting full size.
  begin()
  local fcBox = makeFilterContext({
    fotufilmLookPath = lookPath,
    fotufilmLookPreset = 'Warm Gold',
    fotufilmInput = 'original',
    LR_format = 'JPEG',
    LR_size_doConstrain = true,
    LR_size_units = 'pixels',
    LR_size_maxWidth = 1920,
    LR_size_maxHeight = 1080,
  }, {
    { photo = first, destinationPath = exports .. '/box.jpg' },
  })
  ExportFilter.postProcessRenderedPhotos({}, fcBox)
  equal(#state.commands, 0, 'unsupported asymmetric W&H rejects before launching Fotufilm')
  equal(fcBox.done[1] and fcBox.done[1].ok, false, 'asymmetric W&H fails cleanly instead of silently exporting full size')

  -- Square W&H (nil LR_size_resizeType defaults to 'wh') succeeds with exact maxEdge.
  begin()
  local fcSquare = makeFilterContext({
    fotufilmLookPath = lookPath,
    fotufilmLookPreset = 'Warm Gold',
    fotufilmInput = 'original',
    LR_format = 'JPEG',
    LR_size_doConstrain = true,
    LR_size_units = 'pixels',
    LR_size_maxWidth = 1600,
    LR_size_maxHeight = 1600,
  }, {
    { photo = first, destinationPath = exports .. '/square.jpg' },
  })
  ExportFilter.postProcessRenderedPhotos({}, fcSquare)
  equal(fotufilm.taken[1].develop.maxEdge, 1600, 'square W&H maps cleanly to maxEdge')
  equal(fcSquare.done[1] and fcSquare.done[1].ok, true, 'square W&H succeeds')

  -- Stale preset fails all renditions BEFORE starting Fotufilm or rendering upstream.
  begin()
  local fcStale = makeFilterContext({
    fotufilmLookPath = lookPath,
    fotufilmLookPreset = 'Deleted Preset',
    fotufilmInput = 'original',
    LR_format = 'TIFF',
  }, {
    { photo = first, destinationPath = exports .. '/stale.tif' },
  })
  ExportFilter.postProcessRenderedPhotos({}, fcStale)
  equal(#state.commands, 0, 'stale preset never launches Fotufilm')
  equal(fcStale.done[1] and fcStale.done[1].ok, false, 'stale preset fails rendition')
  check(fcStale.done[1].message:find('Deleted Preset', 1, true) ~= nil, 'names the missing preset')

  -- Cancellation / abort mid-loop calls session.cancel() in cleanup (does NOT rely on undocumented
  -- filterContext.exportContext) and cleans up temp + session folders.
  begin()
  local fcCancel = makeFilterContext({
    fotufilmLookPath = lookPath,
    fotufilmLookPreset = 'Warm Gold',
    fotufilmInput = 'original',
    LR_format = 'TIFF',
  }, {
    { photo = first, destinationPath = exports .. '/before-cancel.tif' },
    { photo = second, destinationPath = exports .. '/after-cancel.tif', abortLoop = true },
  })
  local cancelCleanups = {}
  local okCancel = pcall(ExportFilter.postProcessRenderedPhotos,
    { addCleanupHandler = function(_, fn) cancelCleanups[#cancelCleanups + 1] = fn end }, fcCancel)
  equal(okCancel, false, 'abort unwinds postProcessRenderedPhotos')
  for _, fn in ipairs(cancelCleanups) do fn() end
  check(fotufilm.canceled == true, 'cleanup handler cancels Fotufilm session when loop does not complete')
  check(not exists(fotufilm.folder), 'cleanup removes session folder after cancel')

  -- Dead child process on photo 1 is detected in a few seconds and restarted cleanly for photo 2.
  begin()
  state.crashOnName = 'a.ARW'
  local fcCrash = makeFilterContext({
    fotufilmLookPath = lookPath,
    fotufilmLookPreset = 'Warm Gold',
    fotufilmInput = 'negative',
    LR_format = 'TIFF',
  }, {
    { photo = first, destinationPath = exports .. '/crash.tif' },
    { photo = second, destinationPath = exports .. '/recovered.tif' },
  })
  ExportFilter.postProcessRenderedPhotos({}, fcCrash)
  equal(fotufilm.requestBody.kind, 'negative', 'negative export starts session with kind=negative')
  equal(fotufilm.taken[1].develop.negative, true, 'develops photo as scanned negative')
  equal(fcCrash.done[1] and fcCrash.done[1].ok, false, 'dead child process fails poison photo 1')
  check(fcCrash.done[1].message:find('closed unexpectedly', 1, true) ~= nil, 'reports unexpected exit')
  check(state.clock < 10, 'detects dead child process in a few seconds instead of 300s')
  equal(#state.commands, 2, 'restarts a fresh Fotufilm session for photo 2')
  equal(fcCrash.done[2] and fcCrash.done[2].ok, true, 'photo 2 succeeds after session restart')
  check(exists(exports .. '/recovered.tif') == 'file', 'recovered photo written cleanly')
end

shell('rm -rf ' .. quoted(root))
if failures > 0 then
  io.stderr:write(failures .. ' check(s) failed\n')
  os.exit(1)
end
print('lightroom look & export filter: ok')
