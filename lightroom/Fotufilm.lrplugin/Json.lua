-- JSON text for the request Fotufilm reads: strings, numbers, booleans, lists and records.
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

-- A table with a first element is a list; any other table is a record, its keys in order.
function Json.encode(value)
  local kind = type(value)
  if kind == 'string' then return text(value) end
  if kind == 'number' or kind == 'boolean' then return tostring(value) end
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

return Json
