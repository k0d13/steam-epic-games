-- Taken before anything loads, so what the modules add is their FFI
local builtins = {}
-- selene: allow(global_usage)
for name in pairs(_G) do
  builtins[name] = true
end

local account = require("epic.account")
local fs = require("fs")
local library = require("steam.library")
local log = require("core.log")
local millennium = require("millennium")
local paths = require("core.paths")
local shell = require("core.shell")
local utils = require("utils")

-- These only define ffi functions, so nothing else requires them
require("jobs.start")
require("steam.achievements")
require("steam.cloud")
require("steam.friends")
require("steam.info")
require("steam.playtime")
require("steam.shortcuts")
require("steam.sizes")

log.trace_calls(builtins)

local function on_load()
  local started = utils.time_ms()
  log.info("---- Backend loading on " .. (paths.IS_WINDOWS and "Windows" or "Linux"))
  log.info("Millennium " .. tostring(millennium.version()) .. ", " .. _VERSION)

  -- Left behind by versions that ran commands through a PowerShell daemon, and pcall'd
  -- because one still running from before a reload holds its lock file
  pcall(fs.remove_all, paths.DATA .. "/daemon")
  shell.clean_up()

  -- Cache only, so the first GetLibrary is answered from disk
  library.load()

  millennium.ready()
  log.info("Backend loaded in " .. (utils.time_ms() - started) .. "ms, waiting for frontend...")
end

local function on_frontend_loaded()
  -- Starts the download of legendary if it's missing, and reading the account, without waiting
  -- on either, as Millennium holds every plugin's calls while one of ours is busy
  account.status()
  log.info("Frontend loaded")
end

local function on_unload()
  log.info("Backend unloaded")
end

return {
  on_load = on_load,
  on_frontend_loaded = on_frontend_loaded,
  on_unload = on_unload,
  patches = require("patches"),
}
