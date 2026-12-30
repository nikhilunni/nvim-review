-- What is remembered between requests to GitHub, and for how long.
--
--   kind      key                                   kept for
--   inbox     host + search text + row limit        `cache.inbox` seconds in memory;
--                                                   on disk as a placeholder for the
--                                                   next start (always re-checked)
--   stack     host + repository + number + the      `cache.stack` seconds in memory
--             pull request's two branch names
--   behind    host + repository + the two commit    for good, in memory: the answer for
--             ids being compared                    a pair of commits never changes
--
-- A pull request's own data (description, checks, threads) is never served
-- from here: it is what a review is about and it changes under you.
local config = require("nvim-review.config")

local M = {}

---@type table<string, table<string, { at: number, value: any }>>
local memory = {}

local DISK_RETENTION = 7 * 24 * 3600

local function now()
  return os.time()
end

--- Seconds a kind is kept in memory. 0 turns that cache off; nil means for good.
function M.ttl(kind)
  local opts = config.options.cache or {}
  if kind == "behind" then
    return nil
  end
  return tonumber(opts[kind]) or 0
end

--- A value no older than the kind's lifetime, with its age in seconds.
function M.get(kind, key)
  local entry = memory[kind] and memory[kind][key]
  if not entry then
    return nil
  end
  local ttl = M.ttl(kind)
  local age = now() - entry.at
  if ttl and age >= ttl then
    return nil
  end
  return entry.value, age
end

--- The stored value whatever its age (to patch it in place, or to show while reloading).
function M.peek(kind, key)
  local entry = memory[kind] and memory[kind][key]
  if entry then
    return entry.value, now() - entry.at
  end
end

function M.put(kind, key, value, at)
  memory[kind] = memory[kind] or {}
  memory[kind][key] = { at = at or now(), value = value }
end

--- Forget one kind, or only its keys that start with `prefix`.
function M.drop(kind, prefix)
  if not prefix then
    memory[kind] = nil
    return
  end
  for key in pairs(memory[kind] or {}) do
    if key:sub(1, #prefix) == prefix then
      memory[kind][key] = nil
    end
  end
end

function M.clear()
  memory = {}
end

-- ── disk ────────────────────────────────────────────────────────────────

local function dir()
  return vim.fn.stdpath("cache") .. "/nvim-review/responses"
end

local function file_for(kind, key)
  return ("%s/%s-%s.json"):format(dir(), kind, vim.fn.sha256(key):sub(1, 24))
end

--- Remove files nobody has written for a week.
local pruned = false
local function prune()
  if pruned then
    return
  end
  pruned = true
  local limit = now() - DISK_RETENTION
  for name, kind in vim.fs.dir(dir()) do
    if kind == "file" then
      local path = dir() .. "/" .. name
      local stat = vim.uv.fs_stat(path)
      if stat and stat.mtime.sec < limit then
        os.remove(path)
      end
    end
  end
end

--- Write a value to disk. Failures are ignored: this is only a convenience.
function M.save(kind, key, value)
  pcall(function()
    vim.fn.mkdir(dir(), "p")
    prune()
    local path = file_for(kind, key)
    local tmp = path .. ".tmp"
    local fd = assert(io.open(tmp, "w"))
    fd:write(vim.json.encode({ key = key, at = now(), value = value }))
    fd:close()
    assert(os.rename(tmp, path))
    -- Titles of private pull requests live here: keep it to the user.
    vim.uv.fs_chmod(path, 384) -- 0600
  end)
end

--- Read a value written by an earlier session: value, age in seconds.
function M.load(kind, key)
  local ok, value, age = pcall(function()
    local fd = io.open(file_for(kind, key), "r")
    if not fd then
      return nil
    end
    local text = fd:read("*a")
    fd:close()
    local decoded = vim.json.decode(text, { luanil = { object = true, array = true } })
    if type(decoded) ~= "table" or decoded.key ~= key or now() - decoded.at > DISK_RETENTION then
      return nil
    end
    return decoded.value, now() - decoded.at
  end)
  if ok then
    return value, age
  end
end

return M
