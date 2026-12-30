-- What is remembered between requests to GitHub, where, and for how long.
--
--   kind     key                                    memory            disk
--   inbox    host + scope + row limit               `cache.inbox` s   yes: lets the next start check for
--                                                                     changes instead of loading it all
--   pr       host + repository + number             (the session)     yes: painted at once on reopening,
--                                                                     then checked against GitHub
--   stack    host + repository + number + the       `cache.stack` s   no
--            pull request's two branch names
--   behind   host + repository + the two commit     for good          yes: the answer for a pair of
--            ids being compared                                       commits never changes
--
-- Disk entries live under stdpath("cache")/nvim-review/responses, one file
-- each, readable only by the user. A file is deleted `cache.days` days after
-- it was last written, and the oldest go first when the directory passes
-- `cache.max_mb`. A pull request's file is deleted when it is seen merged or
-- closed.
local config = require("nvim-review.config")

local M = {}

---@type table<string, table<string, { at: number, value: any }>>
local memory = {}

local function disk_opts()
  local opts = config.options.cache or {}
  return opts.disk ~= false, (tonumber(opts.days) or 7) * 24 * 3600, (tonumber(opts.max_mb) or 50) * 1024 * 1024
end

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
  local age = math.max(0, now() - entry.at)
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

--- Delete files past their age, then the oldest until the directory fits.
--- Runs once per session, on the first write.
local pruned = false
function M.prune(force)
  if pruned and not force then
    return
  end
  pruned = true
  local _, retention, max_bytes = disk_opts()
  local limit = now() - retention
  local files, total = {}, 0
  for name, kind in vim.fs.dir(dir()) do
    if kind == "file" then
      local path = dir() .. "/" .. name
      local stat = vim.uv.fs_stat(path)
      if stat and (stat.mtime.sec < limit or name:match("%.tmp$")) then
        os.remove(path)
      elseif stat then
        files[#files + 1] = { path = path, at = stat.mtime.sec, size = stat.size }
        total = total + stat.size
      end
    end
  end
  table.sort(files, function(a, b)
    return a.at < b.at
  end)
  for _, file in ipairs(files) do
    if total <= max_bytes then
      break
    end
    os.remove(file.path)
    total = total - file.size
  end
end

--- Delete one entry from disk.
function M.remove(kind, key)
  os.remove(file_for(kind, key))
end

--- Delete everything on disk and in memory. Returns the number of files removed.
function M.wipe()
  memory = {}
  local count = 0
  for name, kind in vim.fs.dir(dir()) do
    if kind == "file" and os.remove(dir() .. "/" .. name) then
      count = count + 1
    end
  end
  return count
end

--- Every value of a kind held in memory, whatever its age.
function M.each(kind)
  local out = {}
  for key, entry in pairs(memory[kind] or {}) do
    out[key] = entry.value
  end
  return out
end

--- Write a value to disk. Failures are ignored: this is only a convenience.
function M.save(kind, key, value)
  if not disk_opts() then
    return
  end
  pcall(function()
    vim.fn.mkdir(dir(), "p")
    M.prune()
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
  if not disk_opts() then
    return nil
  end
  local _, retention = disk_opts()
  local ok, value, age = pcall(function()
    local fd = io.open(file_for(kind, key), "r")
    if not fd then
      return nil
    end
    local text = fd:read("*a")
    fd:close()
    local decoded = vim.json.decode(text, { luanil = { object = true, array = true } })
    if type(decoded) ~= "table" or decoded.key ~= key or now() - decoded.at > retention then
      return nil
    end
    return decoded.value, now() - decoded.at
  end)
  if ok then
    return value, age
  end
end

return M
