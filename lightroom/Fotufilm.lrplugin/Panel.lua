-- Fotufilm's controls in Lightroom: a floating panel on the selected photo, laid out as the
-- DaVinci Resolve plug-in's controls are in Resolve's inspector. The developing is Fotufilm's
-- own: a copy of Fotufilm Desktop runs out of sight for the panel (RoundTrip.open with `hidden`)
-- and the two talk through the request's folder, as flutter/lib/model/panel_session.dart
-- describes.
--
-- The photograph is Fotufilm's to show, in a small window of its own beside the panel, and it
-- follows a slider as it is dragged. Lightroom Classic keeps every picture a plug-in's dialog
-- has shown for as long as it runs (15.3 held about 43 MB for each 720 × 480 one, closed panels
-- included), so the panel shows none. The request asks for the window ("picture": "window") and
-- Fotufilm's answer says it has one; a Fotufilm from before the window answers without, and
-- only then does the panel show the picture itself, one for each time a control comes to rest.
--
--   command-<n>.json   what the panel asks, in order: {"set": {id: value}}, {"reset": true},
--                      {"apply": true}, {"close": true}
--   alive              rewritten while the panel is open, so Fotufilm quits if Lightroom goes
--   state.json         Fotufilm's answer: the controls as they stand (each with an id, a title,
--                      a tab, a section, a kind, a value and whether this film offers it),
--                      whether Fotufilm shows the photograph ("picture": "window") or which
--                      picture the panel is to show, and what Apply has written
--
-- The controls are whatever Fotufilm lists, so the panel never has a list of its own to fall
-- behind. A control this film does not offer is greyed, as Resolve's are. Apply writes each
-- selected photo beside its original with the panel's settings, and they come into the catalogue
-- stacked with the photos they came from (RoundTrip.bringBack).
local LrApplication = import 'LrApplication'
local LrBinding = import 'LrBinding'
local LrDialogs = import 'LrDialogs'
local LrFileUtils = import 'LrFileUtils'
local LrFunctionContext = import 'LrFunctionContext'
local LrPathUtils = import 'LrPathUtils'
local LrProgressScope = import 'LrProgressScope'
local LrTasks = import 'LrTasks'
local LrView = import 'LrView'

local Json = require 'Json'
local RoundTrip = require 'RoundTrip'

local Panel = {}

-- A slider's places from end to end: the panel's sliders all run 0 to this, since a film changes
-- a control's range and a slider's cannot change once it is drawn.
local places = 1000
-- How long Fotufilm has to open the photo, answer a change, and export one photograph.
local startSeconds, answerSeconds, exportSeconds = 90, 45, 300
local tick = 0.05
-- How many ticks a control must rest before its change is sent, when the panel shows the
-- picture itself: a slider reports every place its handle passes, each change sent comes back
-- as a picture, and Lightroom keeps them all, so a drag is sent where the hand rests, not along
-- its way.
local restTicks = 3

-- The time in seconds, and whether a process id is still running; tests may substitute either.
Panel.clock = os.time
local function now() return Panel.clock() end

function Panel.processAlive(pid)
  if type(pid) ~= 'number' or pid <= 0 then return true end
  return LrTasks.execute('/bin/kill -0 ' .. tostring(math.floor(pid))) == 0
end

-- A JSON null as nil.
local function plain(value)
  if value == Json.null then return nil end
  return value
end

-- ── Sliders ─────────────────────────────────────────────────────────────────────────────────

-- Where a slider stands for its control's value.
function Panel.place(control)
  local span = control.max - control.min
  if span <= 0 then return 0 end
  local place = math.floor((control.value - control.min) / span * places + 0.5)
  return math.max(0, math.min(places, place))
end

-- The control's value with its slider at `place`: on one of its steps, within its range.
function Panel.valueAt(control, place)
  local value = control.min + (control.max - control.min) * place / places
  local step = control.step or 0
  if step > 0 then
    value = control.min + math.floor((value - control.min) / step + 0.5) * step
  end
  -- Steps of a hundredth add up to a little more or less than they say.
  value = tonumber(string.format('%.6f', value))
  return math.max(control.min, math.min(control.max, value))
end

-- A slider's value as its row shows it: a share as a percentage, with its unit.
function Panel.readout(control, value)
  local scale = control.readout or 1
  local shown, step = value * scale, (control.step or 1) * scale
  local text
  if step >= 1 then
    text = string.format('%d', math.floor(shown + 0.5))
  elseif step >= 0.1 then
    text = string.format('%.1f', shown)
  else
    text = string.format('%.2f', shown)
  end
  local unit = control.unit or ''
  if unit == '%' then return text .. '%' end
  return unit == '' and text or (text .. ' ' .. unit)
end

-- ── The session with Fotufilm ───────────────────────────────────────────────────────────────

local function tryWrite(path, text)
  local file = io.open(path, 'w')
  if not file then return false end
  file:write(text)
  file:close()
  return true
end

local function newSession(folder)
  local session = { sent = 0, revision = 0 }
  local function path(name) return LrPathUtils.child(folder, name) end

  -- A sign of life, once a second.
  function session.alive()
    if session.lived == now() then return end
    session.lived = now()
    tryWrite(path('alive'), tostring(session.lived))
  end

  -- Marks cancellation immediately so Fotufilm aborts an in-flight Apply without waiting.
  function session.cancel()
    tryWrite(path('cancel'), '1')
  end

  -- Asks Fotufilm for something; answers the command's number, or nil if writing/moving failed.
  -- The file appears whole and `sent` only advances once the command is in place.
  function session.send(command)
    local nextSeq = session.sent + 1
    local name = 'command-' .. nextSeq .. '.json'
    local tmp = path(name .. '.writing')
    if not tryWrite(tmp, Json.encode(command)) then return nil end
    if not LrFileUtils.move(tmp, path(name)) then
      if LrFileUtils.exists(tmp) then LrFileUtils.delete(tmp) end
      return nil
    end
    session.sent = nextSeq
    return session.sent
  end

  -- Fotufilm's state when it has changed since it was last read.
  function session.read()
    local file = path('state.json')
    if not LrFileUtils.exists(file) then return nil end
    local raw = LrFileUtils.readFile(file) or ''
    if raw == '' or raw == session.lastRaw then return nil end
    local state = Json.decode(raw)
    if type(state) ~= 'table' or type(state.revision) ~= 'number'
        or state.revision <= session.revision then
      return nil
    end
    session.lastRaw = raw
    session.revision = state.revision
    local pid = plain(state.pid)
    if type(pid) == 'number' and pid > 0 then session.pid = pid end
    return state
  end

  return session
end

-- ── The panel ───────────────────────────────────────────────────────────────────────────────

-- A menu's choices as a pop-up's items, and a text that tells one list from another.
local function menuItems(control)
  local items, names = {}, {}
  for _, choice in ipairs(plain(control.choices) or {}) do
    items[#items + 1] = { title = choice.title, value = choice.id }
    names[#names + 1] = choice.id .. '=' .. choice.title
  end
  return items, table.concat(names, '\n')
end

-- One control's row. Its properties are numbered by where the control is in Fotufilm's list:
-- v the value (a slider's place, a menu's choice, a switch), t a slider's readout, i a menu's
-- items, e whether this film offers it.
local function row(f, index, control)
  local bind = LrView.bind
  local offered = bind('e' .. index)
  if control.kind == 'slider' then
    return f:row {
      f:static_text { title = control.title, width = 150, enabled = offered },
      f:slider {
        value = bind('v' .. index), min = 0, max = places, integral = true,
        width = 190, enabled = offered,
      },
      f:static_text { title = bind('t' .. index), width = 70, enabled = offered },
    }
  end
  if control.kind == 'menu' then
    return f:row {
      f:static_text { title = control.title, width = 150, enabled = offered },
      f:popup_menu {
        value = bind('v' .. index), items = bind('i' .. index), width = 260, enabled = offered,
      },
    }
  end
  return f:row {
    f:checkbox { title = control.title, value = bind('v' .. index), enabled = offered },
  }
end

-- The controls in their tabs, each tab's sections under their names in the order Fotufilm
-- first names them.
local function tabs(f, controls)
  local order, byTitle = {}, {}
  for index, control in ipairs(controls) do
    local tab = byTitle[control.tab]
    if not tab then
      tab = { title = control.tab, sections = {}, byTitle = {} }
      byTitle[control.tab] = tab
      order[#order + 1] = tab
    end
    local section = tab.byTitle[control.section]
    if not section then
      section = { title = control.section, rows = {} }
      tab.byTitle[control.section] = section
      tab.sections[#tab.sections + 1] = section
    end
    section.rows[#section.rows + 1] = row(f, index, control)
  end

  local view = { value = LrView.bind('tab') }
  for _, tab in ipairs(order) do
    local column = { spacing = f:control_spacing() }
    for _, section in ipairs(tab.sections) do
      column[#column + 1] = f:static_text { title = section.title, font = '<system/bold>' }
      for _, sectionRow in ipairs(section.rows) do column[#column + 1] = sectionRow end
      column[#column + 1] = f:spacer { height = 6 }
    end
    view[#view + 1] = f:tab_view_item {
      title = tab.title,
      identifier = tab.title,
      f:scrolled_view {
        width = 470, height = 430, horizontal_scroller = false,
        f:column(column),
      },
    }
  end
  return f:tab_view(view), order[1] and order[1].title
end

-- Puts Fotufilm's state on the panel. A control the person has moved since the command this
-- state answers keeps where they put it.
local function show(props, ui, state)
  ui.controls = state.controls
  for index, control in ipairs(state.controls) do
    local settled = (ui.changed[index] or 0) <= state.seq
    if control.kind == 'slider' then
      if settled then
        local place = Panel.place(control)
        ui.shown[index] = place
        props['v' .. index] = place
        props['t' .. index] = Panel.readout(control, control.value)
      end
    elseif control.kind == 'menu' then
      local items, names = menuItems(control)
      if names ~= ui.items[index] then
        ui.items[index] = names
        props['i' .. index] = items
      end
      if settled then
        ui.shown[index] = plain(control.value)
        props['v' .. index] = plain(control.value)
      end
    elseif settled then
      ui.shown[index] = control.value == true
      props['v' .. index] = control.value == true
    end
    props['e' .. index] = control.available == true and not ui.applying
  end
  if not ui.windowed and plain(state.preview) then props.preview = state.preview end
  local problem = plain(state.error)
  props.status = problem or (state.status ~= 'ready' and state.status ~= 'done' and state.status)
    or ''
end

-- Watches each control's value: a change the person made is one to send.
local function watch(props, ui, count)
  for index = 1, count do
    props:addObserver('v' .. index, function(_, _, value)
      if ui.applying or value == ui.shown[index] then return end
      ui.shown[index] = value
      local control = ui.controls[index]
      if control.kind == 'slider' then
        value = Panel.valueAt(control, value)
        props['t' .. index] = Panel.readout(control, value)
      end
      ui.pending[control.id] = value
      ui.unsent[index] = true
      ui.rested = 0
      -- Until it is sent, no answer is about it.
      ui.changed[index] = math.huge
    end)
  end
end

-- The panel's work while it is open: keeps Fotufilm alive, sends what changed one command at
-- a time (once the controls have rested, when the panel shows the picture), and shows each
-- answer. Ends when the panel closes, Apply finishes, or Fotufilm exits.
local function serve(session, props, ui)
  local awaiting, asked, checkedPid = nil, now(), now()
  local function acceptState(state)
    show(props, ui, state)
    -- Keep incrementally saved results so closing mid-Apply still catalogues completed photos.
    if type(plain(state.saved)) == 'table' then ui.saved = plain(state.saved) end
    asked = now()
    if awaiting and state.seq >= awaiting then awaiting = nil end
    if state.status == 'done' or state.status == 'canceled' then
      ui.finished = true
      ui.problem = plain(state.error)
      return true
    end
    return false
  end

  while not ui.closed do
    session.alive()
    local state = session.read()
    if state then
      if acceptState(state) then return end
    else
      if session.pid and now() - checkedPid >= 2 then
        checkedPid = now()
        if not Panel.processAlive(session.pid) then
          -- Re-read once more so a final state.json written right before exit is never missed.
          local finalState = session.read()
          if finalState and acceptState(finalState) then return end
          props.status = 'Fotufilm Desktop closed unexpectedly.'
          ui.crashed = true
          ui.problem = ui.applying
            and 'Fotufilm Desktop closed before export finished.'
            or 'Fotufilm Desktop closed unexpectedly.'
          return
        end
      end
      if awaiting and now() - asked > (ui.applying and exportSeconds or answerSeconds) then
        props.status = 'Fotufilm is not answering. Close the panel and try again.'
      end
    end
    if not awaiting then
      if ui.reset then
        ui.reset = false
        awaiting = session.send { reset = true }
        if not awaiting then props.status = 'Could not send reset to Fotufilm.' end
      elseif next(ui.pending) then
        -- Still moving: nothing goes, Apply included, until the controls have rested.
        if ui.rested >= ui.rest then
          local changes = ui.pending
          ui.pending = {}
          local sent = session.send { set = changes }
          if sent then
            awaiting = sent
            for index in pairs(ui.unsent) do ui.changed[index] = awaiting end
            ui.unsent = {}
          else
            ui.pending = changes
            props.status = 'Could not send changes to Fotufilm.'
          end
        end
      elseif ui.apply and not ui.applying then
        local sent = session.send { apply = true }
        if sent then
          ui.applying = true
          props.idle = false
          for index = 1, #ui.controls do props['e' .. index] = false end
          awaiting = sent
        else
          ui.apply = false
          props.status = 'Could not start export in Fotufilm.'
        end
      end
      if awaiting then
        asked = now()
        if props.status == '' then props.status = 'Developing…' end
      end
    end
    ui.rested = ui.rested + 1
    LrTasks.sleep(tick)
  end
end

-- Waits for Fotufilm to open the photo and say what its controls are.
local function start(context, session)
  local progress = LrProgressScope { title = 'Starting Fotufilm', functionContext = context }
  local began, state = now(), nil
  while not state and now() - began < startSeconds and not progress:isCanceled() do
    session.alive()
    state = session.read()
    if not state then LrTasks.sleep(0.1) end
  end
  progress:done()
  return state
end

-- options.kind: 'film' or 'negative'. options.adjusted works on copies of the photos with
-- their Lightroom adjustments, not the files themselves.
function Panel.run(options)
  LrFunctionContext.postAsyncTaskWithContext('Fotufilm', function(context)
    LrDialogs.attachErrorDialogToFunctionContext(context)
    if not RoundTrip.supported() then return end
    local catalog = LrApplication.activeCatalog()
    local prepared = RoundTrip.prepare(catalog,
      { kind = options.kind, adjusted = options.adjusted, picture = 'window' })
    if not prepared then return end
    local entries = prepared.entries
    local cleaned, released, sessionClosed = false, false, false
    local session, ui

    local function cleanupTempCopies()
      if cleaned then return end
      cleaned = true
      for _, entry in ipairs(entries) do
        if entry.source ~= entry.original and LrFileUtils.exists(entry.source) then
          LrFileUtils.delete(entry.source)
        end
      end
    end

    local function releaseEntries()
      if released then return end
      released = true
      RoundTrip.release(entries)
    end

    local function closeWindow()
      if not ui or ui.closed then return end
      if ui.window then ui.window.close() else ui.closed = true end
    end

    if context and context.addCleanupHandler then
      context:addCleanupHandler(function()
        if session and not sessionClosed then
          sessionClosed = true
          session.cancel()
          session.send { close = true }
        end
        closeWindow()
        cleanupTempCopies()
        releaseEntries()
      end)
    end

    session = newSession(prepared.folder)
    session.alive()
    if not RoundTrip.open(prepared.request, true) then
      sessionClosed = true
      cleanupTempCopies()
      releaseEntries()
      RoundTrip.notInstalled()
      return
    end
    local state = start(context, session)
    -- Whether Fotufilm shows the photograph in its own window; the panel does otherwise.
    local windowed = state ~= nil and plain(state.picture) == 'window'
    if not state or not plain(state.photo) or not (windowed or plain(state.preview))
        or type(state.controls) ~= 'table' or #state.controls == 0 then
      sessionClosed = true
      session.cancel()
      session.send { close = true }
      cleanupTempCopies()
      releaseEntries()
      LrDialogs.message('Fotufilm could not open the photo',
        state and plain(state.error) or 'Fotufilm Desktop did not answer. Update it and try again.',
        'warning')
      return
    end

    local f = LrView.osFactory()
    local props = LrBinding.makePropertyTable(context)
    ui = {
      controls = state.controls, shown = {}, items = {}, changed = {}, unsent = {}, pending = {},
      windowed = windowed, rest = windowed and 0 or restTicks, rested = restTicks,
    }
    local view, firstTab = tabs(f, state.controls)
    props.tab = firstTab
    props.idle = true
    props.status = ''
    props.apply = #entries == 1 and 'Apply' or ('Apply to ' .. #entries .. ' Photos')
    show(props, ui, state)
    watch(props, ui, #state.controls)

    local bind = LrView.bind
    local status = f:static_text {
      title = bind('status'), width = windowed and 470 or 520, height_in_lines = 2,
    }
    local buttons = f:row {
      f:push_button {
        title = 'Reset', enabled = bind('idle'),
        action = function() ui.reset = true end,
      },
      f:spacer { fill_horizontal = 1 },
      f:push_button { title = 'Cancel', action = closeWindow },
      f:push_button {
        title = bind('apply'), enabled = bind('idle'),
        action = function() ui.apply = true end,
      },
    }
    local contents
    if windowed then
      contents = f:column {
        bind_to_object = props,
        spacing = f:control_spacing(),
        view, status, buttons,
      }
    else
      contents = f:row {
        bind_to_object = props,
        spacing = f:dialog_spacing(),
        f:column { spacing = f:control_spacing(), f:picture { value = bind('preview') }, status },
        f:column { spacing = f:control_spacing(), view, buttons },
      }
    end
    LrDialogs.presentFloatingDialog(_PLUGIN, {
      title = 'Fotufilm · ' .. entries[1].name
        .. (#entries > 1 and (' and ' .. (#entries - 1) .. ' more') or ''),
      save_frame = 'fotufilmPanel',
      onShow = function(window) ui.window = window end,
      windowWillClose = function() ui.closed = true end,
      contents = contents,
    })

    serve(session, props, ui)
    -- If closed while Apply is in flight, signal cancel immediately and wait briefly for Fotufilm
    -- to stop so no orphan TIFF is placed after reserved names are released.
    if ui.applying and not ui.finished then
      sessionClosed = true
      session.cancel()
      session.send { close = true }
      local stopped = now()
      while now() - stopped < 5 do
        local finalState = session.read()
        if finalState then
          if type(plain(finalState.saved)) == 'table' then ui.saved = plain(finalState.saved) end
          if finalState.status == 'done' or finalState.status == 'canceled' then break end
        end
        if session.pid and not Panel.processAlive(session.pid) then
          local lastState = session.read()
          if lastState and type(plain(lastState.saved)) == 'table' then
            ui.saved = plain(lastState.saved)
          end
          break
        end
        LrTasks.sleep(tick)
      end
    else
      sessionClosed = true
      session.send { close = true }
    end
    closeWindow()

    -- Delete temporary Lightroom-adjusted 16-bit TIFFs now that the panel session is over.
    cleanupTempCopies()

    -- What Apply wrote comes into the catalogue, stacked with the photos it came from.
    local saved, added, missing = {}, {}, {}
    for _, path in ipairs(ui.saved or {}) do saved[path] = true end
    for _, entry in ipairs(entries) do
      if saved[entry.result] and LrFileUtils.exists(entry.result) then
        local photo = RoundTrip.bringBack(catalog, entry)
        if photo then added[#added + 1] = photo else missing[#missing + 1] = entry.result end
      end
    end
    releaseEntries()
    if #added > 0 then catalog:setSelectedPhotos(added[1], added) end
    if ui.problem then
      local heading = ui.crashed and not ui.applying
        and 'Fotufilm stopped unexpectedly'
        or 'Some photos were not exported'
      LrDialogs.message(heading, ui.problem, 'warning')
    end
    if #missing > 0 then
      LrDialogs.message('Some photos from Fotufilm were not added to the catalogue',
        'They are saved beside their originals:\n' .. table.concat(missing, '\n'), 'warning')
    end
  end)
end

return Panel
