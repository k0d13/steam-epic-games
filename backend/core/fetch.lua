local cache = require("core.cache")
local http = require("http")
local log = require("core.log")
local utils = require("utils")

local fetch = {}

---@param url string
---@return table|nil document
---@return boolean missing The server answered, and it has no such page
function fetch.json(url)
  local started = utils.time_ms()
  local response, err = http.get(url, { timeout = 10 })
  local elapsed = utils.time_ms() - started
  if not response then
    log.warn("Could not reach " .. log.url(url) .. " in " .. elapsed .. "ms: " .. tostring(err))
    return nil, false
  end
  log.request(url, response.status, elapsed)

  if response.status == 404 then
    return nil, true
  end

  local decoded = response.status == 200 and cache.decode(response.body) or nil
  if type(decoded) ~= "table" then
    log.warn(log.url(url) .. " answered " .. response.status)
  end
  return decoded, false
end

return fetch
