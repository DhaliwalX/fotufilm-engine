-- Runs the plug-in's round trip without Lightroom: `luajit lightroom/tests/round-trip.lua` from
-- the repository root (lightroom/build.sh --test does). Lightroom's SDK is stood in for by the
-- tables below, over real files in a temporary folder, and Fotufilm by steps that run each time
-- the plug-in sleeps between looks at the disk.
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
local function touch(path) assert(io.open(path, 'w')):close() end
local function read(path)
  local file = assert(io.open(path))
  local text = file:read('*a')
  file:close()
  return text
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

local function newPhoto(path, fields)
  local photo = { path = path, raw = fields or {}, formatted = {}, keywords = {} }
  function photo:getRawMetadata(key)
    if key == 'path' then return self.path end
    if key == 'keywords' then return self.raw.keywords end
    return self.raw[key]
  end
  function photo:getFormattedMetadata(key) return self.formatted[key] end
  function photo:setRawMetadata(key, value)
    assert(state.writing, 'a photo is changed only with write access')
    assert(self ~= state.adding, 'a photo cannot be changed in the write that added it')
    self.raw[key] = value
  end
  function photo:addKeyword(keyword)
    assert(state.writing, 'a keyword is added only with write access')
    self.keywords[#self.keywords + 1] = keyword
  end
  return photo
end

local catalog = {}
function catalog:getTargetPhotos() return state.selected end
function catalog:findPhotoByPath(path) return state.catalogued[path] end
function catalog:withWriteAccessDo(_, action)
  state.writing = true
  local ok, problem = pcall(action)
  state.writing, state.adding = false, nil
  if not ok then error(problem, 0) end
  return 'executed'
end
function catalog:addPhoto(path, stackWith, position)
  assert(state.writing, 'a photo is added only with write access')
  assert(exists(path) == 'file', 'only a file that exists is added')
  if stackWith and state.refusesStacks then error('These photos cannot be stacked.') end
  local photo = newPhoto(path)
  photo.stackedWith, photo.position = stackWith, position
  state.catalogued[path], state.adding = photo, photo
  return photo
end
function catalog:setSelectedPhotos(first, all) state.shown = { first = first, all = all } end

local modules = {
  LrApplication = { activeCatalog = function() return catalog end },
  LrDialogs = {
    attachErrorDialogToFunctionContext = function() end,
    message = function(title, detail) state.messages[#state.messages + 1] = { title, detail } end,
  },
  LrExportSession = function(arguments)
    local session = { settings = arguments.exportSettings }
    state.export = session
    function session:doExportOnCurrentTask() self.exported = true end
    function session:renditions()
      assert(self.exported, 'renditions follow the export')
      local index = 0
      return function()
        index = index + 1
        local photo = arguments.photosToExport[index]
        if not photo then return nil end
        local rendition = { photo = photo }
        function rendition:waitForRender()
          if photo.raw.unrenderable then return false, 'The file is damaged.' end
          local name = photo.path:match('([^/]+)%.[^.]+$') .. '.tif'
          local path = session.settings.LR_export_destinationPathPrefix .. '/' .. name
          touch(path)
          return true, path
        end
        return index, rendition
      end
    end
    return session
  end,
  LrFileUtils = {
    exists = exists,
    isWritable = function(path) return not path:find('ReadOnly', 1, true) end,
    createAllDirectories = function(path) shell('mkdir -p ' .. quoted(path)) end,
    delete = function(path) shell('rm -rf ' .. quoted(path)) end,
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
    postAsyncTaskWithContext = function(_, task) task({}) end,
  },
  LrPathUtils = {
    parent = function(path) return path:match('^(.*)/[^/]+$') end,
    leafName = function(path) return path:match('([^/]+)$') end,
    removeExtension = function(path) return (path:gsub('%.[^./]+$', '')) end,
    child = function(folder, name) return folder .. '/' .. name end,
    getStandardFilePath = function(kind)
      assert(kind == 'temp')
      return root .. '/temp'
    end,
  },
  LrProgressScope = function()
    local progress = {}
    function progress:setCancelable() end
    function progress:isCanceled() return state.cancelled end
    function progress:setPortionComplete(done, total) state.portion = { done, total } end
    function progress:setCaption(caption) state.caption = caption end
    function progress:done() state.finished = true end
    return progress
  end,
  LrTasks = {
    pcall = pcall,
    execute = function(command)
      state.commands[#state.commands + 1] = command
      return state.opens(command) and 0 or 1
    end,
    sleep = function()
      state.slept = state.slept + 1
      local step = table.remove(state.steps, 1)
      assert(step, 'the plug-in went on waiting after Fotufilm had answered every photo')
      step()
    end,
  },
}
function import(name) return assert(modules[name], 'no stand-in for ' .. name) end
MAC_ENV, WIN_ENV = true, false

local function begin(selected, steps)
  state = {
    selected = selected, steps = steps or {}, catalogued = {}, messages = {}, commands = {},
    slept = 0, opens = function() return true end,
  }
end

-- The request the plug-in wrote, as the fields Fotufilm reads; Python checks it is JSON.
local function request()
  local path = state.commands[#state.commands]:match("' '(.-)'$")
  check(path and path:match('%.fotufilmroundtrip$'), 'the request is a .fotufilmroundtrip file')
  local fields = io.popen('python3 -c ' .. quoted([[
import json, sys
r = json.load(open(sys.argv[1]))
print(r["fotufilmRoundTrip"], r["sender"], r["kind"], len(r["photos"]), sep="\t")
for p in r["photos"]:
    print(p["source"], p["result"], p["closed"], p["name"], sep="\t")
]]) .. ' ' .. quoted(path))
  local lines = {}
  for line in fields:lines() do
    local row = {}
    for field in (line .. '\t'):gmatch('(.-)\t') do row[#row + 1] = field end
    lines[#lines + 1] = row
  end
  fields:close()
  return lines, path
end

local RoundTrip = require 'RoundTrip'
local Json = require 'Json'

-- ── Json ────────────────────────────────────────────────────────────────────────────────────
equal(Json.encode { b = 'a"b\\c\n', a = { 1, true } }, '{"a":[1,true],"b":"a\\"b\\\\c\\n"}',
  'a record is written with its keys in order and its text escaped')
equal(Json.encode('caf\195\169 \1'), '"caf\195\169 \\u0001"',
  'UTF-8 passes and control characters are escaped')

-- ── Film: the files themselves, saved and closed ────────────────────────────────────────────
local photos = root .. '/Photos'
touch(photos .. "/It's a roll 01.ARW")
touch(photos .. '/02.ARW')
touch(photos .. '/02-Fotufilm.tif')
local first = newPhoto(photos .. "/It's a roll 01.ARW", { rating = 4, pickStatus = 1 })
first.formatted = { title = 'Harbour', caption = '', label = 'Red' }
first.raw.keywords = { 'boats', 'dusk' }
local second = newPhoto(photos .. '/02.ARW')
local movie = newPhoto(photos .. '/clip.MOV', { isVideo = true })
local gone = newPhoto(photos .. '/missing.NEF')

local rows
begin({ first, second, movie, gone }, {
  function()
    rows = request()
    equal(state.caption, 'In Fotufilm, choose Export to Lightroom Classic · 2 photos to go',
      'the wait says how many photos are out')
    touch(rows[2][2])
  end,
  function()
    equal(state.portion[1], 1, 'one photo is back')
    touch(rows[3][3])
  end,
})
RoundTrip.run { kind = 'film' }

equal(rows[1][1] .. rows[1][2] .. rows[1][3] .. rows[1][4], '1Lightroom Classicfilm2',
  'the request names its version, sender, kind and photos')
equal(rows[2][1], photos .. "/It's a roll 01.ARW", 'a photo is sent as its own file')
equal(rows[2][2], photos .. "/It's a roll 01-Fotufilm.tif", 'its result goes beside it')
equal(rows[3][2], photos .. '/02-Fotufilm-2.tif', 'a result never takes a name in use')
equal(rows[2][4], "It's a roll 01.ARW", 'the photo keeps its name')
check(state.commands[1]:find("/usr/bin/open -b 'com.muastudio.fotufilm' ", 1, true) == 1,
  'the request is opened in Fotufilm by its identifier')
check(state.commands[1]:find([[It'\''s a roll]], 1, true) == nil
  and select(2, request()):find('Fotufilm Round Trips/', 1, true) ~= nil,
  'the request is kept among the temporary files')
local added = state.catalogued[rows[2][2]]
check(added ~= nil, 'the saved photo joins the catalogue')
equal(added and added.stackedWith, first, 'it is stacked with the photo it came from')
equal(added and added.position, 'above', 'on top of it')
equal(added and added.raw.rating, 4, 'the rating is carried over')
equal(added and added.raw.pickStatus, 1, 'the flag is carried over')
equal(added and added.raw.title, 'Harbour', 'the title is carried over')
equal(added and added.raw.label, 'Red', 'the label is carried over')
equal(added and added.raw.caption, nil, 'an empty caption is left alone')
equal(added and #added.keywords, 2, 'the keywords are carried over')
equal(state.catalogued[rows[3][2]], nil, 'a photo closed unsaved is not added')
equal(state.slept, 2, 'the wait ends when every photo is answered')
check(state.finished, 'the progress is closed')
equal(state.shown and state.shown.first, added, 'the photo that came back is selected')
equal(state.messages[1] and state.messages[1][1], 'Some photos were not sent to Fotufilm',
  'the photos left out are named')
equal(state.messages[1] and state.messages[1][2],
  'clip.MOV is a video.\nmissing.NEF is missing or offline.', 'with why each was left out')

-- ── Negatives; a catalogue that will not stack ──────────────────────────────────────────────
begin({ second }, { function() touch(request()[2][2]) end })
state.refusesStacks = true
RoundTrip.run { kind = 'negative' }
rows = request()
equal(rows[1][3], 'negative', 'a negative is sent as one')
equal(rows[2][2], photos .. '/02-Fotufilm-2.tif', 'a result let go frees its name')
added = state.catalogued[rows[2][2]]
check(added ~= nil and added.stackedWith == nil, 'a photo that cannot be stacked is still added')

-- ── Copies with Lightroom adjustments ───────────────────────────────────────────────────────
local broken = newPhoto(photos .. '/broken.ARW', { unrenderable = true })
touch(photos .. '/broken.ARW')
begin({ second, broken, gone }, {
  function()
    touch(request()[2][3])
    touch(request()[3][3])
  end,
})
RoundTrip.run { kind = 'film', adjusted = true }
rows = request()
equal(rows[1][4], '2', 'only the photos that rendered are sent')
equal(rows[3][4], 'missing.NEF', 'an offline photo is rendered from what Lightroom has of it')
check(rows[2][1]:match('/Fotufilm Round Trips/%d+%-%d+/02%.tif$'), 'a rendered copy is sent')
equal(rows[2][2], photos .. '/02-Fotufilm-3.tif', 'its result goes beside the original')
equal(state.export.settings.LR_format, 'TIFF', 'the copy is a TIFF')
equal(state.export.settings.LR_export_bitDepth, 16, 'at 16 bits')
equal(state.messages[1] and state.messages[1][2],
  'broken.ARW could not be rendered. The file is damaged.',
  'a photo that did not render is named')

-- ── Cancelling, nothing to send, no Fotufilm ────────────────────────────────────────────────
begin({ second }, { function() state.cancelled = true end })
RoundTrip.run { kind = 'film' }
equal(state.slept, 1, 'cancelling ends the wait')
check(state.finished and next(state.catalogued) == nil, 'and adds nothing')

begin({ movie })
RoundTrip.run { kind = 'film' }
equal(#state.commands, 0, 'nothing is opened when no photo can go')
equal(state.messages[1] and state.messages[1][1], 'No photos were sent to Fotufilm',
  'and the plug-in says so')

begin({ newPhoto(root .. '/ReadOnly/a.ARW') })
touch(photos .. '/a.ARW')
RoundTrip.run { kind = 'film', adjusted = true }
equal(state.messages[1] and state.messages[1][2], 'a.ARW is in a folder that cannot be written to.',
  'a photo whose result has nowhere to go is not sent')

begin({ second })
state.opens = function() return false end
RoundTrip.run { kind = 'film' }
equal(#state.commands, 2, 'the released app and a source build are both tried')
equal(state.messages[1] and state.messages[1][1], 'Fotufilm Desktop could not be opened',
  'a Mac without Fotufilm is told to install it')
equal(state.slept, 0, 'and nothing is waited for')

-- ── The Fotufilm that installed the plug-in ─────────────────────────────────────────────────
package.loaded.RoundTrip = nil
package.loaded.Application = { identifier = 'com.example.fotufilm', path = photos }
RoundTrip = require 'RoundTrip'
begin({ second }, { function() state.cancelled = true end })
state.opens = function(command) return command:find('/usr/bin/open -b ', 1, true) == 1 end
RoundTrip.run { kind = 'film' }
check(state.commands[1]:find("-a " .. quoted(photos), 1, true),
  'the app that installed the plug-in is asked first, where it is')
check(state.commands[2]:find("-b 'com.example.fotufilm'", 1, true), 'then by its identifier')
equal(#state.commands, 2, 'and the first to answer is the one used')

-- ── Windows ─────────────────────────────────────────────────────────────────────────────────
MAC_ENV, WIN_ENV = false, true
begin({ second })
RoundTrip.run { kind = 'film' }
equal(state.messages[1] and state.messages[1][1], 'Fotufilm Desktop is needed',
  'Lightroom on Windows says Fotufilm Desktop runs on the Mac')
equal(#state.commands, 0, 'and opens nothing')

shell('rm -rf ' .. quoted(root))
if failures > 0 then
  io.stderr:write(failures .. ' check(s) failed\n')
  os.exit(1)
end
print('lightroom round trip: ok')
