--# selene: allow(unused_variable, global_usage)
local datetime = require("datetime")
local fs = require("fs")
local json = require("json")
local paths = require("core.paths")
local utils = require("utils")

-- Millennium 3.5 drops the reply to any call that writes through its logger, so the
-- backend logs to its own file

local log = {}

local PATH = paths.DATA .. "/plugin.log"
local MAX_LINES = 10000

-- Millennium runs one plugin call at a time, so a call this slow stalls every plugin
local SLOW_MS = 250
local SLOW_REQUEST_MS = 3000

-- The log ends up pasted into public issues
local SECRET_ARGS = { SignIn = true }
-- Writes the log itself, and is already batched
local UNTRACED = { WriteLog = true }

local traceback = debug and debug.traceback or tostring

fs.create_directories(paths.DATA)

-- Held in memory so dropping the oldest line doesn't mean reading the file back
local lines = {}
for line in (utils.read_file(PATH) or ""):gmatch("[^\n]+") do
  table.insert(lines, line)
end
local function trim()
  local kept = {}
  for index = #lines - MAX_LINES + 1, #lines do
    table.insert(kept, lines[index])
  end
  lines = kept
  utils.write_file(PATH, table.concat(lines, "\n") .. "\n")
end

-- Also trimmed at load, or quiet sessions would keep appending to an oversized file
if #lines > MAX_LINES then
  trim()
end

local function write(level, message)
  local line = datetime.format(datetime.now()) .. " " .. level .. " " .. message
  table.insert(lines, line)

  -- Trimmed in batches, since a trim rewrites the whole file
  if #lines > MAX_LINES * 2 then
    trim()
  else
    utils.append_file(PATH, line .. "\n")
  end
end

---@param message string
function log.info(message)
  write("INFO", message)
end

---@param message string
function log.warn(message)
  write("WARN", message)
end

---@param message string
function log.error(message)
  write("ERROR", message)
end

---Without the query or account ids, which have no place in a public issue
---@param url string
function log.url(url)
  return (url:gsub("%?.*", ""):gsub(string.rep("%x", 32), "<id>"))
end

---@param url string
---@param status integer
---@param elapsed integer Milliseconds
function log.request(url, status, elapsed)
  local message = log.url(url) .. " answered " .. status .. " in " .. elapsed .. "ms"
  if elapsed >= SLOW_REQUEST_MS then
    log.warn(message)
  else
    log.info(message)
  end
end

---Cut short, as an icon or a long output can run to megabytes
---@param text string
---@param limit? integer
function log.clip(text, limit)
  limit = limit or 300
  text = utils.trim(text):gsub("%s*\r?\n%s*", " | ")
  return #text > limit and text:sub(1, limit) .. "..." or text
end

local function describe(args, count)
  local parts = {}
  for index = 1, count do
    local ok, encoded = pcall(json.encode, args[index])
    parts[index] = ok and encoded or tostring(args[index])
  end
  return log.clip(table.concat(parts, ", "), 200)
end

-- Fast repeats of one call, like the frontend's polls, by the call as logged
---@type table<string, { count: integer, slowest: integer, since: integer }>
local repeats = {}
local REPEAT_WINDOW_MS = 60 * 1000

-- The first of a call is logged as it happens, the rest as a count once a minute
local function fast(call, elapsed)
  local now = utils.time_ms()
  local entry = repeats[call]
  if entry and now - entry.since < REPEAT_WINDOW_MS then
    entry.count = entry.count + 1
    entry.slowest = math.max(entry.slowest, elapsed)
    return
  end

  if entry and entry.count > 0 then
    write(
      "INFO",
      call .. " ran " .. entry.count .. " more times, slowest " .. entry.slowest .. "ms"
    )
  end
  repeats[call] = { count = 0, slowest = 0, since = now }
  write("INFO", call .. " took " .. elapsed .. "ms")
end

local function traced(name, fn)
  return function(...)
    local count, args = select("#", ...), { ... }
    local started = utils.time_ms()
    -- One return value, as FFI calls only ever have the one
    local ok, result = xpcall(function()
      ---@diagnostic disable-next-line: deprecated
      return fn(unpack(args, 1, count))
    end, traceback)
    local elapsed = utils.time_ms() - started

    local function call()
      return name .. "(" .. (SECRET_ARGS[name] and "..." or describe(args, count)) .. ")"
    end

    if not ok then
      write("ERROR", call() .. " failed after " .. elapsed .. "ms: " .. tostring(result))
      error(result, 0)
    end

    if elapsed >= SLOW_MS then
      write("WARN", call() .. " took " .. elapsed .. "ms, stalling every plugin's calls")
    else
      fast(call(), elapsed)
    end
    return result
  end
end

---Times every FFI function and logs its errors with a traceback, so no call has to
---report itself
---@param builtins table<string, boolean> Globals from before the backend's modules loaded
function log.trace_calls(builtins)
  for name, value in pairs(_G) do
    if type(value) == "function" and not builtins[name] and not UNTRACED[name] then
      _G[name] = traced(name, value)
    end
  end
end

---@ffi
---@return string
function GetLogPath()
  return PATH
end

---@ffi
---The frontend's lines, sent in batches since each call waits its turn behind every plugin's
---@param batch string One "LEVEL message" per line
function WriteLog(batch)
  for line in batch:gmatch("[^\n]+") do
    local level, message = line:match("^(%u+) (.*)$")
    write(level or "INFO", "[ui] " .. (message or line))
  end
end

return log
