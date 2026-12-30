local M = {}

local sw = vim.fn.strdisplaywidth

function M.width(s)
  return sw(s)
end

--- Cut `s` to at most `w` display cells, ending in an ellipsis when cut.
function M.trunc(s, w)
  if w <= 0 then
    return ""
  end
  if sw(s) <= w then
    return s
  end
  local n = vim.fn.strchars(s)
  while n > 0 do
    n = n - 1
    local cut = vim.fn.strcharpart(s, 0, n)
    if sw(cut) <= w - 1 then
      return cut .. "…"
    end
  end
  return "…"
end

--- Left-align `s` in `w` cells (truncating if needed).
function M.pad(s, w)
  s = M.trunc(s, w)
  return s .. string.rep(" ", w - sw(s))
end

--- Right-align `s` in `w` cells (truncating if needed).
function M.rpad(s, w)
  s = M.trunc(s, w)
  return string.rep(" ", w - sw(s)) .. s
end

local utc_offset
local function offset()
  if not utc_offset then
    local now = os.time()
    local utc = os.date("!*t", now)
    utc.isdst = os.date("*t", now).isdst
    utc_offset = os.difftime(now, os.time(utc))
  end
  return utc_offset
end

--- Seconds since the epoch for an ISO-8601 UTC timestamp.
function M.parse_time(iso)
  if type(iso) ~= "string" then
    return nil
  end
  local y, mo, d, h, mi, s = iso:match("^(%d+)-(%d+)-(%d+)T(%d+):(%d+):(%d+)")
  if not y then
    return nil
  end
  return os.time({ year = y, month = mo, day = d, hour = h, min = mi, sec = s }) + offset()
end

--- Compact age such as "2h" or "3d".
function M.ago(iso)
  local t = M.parse_time(iso)
  if not t then
    return ""
  end
  local diff = math.max(0, os.time() - t)
  if diff < 60 then
    return "now"
  elseif diff < 3600 then
    return math.floor(diff / 60) .. "m"
  elseif diff < 86400 then
    return math.floor(diff / 3600) .. "h"
  elseif diff < 86400 * 30 then
    return math.floor(diff / 86400) .. "d"
  elseif diff < 86400 * 365 then
    return math.floor(diff / (86400 * 30)) .. "mo"
  end
  return math.floor(diff / (86400 * 365)) .. "y"
end

--- Wrap text to `w` display cells; keeps existing line breaks.
---@return string[]
function M.wrap(text, w)
  local out = {}
  for _, line in ipairs(vim.split(text or "", "\n", { plain = true })) do
    line = line:gsub("\r$", ""):gsub("\t", "    ")
    if sw(line) <= w then
      out[#out + 1] = line
    else
      local indent = line:match("^%s*")
      if sw(indent) > w / 2 then
        indent = ""
      end
      local cur = ""
      for word in line:gmatch("%S+") do
        local candidate = cur == "" and (indent .. word) or (cur .. " " .. word)
        if sw(candidate) <= w then
          cur = candidate
        else
          if cur ~= "" then
            out[#out + 1] = cur
          end
          cur = indent .. word
          while sw(cur) > w do
            -- A single word wider than the box: hard split.
            local n = vim.fn.strchars(cur)
            local take = n
            while take > 1 and sw(vim.fn.strcharpart(cur, 0, take)) > w do
              take = take - 1
            end
            out[#out + 1] = vim.fn.strcharpart(cur, 0, take)
            cur = vim.fn.strcharpart(cur, take)
          end
        end
      end
      out[#out + 1] = cur
    end
  end
  return out
end

--- Shorten a directory to fit `w` cells by eliding the middle.
function M.short_dir(dir, w)
  if sw(dir) <= w then
    return dir
  end
  local parts = vim.split(dir, "/", { plain = true })
  if #parts <= 2 then
    return M.trunc(dir, w)
  end
  local head, tail = { parts[1] }, { parts[#parts] }
  local i, j = 2, #parts - 1
  local function joined()
    local t = vim.list_extend(vim.list_extend({}, head), { "…" })
    for k = #tail, 1, -1 do
      t[#t + 1] = tail[k]
    end
    return table.concat(t, "/")
  end
  while i <= j do
    tail[#tail + 1] = parts[j]
    if sw(joined()) > w then
      tail[#tail] = nil
      break
    end
    j = j - 1
    if i <= j then
      head[#head + 1] = parts[i]
      if sw(joined()) > w then
        head[#head] = nil
        break
      end
      i = i + 1
    end
  end
  return M.trunc(joined(), w)
end

local toasts = {}

--- A short-lived note in the top-right corner. Used for messages too long
--- for the command line, where they would stop everything with a
--- "Press ENTER" prompt.
local function toast(msg, level)
  local width = math.min(64, vim.o.columns - 6)
  local lines = M.wrap(msg, width - 2)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  local row = 1
  for _, t in ipairs(toasts) do
    if vim.api.nvim_win_is_valid(t.win) then
      row = math.max(row, t.row + t.height + 2)
    end
  end
  if row + #lines + 2 > vim.o.lines - 2 then
    row = 1
  end
  local hl = ({
    [vim.log.levels.ERROR] = "NvimReviewErr",
    [vim.log.levels.WARN] = "NvimReviewWarn",
  })[level] or "NvimReviewBorder"
  local ok, win = pcall(vim.api.nvim_open_win, buf, false, {
    relative = "editor",
    anchor = "NE",
    row = row,
    col = vim.o.columns - 1,
    width = width,
    height = #lines,
    style = "minimal",
    border = "rounded",
    title = " Review ",
    focusable = false,
    noautocmd = true,
    zindex = 250,
  })
  if not ok then
    vim.notify("nvim-review: " .. msg, level)
    return
  end
  vim.wo[win].winhighlight = "FloatBorder:" .. hl .. ",FloatTitle:" .. hl
  local entry = { win = win, row = row, height = #lines }
  toasts[#toasts + 1] = entry
  vim.defer_fn(function()
    if vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_close, win, true)
    end
    for i, t in ipairs(toasts) do
      if t == entry then
        table.remove(toasts, i)
        break
      end
    end
  end, 3500 + 45 * #msg)
end

local function stock_notify()
  local info = debug.getinfo(vim.notify, "S")
  return info and info.source:find("vim/_editor.lua", 1, true) ~= nil
end

--- Where the plugin's messages are kept: `:Review log` opens it.
function M.log_path()
  return vim.fn.stdpath("log") .. "/nvim-review.log"
end

local LOG_MAX = 256 * 1024

--- Append a line to the log. Every message the plugin shows goes here too,
--- because one shown in a corner note is gone once it fades. The file is
--- started afresh (keeping one old copy) when it passes 256 KB.
function M.log(level, msg)
  pcall(function()
    local path = M.log_path()
    local stat = vim.uv.fs_stat(path)
    if stat and stat.size > LOG_MAX then
      os.rename(path, path .. ".1")
    end
    local fd = assert(io.open(path, "a"))
    fd:write(("%s %-5s %s\n"):format(os.date("%Y-%m-%d %H:%M:%S"), level, (tostring(msg):gsub("\n", "\n      "))))
    fd:close()
  end)
end

local level_names = { [vim.log.levels.ERROR] = "ERROR", [vim.log.levels.WARN] = "WARN" }

function M.notify(msg, level)
  M.log(level_names[level] or "INFO", msg)
  vim.schedule(function()
    level = level or vim.log.levels.INFO
    local text = "nvim-review: " .. msg
    local fits = not text:find("\n", 1, true) and sw(text) < vim.o.columns - 14
    -- A notification plugin, if the user has one, knows best how to show it.
    if fits or not stock_notify() or #vim.api.nvim_list_uis() == 0 then
      vim.notify(text, level)
    else
      toast(msg, level)
    end
  end)
end

function M.warn(msg)
  M.notify(msg, vim.log.levels.WARN)
end

function M.err(msg)
  M.notify(msg, vim.log.levels.ERROR)
end

--- Open a URL in the browser.
function M.open_url(url)
  if url and url ~= "" then
    vim.ui.open(url)
  end
end

--- Yes/no confirmation. `cb` runs only on yes.
function M.confirm(question, cb)
  vim.ui.select({ "Yes", "No" }, { prompt = question }, function(choice)
    if choice == "Yes" then
      cb()
    end
  end)
end

local state_path = vim.fn.stdpath("state") .. "/nvim-review/state.json"
local state_cache

--- Small persistent store (snoozes and similar local-only data).
function M.state()
  if state_cache then
    return state_cache
  end
  local f = io.open(state_path, "r")
  if f then
    local ok, decoded = pcall(vim.json.decode, f:read("*a"))
    f:close()
    if ok and type(decoded) == "table" then
      state_cache = decoded
    end
  end
  state_cache = state_cache or {}
  return state_cache
end

function M.save_state()
  vim.fn.mkdir(vim.fs.dirname(state_path), "p")
  local f = io.open(state_path, "w")
  if f then
    f:write(vim.json.encode(M.state()))
    f:close()
  end
end

return M
