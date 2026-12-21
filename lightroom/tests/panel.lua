-- Runs the plug-in's panel without Lightroom or Fotufilm: `luajit lightroom/tests/panel.lua`
-- from the repository root (lightroom/build.sh --test does). Lightroom's SDK is stood in for by
-- the tables below, over real files in a temporary folder. Fotufilm is stood in for by `fotufilm`,
-- which answers the panel's commands as flutter/lib/model/panel_session.dart does, and the person
-- by steps that run, one each time the panel sleeps, once the panel is on the screen.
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
shell('mkdir -p ' .. quoted(root .. '/Photos') .. ' ' .. quoted(root .. '/temp'))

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

-- ── Lightroom ───────────────────────────────────────────────────────────────────────────────
local state

local function newPhoto(path)
  local photo = { path = path, raw = {} }
  function photo:getRawMetadata(key)
    if key == 'path' then return self.path end
    return self.raw[key]
  end
  function photo:getFormattedMetadata() return nil end
  function photo:setRawMetadata(key, value) self.raw[key] = value end
  function photo:addKeyword() end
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

-- A property table that tells its observers of each change, as Lightroom's does.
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

-- Views are tables that remember what they were made of.
local factory = setmetatable({}, {
  __index = function(_, kind)
    return function(_, arguments)
      if type(arguments) ~= 'table' then return kind end
      arguments.kind = kind
      return arguments
    end
  end,
})

-- Every view of `kind` under `view`.
local function find(view, kind, found)
  found = found or {}
  if type(view) ~= 'table' then return found end
  if view.kind == kind then found[#found + 1] = view end
  for _, child in ipairs(view) do find(child, kind, found) end
  return found
end

local fotufilm

local modules = {
  LrApplication = { activeCatalog = function() return catalog end },
  LrBinding = {
    makePropertyTable = function()
      state.props = propertyTable()
      return state.props
    end,
  },
  LrDialogs = {
    attachErrorDialogToFunctionContext = function() end,
    message = function(title, detail) state.messages[#state.messages + 1] = { title, detail } end,
    presentFloatingDialog = function(_, arguments)
      if state.dialogThrows then error(state.dialogThrows) end
      state.panel = arguments
      arguments.onShow {
        toFront = function() end,
        close = function()
          state.panelClosed = true
          arguments.windowWillClose()
        end,
      }
    end,
  },
  LrExportSession = function(args)
    local rendered = {}
    return {
      doExportOnCurrentTask = function()
        local folder = args.exportSettings.LR_export_destinationPathPrefix
        for index, photo in ipairs(args.photosToExport) do
          local path = folder .. '/adjusted-' .. index .. '.tif'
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
      if state.moveFails then
        if state.moveFailsOnce then state.moveFails = false end
        return false, 'disk error'
      end
      assert(not exists(to), 'a file is never moved over another')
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
      if not ok and not state.expectError then error(err, 0) end
      if not ok then state.caughtError = err end
    end,
  },
  LrPathUtils = {
    parent = function(path) return path:match('^(.*)/[^/]+$') end,
    leafName = function(path) return path:match('([^/]+)$') end,
    removeExtension = function(path) return (path:gsub('%.[^./]+$', '')) end,
    child = function(folder, name) return folder .. '/' .. name end,
    getStandardFilePath = function() return root .. '/temp' end,
  },
  LrProgressScope = function()
    local progress = {}
    function progress:setCancelable() end
    function progress:isCanceled() return false end
    function progress:setPortionComplete() end
    function progress:setCaption() end
    function progress:done() end
    return progress
  end,
  LrTasks = {
    pcall = pcall,
    execute = function(command)
      state.commands[#state.commands + 1] = command
      if not state.installed then return 1 end
      local request = command:match("%-%-panel=(.-)'$")
      if request then fotufilm.start(request) end
      return 0
    end,
    -- Time passes, Fotufilm does its work, and once the panel is up the person does theirs.
    sleep = function(seconds)
      state.clock = state.clock + seconds
      state.slept = state.slept + 1
      assert(state.slept < 5000, 'the panel went on waiting')
      fotufilm.work()
      if state.panel and not state.panelClosed then
        local step = table.remove(state.steps, 1)
        if step then step() end
      end
    end,
  },
  LrView = {
    osFactory = function() return factory end,
    bind = function(key) return { bound = key } end,
  },
}
function import(name) return assert(modules[name], 'no stand-in for ' .. name) end
MAC_ENV, WIN_ENV = true, false
_PLUGIN = {}

local Json = require 'Json'
local Panel = require 'Panel'
Panel.clock = function() return math.floor(state.clock) end
Panel.processAlive = function() return fotufilm.running == true end

-- ── Fotufilm ────────────────────────────────────────────────────────────────────────────────
-- A film with an exposure, a halation kept as a share, a switch, and a control it does not
-- offer; Gold 200's exposure runs further than Normal's.
fotufilm = {}

local function controls()
  local film = fotufilm.values.stock
  return {
    {
      id = 'stock', title = 'Film', tab = 'Film', section = 'Film', kind = 'menu',
      value = film, available = true,
      choices = { { id = 'none', title = 'Normal' }, { id = 'gold200', title = 'Gold 200' } },
    },
    {
      id = 'param:ev', title = 'Exposure', tab = 'Light', section = 'Light', kind = 'slider',
      value = fotufilm.values['param:ev'], min = -3, max = film == 'gold200' and 5 or 3,
      step = 0.05, default = 0, unit = 'EV', readout = 1, available = true,
    },
    {
      id = 'profile:halation', title = 'Halation', tab = 'Film', section = 'Halation',
      kind = 'slider', value = fotufilm.values['profile:halation'], min = 0, max = 2,
      step = 0.01, default = 1, unit = '%', readout = 100, available = film ~= 'none',
    },
    {
      id = 'localTone', title = 'Regional', tab = 'Light', section = 'Light', kind = 'toggle',
      value = fotufilm.values.localTone, available = true,
    },
    {
      id = 'medium', title = 'Output Medium', tab = 'Print', section = 'Output', kind = 'menu',
      value = 'screen', available = film ~= 'none',
      choices = film == 'gold200'
        and { { id = 'screen', title = 'Digital Reference' }, { id = 'paper', title = 'Paper' } }
        or { { id = 'screen', title = 'Digital Reference' } },
    },
  }
end

local function answer(status, problem)
  fotufilm.revision = fotufilm.revision + 1
  local answered = {
    revision = fotufilm.revision, seq = fotufilm.seq, pid = 4242, status = status or 'ready',
    preview = fotufilm.preview, controls = controls(),
    photo = { name = 'a.ARW', negative = false, count = #fotufilm.photos },
  }
  -- A Fotufilm with a window of its own shows the photograph there when asked to.
  if state.window and fotufilm.asked == 'window' then answered.picture = 'window' end
  if problem then answered.error = problem end
  if #fotufilm.saved > 0 then answered.saved = fotufilm.saved end
  -- Whole at every moment, as the app writes it.
  write(fotufilm.folder .. '/state.json.writing', Json.encode(answered))
  shell('mv ' .. quoted(fotufilm.folder .. '/state.json.writing') .. ' '
    .. quoted(fotufilm.folder .. '/state.json'))
end

local function develop()
  fotufilm.developed = fotufilm.developed + 1
  fotufilm.preview = fotufilm.folder .. '/preview-' .. fotufilm.developed .. '.jpg'
  write(fotufilm.preview, 'picture ' .. fotufilm.developed)
end

function fotufilm.start(request)
  local folder = request:match('^(.*)/[^/]+$')
  local photos = Json.decode(read(request)).photos
  fotufilm.asked = Json.decode(read(request)).picture
  fotufilm.folder, fotufilm.photos, fotufilm.request = folder, photos, request
  fotufilm.seq, fotufilm.revision, fotufilm.developed, fotufilm.saved = 0, 0, 0, {}
  fotufilm.taken, fotufilm.running = {}, true
  fotufilm.values = {
    stock = 'none', ['param:ev'] = 0, ['profile:halation'] = 1, localTone = true,
  }
  fotufilm.opens = state.answers
end

function fotufilm.work()
  if not fotufilm.running then return end
  -- The photo takes a moment to open.
  if fotufilm.opens then
    if state.clock < 1 then return end
    fotufilm.opens = false
    if state.unreadable then
      fotufilm.photos = {}
      fotufilm.preview = nil
      fotufilm.revision = fotufilm.revision + 1
      write(fotufilm.folder .. '/state.json', Json.encode {
        revision = fotufilm.revision, seq = 0, status = 'ready',
        error = 'a.ARW could not be opened.',
      })
      return
    end
    develop()
    answer()
  end
  if fotufilm.applying then
    if exists(fotufilm.folder .. '/cancel') then
      fotufilm.canceled = true
      fotufilm.applying = nil
      answer('canceled')
      fotufilm.running = false
      return
    end
    local idx = fotufilm.applying
    if idx <= #fotufilm.photos then
      local photo = fotufilm.photos[idx]
      write(photo.result, 'developed')
      fotufilm.saved[#fotufilm.saved + 1] = photo.result
      fotufilm.applying = idx + 1
      if fotufilm.applying > #fotufilm.photos then
        fotufilm.applying = nil
        answer('done')
      else
        answer('Exporting ' .. fotufilm.photos[fotufilm.applying].name)
      end
      return
    end
  end
  local command = read(fotufilm.folder .. '/command-' .. (fotufilm.seq + 1) .. '.json')
  if not command then return end
  fotufilm.seq = fotufilm.seq + 1
  command = assert(Json.decode(command), 'a command is JSON')
  fotufilm.taken[#fotufilm.taken + 1] = command
  if command.close then
    fotufilm.running = false
  elseif command.set then
    for id, value in pairs(command.set) do fotufilm.values[id] = value end
    develop()
    answer()
  elseif command.reset then
    fotufilm.values['param:ev'], fotufilm.values['profile:halation'] = 0, 1
    develop()
    answer()
  elseif command.apply then
    if state.stepApply then
      -- Export photo 1 immediately and leave photo 2 for a later tick so the panel can cancel mid-Apply.
      local firstPhoto = fotufilm.photos[1]
      write(firstPhoto.result, 'developed')
      fotufilm.saved[#fotufilm.saved + 1] = firstPhoto.result
      fotufilm.applying = 2
      answer('Exporting ' .. (fotufilm.photos[2] and fotufilm.photos[2].name or firstPhoto.name))
    else
      for index, photo in ipairs(fotufilm.photos) do
        answer('Exporting ' .. photo.name)
        if not (state.failing and index == 2) then
          write(photo.result, 'developed')
          fotufilm.saved[#fotufilm.saved + 1] = photo.result
        end
      end
      answer('done', state.failing and 'b.ARW was not exported.' or nil)
      if state.exitImmediatelyOnDone then fotufilm.running = false end
    end
  end
end

-- ── The tests ───────────────────────────────────────────────────────────────────────────────
local photos = root .. '/Photos'
write(photos .. '/a.ARW')
write(photos .. '/b.ARW')
local first, second = newPhoto(photos .. '/a.ARW'), newPhoto(photos .. '/b.ARW')

local function begin(selected, steps)
  state = {
    selected = selected, steps = steps or {}, catalogued = {}, messages = {}, commands = {},
    adjustedPaths = {},
    slept = 0, clock = 0, installed = true, answers = true,
  }
end

local function button(title)
  for _, view in ipairs(find(state.panel.contents, 'push_button')) do
    local shown = type(view.title) == 'table' and state.props[view.title.bound] or view.title
    if shown == title then return view end
  end
  error('the panel has no ' .. title .. ' button')
end

-- Json reads what it writes, and what Fotufilm writes.
do
  local value = Json.decode('{"a":[1,-2.5,1e3,true,false,null],"b":"x\\"\\\\\\n\\u00e9\\ud83d\\ude00","c":{}}')
  check(value ~= nil, 'JSON is read')
  equal(value.a[1], 1, 'a whole number is read')
  equal(value.a[2], -2.5, 'a fraction is read')
  equal(value.a[3], 1000, 'an exponent is read')
  equal(value.a[4], true, 'true is read')
  equal(value.a[5], false, 'false is read')
  equal(value.a[6], Json.null, 'null is read as itself')
  equal(value.b, 'x"\\\n\195\169\240\159\152\128', 'escapes and characters beyond ASCII are read')
  equal(next(value.c), nil, 'an empty record is read')
  local again = Json.decode(Json.encode { list = { 'a', { b = 2 } }, text = 'tab\there' })
  equal(again.list[2].b, 2, 'what is written is read back')
  equal(again.text, 'tab\there', 'with its text as it was')
  check(Json.decode('{"a":') == nil, 'half a file is not read')
  check(Json.decode('[1,2] x') == nil, 'nor is text with more after its end')
  check(Json.decode('') == nil, 'nor is nothing')
end

-- A slider runs over its control's range in a thousand places, on the control's steps.
do
  local exposure = { min = -3, max = 3, step = 0.05, value = 0, unit = 'EV', readout = 1 }
  equal(Panel.place(exposure), 500, 'a value in the middle of its range is in the middle')
  equal(Panel.valueAt(exposure, 750), 1.5, 'a place is a value')
  equal(Panel.valueAt(exposure, 751), 1.5, 'on one of its steps')
  equal(Panel.valueAt(exposure, 1000), 3, 'within its range')
  equal(Panel.readout(exposure, 1.5), '1.50 EV', 'shown with its unit')
  local share = { min = 0, max = 2, step = 0.01, value = 1, unit = '%', readout = 100 }
  equal(Panel.readout(share, 0.35), '35%', 'a share is shown as a percentage')
  local kelvin = { min = 2000, max = 12000, step = 1, value = 6504, unit = 'K', readout = 1 }
  equal(Panel.place(kelvin), 450, 'a value between places takes the nearest')
  equal(Panel.readout(kelvin, 6504), '6504 K', 'and is shown as it is')
  equal(Panel.place { min = 1, max = 1, value = 1 }, 0, 'a control with no range stays put')
end

local function runPanel(options)
  Panel.run(options)
  -- The final `{ close = true }` command is written after serve() returns; let the stand-in read it.
  fotufilm.work()
end

-- The panel opens on the photo with Fotufilm's controls, sends what the person changes, shows
-- each answer, and Apply brings the result into the catalogue.
local props
begin({ first }, {
  function()
    props = state.props
    check(state.commands[1]:find("/usr/bin/open -n -g -b 'com.muastudio.fotufilm' --args '--panel=",
      1, true) == 1, 'a copy of Fotufilm is started out of sight, with the request')
    equal(state.panel.title, 'Fotufilm · a.ARW', 'the panel is named after the photo')
    equal(#find(state.panel.contents, 'tab_view_item'), 3, 'the controls are in their tabs')
    equal(#find(state.panel.contents, 'slider'), 2, 'with a slider for each that slides')
    equal(#find(state.panel.contents, 'popup_menu'), 2, 'a menu for each that chooses')
    equal(#find(state.panel.contents, 'checkbox'), 1, 'and a switch for each that switches')
    equal(props.v1, 'none', 'a menu shows its choice')
    equal(#props.i1, 2, 'from the choices Fotufilm offers')
    equal(props.v2, 500, 'a slider stands where its value is')
    equal(props.t2, '0.00 EV', 'with the value beside it')
    equal(props.t3, '100%', 'a share reads as a percentage')
    equal(props.v4, true, 'a switch shows its state')
    equal(props.e3, false, 'a control this film does not offer is greyed')
    equal(props.e2, true, 'and one it offers is not')
    equal(props.preview, fotufilm.folder .. '/preview-1.jpg', 'the picture is Fotufilm\'s')
    equal(props.apply, 'Apply', 'Apply is for the one photo')
    equal(#fotufilm.taken, 0, 'nothing is asked until something changes')
    -- The person drags Exposure, and its readout follows at once.
    props.v2 = 750
    equal(props.t2, '1.50 EV', 'a slider\'s readout follows the hand')
  end,
  function() props.v2 = 760 end,
  function() props.v2 = 770 end,
  function() end,
  function() end,
  function()
    -- Lightroom keeps every picture the panel shows, so a drag asks for one, not one a place.
    equal(#fotufilm.taken, 0, 'nothing is sent while the hand is moving')
    equal(fotufilm.developed, 1, 'so no picture is developed along the way')
  end,
  function()
    equal(#fotufilm.taken, 1, 'the drag is sent once the hand has rested')
    equal(fotufilm.taken[1].set['param:ev'], 1.6, 'as the value it rested on')
    -- The person moves it again before Fotufilm's answer is shown.
    props.v2 = 780
  end,
  function() end,
  function() end,
  function() end,
  function() end,
  function()
    equal(fotufilm.taken[2].set['param:ev'], 1.7,
      'what moved while Fotufilm worked goes in the next command, one at a time')
    equal(#fotufilm.taken, 2, 'and nothing is sent twice')
    equal(props.v2, Panel.place { min = -3, max = 3, value = 1.7 },
      'the slider settles where Fotufilm has the value')
    equal(props.preview, fotufilm.folder .. '/preview-3.jpg', 'the picture follows')
    equal(fotufilm.developed, 3, 'one picture for each time the hand rested')
    equal(props.status, '', 'and the panel is at rest')
    -- A film changes what the other controls offer and how far they run.
    props.v1 = 'gold200'
  end,
  function() end,
  function() end,
  function() end,
  function() end,
  function()
    equal(fotufilm.taken[3].set.stock, 'gold200', 'a menu sends its choice')
    equal(props.e3, true, 'the film\'s controls come into use')
    equal(#props.i5, 2, 'a menu takes the film\'s choices')
    equal(props.v2, Panel.place { min = -3, max = 5, value = 1.7 },
      'a slider keeps its value over the film\'s longer range')
    equal(props.t2, '1.70 EV', 'and says so')
    props.v4 = false
  end,
  function() end,
  function() end,
  function() end,
  function() end,
  function()
    equal(fotufilm.taken[4].set.localTone, false, 'a switch sends its state')
    button('Reset').action()
  end,
  function() end,
  function() end,
  function()
    equal(fotufilm.taken[5].reset, true, 'Reset asks Fotufilm for the film\'s starting edit')
    equal(props.t2, '0.00 EV', 'and shows it')
    button('Apply').action()
  end,
})
runPanel { kind = 'film' }

equal(fotufilm.taken[6].apply, true, 'Apply asks Fotufilm to export')
equal(fotufilm.taken[7].close, true, 'and the session is closed once it has')
equal(#fotufilm.taken, 7, 'with nothing else asked')
check(state.panelClosed, 'the panel closes when Apply is done')
equal(props.idle, false, 'its buttons rest while Fotufilm exports')
local result = photos .. '/a-Fotufilm.tif'
local added = state.catalogued[result]
check(added ~= nil, 'the exported photo joins the catalogue')
equal(added and added.stackedWith, first, 'stacked with the photo it came from')
equal(added and added.position, 'above', 'on top of it')
equal(state.shown and state.shown.first, added, 'and is selected')
equal(#state.messages, 0, 'with nothing to report')
check(exists(fotufilm.folder .. '/alive'), 'Fotufilm was told the panel was alive')

-- Cancel closes the session and adds nothing; the result's name is free again.
begin({ first }, { function() button('Cancel').action() end })
runPanel { kind = 'negative' }
equal(Json.decode(read(fotufilm.request)).kind, 'negative', 'a negative is asked for as one')
equal(Json.decode(read(fotufilm.request)).photos[1].result, photos .. '/a-Fotufilm-2.tif',
  'a result never takes a name in use')
equal(#fotufilm.taken, 1, 'Cancel asks for nothing')
equal(fotufilm.taken[1].close, true, 'but the session\'s end')
equal(next(state.catalogued), nil, 'and nothing joins the catalogue')

-- Several photos: the panel is on the first, Apply is for all, and one that fails is named.
begin({ first, second }, { function() button('Apply to 2 Photos').action() end })
state.failing = true
runPanel { kind = 'film' }
equal(state.panel.title, 'Fotufilm · a.ARW and 1 more', 'the panel says how many photos it is for')
equal(Json.decode(read(fotufilm.request)).photos[1].result, photos .. '/a-Fotufilm-2.tif',
  'a cancelled result\'s name was let go')
check(state.catalogued[photos .. '/a-Fotufilm-2.tif'] ~= nil, 'what was exported is added')
equal(state.catalogued[photos .. '/b-Fotufilm.tif'], nil, 'what was not is not')
equal(state.messages[1] and state.messages[1][1], 'Some photos were not exported',
  'and the panel says which')
equal(state.messages[1] and state.messages[1][2], 'b.ARW was not exported.', 'as Fotufilm did')

-- A photo Fotufilm cannot open, a Fotufilm that never answers, and none at all.
begin({ first })
state.unreadable = true
runPanel { kind = 'film' }
equal(state.panel, nil, 'no panel opens on a photo that did not')
equal(state.messages[1] and state.messages[1][2], 'a.ARW could not be opened.',
  'and Fotufilm\'s reason is given')
equal(fotufilm.taken[1] and fotufilm.taken[1].close, true, 'the copy of Fotufilm is sent away')

begin({ first })
state.answers = false
runPanel { kind = 'film' }
equal(state.panel, nil, 'no panel opens when Fotufilm does not answer')
equal(state.messages[1] and state.messages[1][1], 'Fotufilm could not open the photo',
  'and the plug-in says so')
check(state.clock >= 90 and state.clock < 100, 'after waiting a minute and a half')

begin({ first })
state.installed = false
runPanel { kind = 'film' }
equal(state.messages[1] and state.messages[1][1], 'Fotufilm Desktop could not be opened',
  'a Mac without Fotufilm is told to install it')

-- Mid-Apply panel close with Lightroom adjustments: writes cancel marker, catalogues already-finished
-- photo 1, skips photo 2, cleans up temporary 16-bit TIFFs, and releases reserved result paths.
do
  begin({ first, second }, {
    function() button('Apply to 2 Photos').action() end,
    -- Next tick: photo 1 has been written and saved in state.json while photo 2 is pending; close panel.
    function() button('Cancel').action() end,
  })
  state.stepApply = true
  runPanel { kind = 'film', adjusted = true }
  check(exists(fotufilm.folder .. '/cancel') == 'file', 'mid-Apply close writes cancel marker')
  check(fotufilm.canceled == true, 'Fotufilm observed cancel marker during Apply')
  check(state.catalogued[photos .. '/a-Fotufilm-3.tif'] ~= nil,
    'photo already finished before mid-Apply close is catalogued')
  equal(state.catalogued[photos .. '/b-Fotufilm.tif'], nil,
    'cancelled photo is not catalogued')
  equal(#state.adjustedPaths, 2, 'adjusted mode rendered temp TIFFs')
  for _, tempPath in ipairs(state.adjustedPaths) do
    check(not exists(tempPath), 'adjusted temp TIFF cleaned up after mid-Apply cancel: ' .. tempPath)
  end
end

-- Unexpected PID death while idle alerts the user rather than closing silently.
do
  begin({ first }, {
    function()
      fotufilm.running = false
      state.clock = state.clock + 3
    end,
  })
  runPanel { kind = 'film' }
  check(state.panelClosed, 'panel closes when Fotufilm exits unexpectedly while idle')
  equal(state.messages[1] and state.messages[1][1], 'Fotufilm stopped unexpectedly',
    'alerts user when Fotufilm dies while idle instead of vanishing silently')
end

-- Final-state race: Fotufilm writes status=done and exits before the next poll; Panel still
-- reads the final state and catalogues the completed photo.
do
  begin({ first }, {
    function()
      button('Apply').action()
    end,
  })
  state.exitImmediatelyOnDone = true
  runPanel { kind = 'film' }
  check(state.catalogued[photos .. '/a-Fotufilm-4.tif'] ~= nil,
    'final state written right before process exit is read and catalogued')
  equal(#state.messages, 0, 'no false crash alert on clean done+exit')
end

-- Cleanup handler runs on thrown error: deletes temporary adjusted TIFFs, writes cancel, and
-- releases reserved result names so the next run reuses the freed name.
do
  begin({ first })
  state.dialogThrows = 'simulated UI error'
  state.expectError = true
  Panel.run { kind = 'film', adjusted = true }
  check(state.caughtError ~= nil, 'error was caught after cleanup')
  check(exists(fotufilm.folder .. '/cancel') == 'file', 'cleanup cancels hidden Fotufilm on error')
  for _, tempPath in ipairs(state.adjustedPaths) do
    check(not exists(tempPath), 'cleanup deletes temporary adjusted TIFF on error: ' .. tempPath)
  end
  -- Next run can reuse a-Fotufilm-5.tif (proving reserved name was released).
  begin({ first }, { function() button('Cancel').action() end })
  runPanel { kind = 'film' }
  equal(Json.decode(read(fotufilm.request)).photos[1].result, photos .. '/a-Fotufilm-5.tif',
    'cleanup released reserved result name after error')
end

-- Command move failure does not skip sequence numbers (no deadlock gap).
do
  begin({ first }, {
    function()
      state.moveFails = true
      state.moveFailsOnce = true
      state.props.v2 = 750
    end,
    function() end,
    function() end,
    function() end,
    function() end,
    function() end,
    function() end,
    function() button('Cancel').action() end,
  })
  runPanel { kind = 'film' }
  check(fotufilm.taken[1] ~= nil and fotufilm.taken[1].set ~= nil,
    'failed move retries on seq 1 without leaving a sequence gap')
end

-- A Fotufilm that shows the photograph in its own window: the panel has no picture, so
-- Lightroom keeps none, and a drag is sent as it goes, since the window follows it.
begin({ first }, {
  function()
    props = state.props
    equal(Json.decode(read(fotufilm.request)).picture, 'window',
      'Fotufilm is asked to show the photograph itself')
    equal(#find(state.panel.contents, 'picture'), 0, 'the panel shows no picture of its own')
    equal(props.preview, nil, 'and is given none')
    equal(#find(state.panel.contents, 'slider'), 2, 'its controls are as ever')
    props.v2 = 750
  end,
  function()
    equal(#fotufilm.taken, 1, 'a change is sent at once')
    props.v2 = 760
  end,
  function() end,
  function()
    equal(#fotufilm.taken, 2, 'and the next as soon as the first is answered')
    equal(fotufilm.taken[1].set['param:ev'], 1.5, 'each as the value the slider passed')
    equal(fotufilm.taken[2].set['param:ev'], 1.55, 'one at a time')
    equal(props.preview, nil, 'still with no picture in Lightroom')
    equal(props.status, '', 'and the panel at rest')
    button('Apply').action()
  end,
})
state.window = true
runPanel { kind = 'film' }
equal(fotufilm.taken[3] and fotufilm.taken[3].apply, true, 'Apply exports as ever')
check(state.catalogued[photos .. '/a-Fotufilm-5.tif'] ~= nil, 'and the result joins the catalogue')

shell('rm -rf ' .. quoted(root))
if failures > 0 then
  io.stderr:write(failures .. ' check(s) failed\n')
  os.exit(1)
end
print('lightroom panel: ok')
