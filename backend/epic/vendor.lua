local datetime = require("datetime")
local fs = require("fs")
local http = require("http")
local log = require("core.log")
local paths = require("core.paths")
local shell = require("core.shell")
local utils = require("utils")

-- legendary, pinned by tag and SHA-256 so a compromised release can't swap the exe
-- (GPL-3.0, fetched unmodified and never redistributed by us)
--
-- To upgrade, bump LEGENDARY_VERSION and set LEGENDARY_SHA256 to the asset's digest from
--   curl -sL https://api.github.com/repos/legendary-gl/legendary/releases/latest

local vendor = {}

local LEGENDARY_VERSION = "0.21.0"
local LEGENDARY_ASSET = paths.IS_WINDOWS and "legendary_windows_x64.exe" or "legendary_linux_x64"
local LEGENDARY_SHA256 = paths.IS_WINDOWS
    and "4c01a14c0acb0c46069b197ae7212ea4ea6b861661126ca0593cdac31658fb01"
  or "c83d1595a9e2cbae4e66b69ecaa1f8649da99b617a72f93312d342e6a5a799c7"

local LEGENDARY_URL = "https://github.com/legendary-gl/legendary/releases/download/"
  .. LEGENDARY_VERSION
  .. "/"
  .. LEGENDARY_ASSET

-- Unversioned because every Steam shortcut points here, and the hash check catches upgrades
local DIR = paths.DATA .. "/vendor"
local PATH = DIR .. (paths.IS_WINDOWS and "/legendary.exe" or "/legendary")

-- On Linux legendary is a Python 3.14 zipapp, and Steam may not see a python3 at all (NixOS,
-- Steam's own runtime) or one of the right version, so it runs on a Python we fetch, from
-- python-build-standalone (MPL-2.0 and others, fetched unmodified). PATH becomes a script
-- that starts it, which keeps every shortcut and call site pointing at one file
local PYZ = DIR .. "/legendary.pyz"
local PYTHON_VERSION = "3.14.11"
local PYTHON_URL = "https://github.com/astral-sh/python-build-standalone/releases/download/20261215/"
  .. "cpython-3.14.11%2B20261215-x86_64-unknown-linux-gnu-install_only_stripped.tar.gz"
local PYTHON_SHA256 = "af8720bd1e0d71d84f3da6cbf0d8ac93fc1bc381e868f173c880a3f134bd0b19"
local PYTHON_DIR = DIR .. "/python-" .. PYTHON_VERSION

-- certutil exits with 0x80070020, and attempts land about a second apart as ping waits
-- that long between its two
local SHARING_VIOLATION = 2147942432
local LOCKED_ATTEMPTS = 10

---Lowercase SHA-256 via certutil, which ships with Windows, or coreutils' sha256sum
---@param path string
---@return string|nil
local function digest(path)
  if not paths.IS_WINDOWS then
    local output, code = shell.run("sha256sum", { path })
    if code ~= 0 then
      log.warn("sha256sum could not hash " .. path .. ", exited " .. code)
      return nil
    end
    local hash = output:match("^(%x+)")
    return hash and #hash == 64 and hash:lower() or nil
  end

  -- A virus scan holds a fresh exe for a moment, failing certutil with a sharing violation
  local output, code
  for attempt = 1, LOCKED_ATTEMPTS do
    output, code = shell.run("certutil", { "-hashfile", shell.native_path(path), "SHA256" })
    if code ~= SHARING_VIOLATION or attempt == LOCKED_ATTEMPTS then
      break
    end
    shell.run("ping", { "-n", "2", "127.0.0.1" })
  end
  if code ~= 0 then
    log.warn("certutil could not hash " .. path .. ", exited " .. code)
    return nil
  end

  -- Line by line, or the banner and trailer glue hex onto the digits, and spaces go
  -- because older certutil prints the hash in byte pairs
  for line in output:gmatch("[^\r\n]+") do
    local hash = line:gsub("%s", ""):match("^%x+$")
    if hash and #hash == 64 then
      return hash:lower()
    end
  end

  return nil
end

-- A failed download isn't retried on every status poll
local RETRY_SECONDS = 60
local failed_at = 0
local failure

---@param message string
---@return nil
---@return string
local function fail(message)
  failed_at = datetime.unix()
  failure = message
  return nil, message
end

local function recently_failed()
  return failure ~= nil and datetime.unix() - failed_at < RETRY_SECONDS
end

---Millennium's own libcurl, as Steam's PATH may have no curl or wget, like on NixOS
---@param url string
---@param target string
---@param name string
---@return boolean ok
local function download(url, target, name)
  -- Timed out, as a stalled connection would otherwise hold the Lua state forever
  local started = datetime.unix()
  local result, err = http.download(url, target, { timeout = 300 })
  local elapsed = datetime.unix() - started
  if result and result.status == 200 and fs.is_file(target) then
    log.info("Downloaded " .. name .. " in " .. elapsed .. "s")
    return true
  end

  log.warn(
    "Download failed after " .. elapsed .. "s: " .. tostring(err or (result and result.status))
  )
  if fs.is_file(target) then
    fs.remove(target)
  end
  return false
end

---For a retry the user asked for, which shouldn't wait out RETRY_SECONDS
function vendor.retry()
  failure = nil
end

---legendary itself at target, downloaded unless one matching the pin is there
---@param target string
---@return string|nil path
---@return string? error
local function ensure_legendary(target)
  if fs.is_file(target) then
    if digest(target) == LEGENDARY_SHA256 then
      return target
    end
    log.warn("Vendored legendary does not match the pin, refetching")
    fs.remove(target)
  end

  if recently_failed() then
    return nil, failure
  end

  -- A temporary name, so an interrupted download never passes for the binary
  local partial = target .. ".part"
  fs.create_directories(DIR)
  if fs.is_file(partial) then
    fs.remove(partial)
  end

  log.info("Fetching legendary " .. LEGENDARY_VERSION .. " from " .. LEGENDARY_URL)
  if not download(LEGENDARY_URL, partial, "legendary") then
    return fail("Could not download legendary. Check your connection and try again.")
  end

  local actual = digest(partial)
  if actual ~= LEGENDARY_SHA256 then
    fs.remove(partial)
    log.error("Checksum mismatch: expected " .. LEGENDARY_SHA256 .. ", got " .. tostring(actual))
    return fail("The downloaded legendary did not match its checksum, so it was discarded.")
  end

  if not paths.IS_WINDOWS then
    shell.run("chmod", { "+x", partial })
  end

  if not fs.rename(partial, target) then
    fs.remove(partial)
    return fail("Could not move the downloaded legendary into " .. target)
  end

  failure = nil
  log.info("Vendored legendary " .. LEGENDARY_VERSION .. " to " .. target)
  return target
end

---@return string|nil python
---@return string? error
local function ensure_python()
  local python = PYTHON_DIR .. "/bin/python3"
  if fs.is_file(python) then
    return python
  end

  if recently_failed() then
    return nil, failure
  end

  local archive = DIR .. "/python.tar.gz.part"
  local staging = DIR .. "/python.part"
  fs.create_directories(DIR)
  pcall(fs.remove_all, archive)
  pcall(fs.remove_all, staging)

  log.info("Fetching Python " .. PYTHON_VERSION .. " from " .. PYTHON_URL)
  if not download(PYTHON_URL, archive, "Python") then
    return fail("Could not download Python for legendary. Check your connection and try again.")
  end

  local actual = digest(archive)
  if actual ~= PYTHON_SHA256 then
    fs.remove(archive)
    log.error("Checksum mismatch: expected " .. PYTHON_SHA256 .. ", got " .. tostring(actual))
    return fail("The downloaded Python did not match its checksum, so it was discarded.")
  end

  -- Unpacked beside its final home and moved in, so a half-extracted Python never passes
  fs.create_directories(staging)
  local _, code = shell.run("tar", { "-xzf", archive, "-C", staging, "--strip-components=1" })
  fs.remove(archive)
  if code ~= 0 or not fs.is_file(staging .. "/bin/python3") then
    pcall(fs.remove_all, staging)
    return fail("Could not unpack Python for legendary, Steam may not have tar.")
  end

  if not fs.rename(staging, PYTHON_DIR) then
    pcall(fs.remove_all, staging)
    return fail("Could not move Python into " .. PYTHON_DIR)
  end

  failure = nil
  log.info("Vendored Python " .. PYTHON_VERSION .. " to " .. PYTHON_DIR)
  return python
end

---@param python string
---@return string|nil path
---@return string? error
local function write_launcher(python)
  local script = "#!/bin/sh\nunset PYTHONHOME PYTHONPATH\nexec "
    .. shell.sh_quote(python)
    .. " "
    .. shell.sh_quote(PYZ)
    .. ' "$@"\n'
  if utils.read_file(PATH) == script then
    return PATH
  end

  local ok, err = utils.write_file(PATH, script)
  if not ok then
    return fail("Could not write the legendary launcher: " .. tostring(err))
  end
  shell.run("chmod", { "+x", PATH })
  return PATH
end

---Downloaded once per version, holding the Lua state until it lands
---@return string|nil path
---@return string? error
function vendor.ensure()
  if paths.IS_WINDOWS then
    return ensure_legendary(PATH)
  end

  -- Before the Python bundle, legendary itself was the file at PATH
  if not fs.is_file(PYZ) and fs.is_file(PATH) and digest(PATH) == LEGENDARY_SHA256 then
    fs.rename(PATH, PYZ)
  end

  local pyz, err = ensure_legendary(PYZ)
  if not pyz then
    return nil, err
  end

  local python
  python, err = ensure_python()
  if not python then
    return nil, err
  end

  return write_launcher(python)
end

return vendor
