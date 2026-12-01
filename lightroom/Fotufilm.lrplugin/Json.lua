-- JSON text for the request Fotufilm reads, and the reading of what Fotufilm answers: strings,
-- numbers, booleans, lists and records.
local Json = {}

local escapes = {
  ['"'] = '\\"', ['\\'] = '\\\\', ['\b'] = '\\b', ['\f'] = '\\f',
  ['\n'] = '\\n', ['\r'] = '\\r', ['\t'] = '\\t',
}

local function text(value)
  return '"' .. value:gsub('[%c"\\]', function(c)
    return escapes[c] or string.format('\\u%04x', c:byte())
  end) .. '"'
end

-- What a JSON null reads as inside a list or a record, where nil would leave a hole.
Json.null = {}
-- Sentinel for encoding an empty JSON array (`[]`) rather than an empty object (`{}`).
Json.emptyArray = {}

-- A table with a first element is a list; any other table is a record, its keys in order.
function Json.encode(value)
  if value == Json.null then return 'null' end
  if value == Json.emptyArray then return '[]' end
  local kind = type(value)
  if kind == 'string' then return text(value) end
  if kind == 'boolean' then return tostring(value) end
  if kind == 'number' then
    if value ~= value or value == math.huge or value == -math.huge then return 'null' end
    return tostring(value)
  end
  if kind ~= 'table' then return 'null' end
  local parts = {}
  if value[1] ~= nil then
    for _, item in ipairs(value) do parts[#parts + 1] = Json.encode(item) end
    return '[' .. table.concat(parts, ',') .. ']'
  end
  local keys = {}
  for key in pairs(value) do keys[#keys + 1] = tostring(key) end
  table.sort(keys)
  for _, key in ipairs(keys) do
    parts[#parts + 1] = text(key) .. ':' .. Json.encode(value[key])
  end
  return '{' .. table.concat(parts, ',') .. '}'
end

local unescapes = { b = '\b', f = '\f', n = '\n', r = '\r', t = '\t' }

-- A code point as UTF-8.
local function utf8(code)
  if code < 0x80 then return string.char(code) end
  if code < 0x800 then
    return string.char(0xC0 + math.floor(code / 0x40), 0x80 + code % 0x40)
  end
  if code < 0x10000 then
    return string.char(0xE0 + math.floor(code / 0x1000), 0x80 + math.floor(code / 0x40) % 0x40,
      0x80 + code % 0x40)
  end
  return string.char(0xF0 + math.floor(code / 0x40000), 0x80 + math.floor(code / 0x1000) % 0x40,
    0x80 + math.floor(code / 0x40) % 0x40, 0x80 + code % 0x40)
end

-- Reads JSON text: a record as a table by key, a list as a table by position, null as
-- Json.null. Answers nil and what is wrong for text that is not JSON.
function Json.decode(text)
  local at = 1
  local value

  local function fail(what)
    error({ json = what .. ' at character ' .. at }, 0)
  end

  local function space()
    at = text:find('[^ \t\r\n]', at) or #text + 1
  end

  local function word(spelled, result)
    if text:sub(at, at + #spelled - 1) ~= spelled then fail('unexpected text') end
    at = at + #spelled
    return result
  end

  local function str()
    local parts = {}
    at = at + 1
    while true do
      local stop = text:find('["\\]', at)
      if not stop then fail('an unfinished string') end
      parts[#parts + 1] = text:sub(at, stop - 1)
      if text:sub(stop, stop) == '"' then
        at = stop + 1
        return table.concat(parts)
      end
      local escape = text:sub(stop + 1, stop + 1)
      if escape == 'u' then
        local code = tonumber(text:sub(stop + 2, stop + 5), 16)
        if not code then fail('a bad escape') end
        at = stop + 6
        -- A pair of surrogates is one character beyond the first sixty-five thousand.
        if code >= 0xD800 and code < 0xDC00 and text:sub(at, at + 1) == '\\u' then
          local low = tonumber(text:sub(at + 2, at + 5), 16)
          if low and low >= 0xDC00 and low < 0xE000 then
            code = 0x10000 + (code - 0xD800) * 0x400 + (low - 0xDC00)
            at = at + 6
          end
        end
        parts[#parts + 1] = utf8(code)
      else
        parts[#parts + 1] = unescapes[escape] or escape
        at = stop + 2
      end
    end
  end

  local function list()
    local items = {}
    at = at + 1
    space()
    if text:sub(at, at) == ']' then
      at = at + 1
      return items
    end
    while true do
      items[#items + 1] = value()
      space()
      local next = text:sub(at, at)
      at = at + 1
      if next == ']' then return items end
      if next ~= ',' then fail('a list without its end') end
    end
  end

  local function record()
    local fields = {}
    at = at + 1
    space()
    if text:sub(at, at) == '}' then
      at = at + 1
      return fields
    end
    while true do
      space()
      if text:sub(at, at) ~= '"' then fail('a record without a name') end
      local key = str()
      space()
      if text:sub(at, at) ~= ':' then fail('a name without a value') end
      at = at + 1
      fields[key] = value()
      space()
      local next = text:sub(at, at)
      at = at + 1
      if next == '}' then return fields end
      if next ~= ',' then fail('a record without its end') end
    end
  end

  function value()
    space()
    local first = text:sub(at, at)
    if first == '{' then return record() end
    if first == '[' then return list() end
    if first == '"' then return str() end
    if first == 't' then return word('true', true) end
    if first == 'f' then return word('false', false) end
    if first == 'n' then return word('null', Json.null) end
    local number = text:match('^-?%d+%.?%d*[eE]?[+-]?%d*', at)
    if not number or not tonumber(number) then fail('unexpected text') end
    at = at + #number
    return tonumber(number)
  end

  local ok, result = pcall(function()
    local read = value()
    space()
    if at <= #text then fail('text after the end') end
    return read
  end)
  if ok then return result end
  return nil, type(result) == 'table' and result.json or tostring(result)
end

return Json
