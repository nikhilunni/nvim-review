-- Telling you that something in the inbox needs you: a message in the
-- editor, a sound, a desktop notification, and a status report to the terminal.
--
-- The terminal part is the Program Status Protocol (OSC 7501, revision 0.4):
-- a program reports a state and the terminal shows it wherever it lists its
-- panes, so the news reaches you while you are looking at something else.
--
--   * The state used is "done": a result is ready and the user has not seen
--     it. ("blocked" means the program cannot continue until the user acts,
--     which is not true here.)
--   * Reports go to a record of the plugin's own (id "nvim-review"), so the
--     terminal's root record is left to whatever else runs in this pane.
--   * A report replaces its record, so every one carries app, title and msg.
--   * The record is removed with "clear" when you next look at the inbox,
--     and when Neovim exits: a "done" record outlives the program otherwise.
--   * Support is found by asking: the protocol's query is sent once, and
--     reports go out only to a terminal that answers it.
local config = require("nvim-review.config")
local util = require("nvim-review.util")

local M = {}

local KEEP = 7 * 24 * 3600

---@class NvimReviewEvent
---@field kind "review_requested"|"new_commits"|"approved"|"changes_requested"|"checks_failed"
---@field key string     identifies the event for good, so it is announced once
---@field pr table

local wording = {
  review_requested = { one = "Review requested", many = "%d new review requests" },
  new_commits = { one = "New commits since your review", many = "%d pull requests have new commits since your review" },
  approved = { one = "Approved", many = "%d of your pull requests were approved" },
  changes_requested = { one = "Changes requested", many = "%d of your pull requests need changes" },
  checks_failed = { one = "Checks failed", many = "%d of your pull requests have failing checks" },
}
local ORDER = { "review_requested", "new_commits", "changes_requested", "approved", "checks_failed" }

local function opts()
  return config.options.notify or {}
end

--- One line per kind: a single event names its pull request, several are counted.
---@param events NvimReviewEvent[]
---@return string[]
function M.describe(events)
  local by_kind = {}
  for _, event in ipairs(events) do
    by_kind[event.kind] = by_kind[event.kind] or {}
    table.insert(by_kind[event.kind], event)
  end
  local lines = {}
  for _, kind in ipairs(ORDER) do
    local list = by_kind[kind]
    if list and #list == 1 then
      local pr = list[1].pr
      local who = kind == "review_requested" and pr.author and pr.author.login and (" (" .. pr.author.login .. ")") or ""
      lines[#lines + 1] = ("%s: #%d %s%s"):format(wording[kind].one, pr.number, util.trunc(pr.title or "", 60), who)
    elseif list then
      lines[#lines + 1] = wording[kind].many:format(#list)
    end
  end
  return lines
end

local function notified_path()
  return vim.fn.stdpath("state") .. "/nvim-review/notified.json"
end

--- Drop events that are switched off, or that this or another Neovim has
--- already announced. What is left is recorded as announced. The record is
--- read from disk every time, so several Neovims polling the same inbox
--- announce a thing once between them.
---@param events NvimReviewEvent[]
function M.fresh(events)
  local wanted = opts().on or {}
  local path = notified_path()
  local seen = {}
  local fd = io.open(path, "r")
  if fd then
    local ok, decoded = pcall(vim.json.decode, fd:read("*a"))
    fd:close()
    seen = ok and type(decoded) == "table" and decoded or {}
  end
  local now, out = os.time(), {}
  for key, at in pairs(seen) do
    if type(at) ~= "number" or now - at > KEEP then
      seen[key] = nil
    end
  end
  for _, event in ipairs(events) do
    if wanted[event.kind] ~= false and not seen[event.key] then
      seen[event.key] = now
      out[#out + 1] = event
    end
  end
  if #out > 0 then
    pcall(function()
      vim.fn.mkdir(vim.fs.dirname(path), "p")
      local tmp = path .. "." .. vim.uv.os_getpid()
      local w = assert(io.open(tmp, "w"))
      w:write(vim.json.encode(next(seen) and seen or vim.empty_dict()))
      w:close()
      os.rename(tmp, path)
    end)
  end
  return out
end

-- ── terminal status ─────────────────────────────────────────────────────

-- nil: not asked yet. Otherwise what the terminal said.
local support ---@type boolean?
local waiting = {} ---@type fun(ok: boolean)[]
local DETECT_TIMEOUT = 1000

--- Does this reply to the query say the terminal takes our reports? A reply
--- that lists no states means the standard ones.
function M.reply_supports(seq)
  local body = type(seq) == "string" and seq:match("^\027%]7501;%s*%?(.*)$")
  if not body then
    return false
  end
  local states = body:match(":%s*states%s*=%s*([^:\027\007]*)")
  if not states then
    return true
  end
  for state in states:gmatch("[^,%s]+") do
    if state == "done" then
      return true
    end
  end
  return false
end

--- Ask the terminal, once, whether it supports the protocol: send the query
--- and wait a moment for the reply. Neovim hands terminal replies to
--- TermResponse. (The specification also suggests following the query with a
--- device attributes request to get a quick "no"; Neovim keeps that answer to
--- itself, so silence until the timeout is the "no" here.)
---@param cb? fun(ok: boolean)
function M.detect(cb)
  if support ~= nil then
    return cb and cb(support)
  end
  waiting[#waiting + 1] = cb or function() end
  if #waiting > 1 then
    return
  end
  local group = vim.api.nvim_create_augroup("nvim-review-status-detect", { clear = true })
  local timer = vim.uv.new_timer()
  local function finish(ok)
    if support ~= nil then
      return
    end
    support = ok
    pcall(vim.api.nvim_del_augroup_by_id, group)
    if timer and not timer:is_closing() then
      timer:stop()
      timer:close()
    end
    util.log("INFO", "Terminal status reports (OSC 7501): " .. (ok and "supported" or "no answer from the terminal"))
    local list = waiting
    waiting = {}
    for _, fn in ipairs(list) do
      pcall(fn, ok)
    end
  end
  if #vim.api.nvim_list_uis() == 0 then
    return finish(false)
  end
  vim.api.nvim_create_autocmd("TermResponse", {
    group = group,
    callback = function(args)
      local seq = type(args.data) == "table" and args.data.sequence or args.data
      if type(seq) == "string" and seq:find("^\027%]7501;") then
        finish(M.reply_supports(seq))
      end
    end,
  })
  timer:start(DETECT_TIMEOUT, 0, vim.schedule_wrap(function()
    finish(false)
  end))
  if not pcall(vim.api.nvim_chan_send, vim.v.stderr, "\027]7501;?\027\\") then
    finish(false)
  end
end

--- Whether status reports are sent: true, false, or nil while the terminal
--- has not answered yet. `status = true` sends them without asking, for a
--- terminal whose answer cannot get back here; false never sends them.
function M.status_supported()
  local setting = opts().status
  if setting == false then
    return false
  elseif setting == true then
    return true
  end
  return support
end

local RECORD = "nvim-review"

--- Text for a msg or title: one line, no control characters, within the
--- protocol's size limit (in bytes, before encoding).
local function plain(text, limit)
  text = text:gsub("\194[\128-\159]", " "):gsub("%c", " "):gsub("%s+", " ")
  if #text > limit then
    -- Cut on a character boundary.
    local cut = limit - 3
    while cut > 0 and text:byte(cut + 1) and text:byte(cut + 1) >= 128 and text:byte(cut + 1) < 192 do
      cut = cut - 1
    end
    text = text:sub(1, cut) .. "…"
  end
  return text
end

--- The escape sequence for a report: pairs of key=value joined by colons,
--- with text fields as base64. `state` "clear" removes the record.
function M.status_sequence(state, msg)
  local parts = { "state=" .. state, "id=" .. RECORD }
  if state ~= "clear" then
    parts[#parts + 1] = "app=nvim-review"
    if msg and msg ~= "" then
      parts[#parts + 1] = "title=" .. vim.base64.encode("Reviews")
      parts[#parts + 1] = "msg=" .. vim.base64.encode(plain(msg, 400))
    end
  end
  return "\027]7501;" .. table.concat(parts, ":") .. "\027\\"
end

local reported = false
local function report(state, msg)
  local ok = M.status_supported()
  if ok == nil then
    -- Not asked yet: ask, and send this once the terminal has answered.
    return M.detect(function(yes)
      if yes then
        report(state, msg)
      end
    end)
  end
  if not ok or #vim.api.nvim_list_uis() == 0 then
    return
  end
  pcall(vim.api.nvim_chan_send, vim.v.stderr, M.status_sequence(state, msg))
  if state ~= "clear" and not reported then
    -- Do not leave the record behind when Neovim goes.
    vim.api.nvim_create_autocmd("VimLeavePre", {
      group = vim.api.nvim_create_augroup("nvim-review-status", { clear = true }),
      callback = function()
        pcall(vim.api.nvim_chan_send, vim.v.stderr, M.status_sequence("clear"))
      end,
    })
  end
  reported = state ~= "clear"
end

--- You are looking at the inbox: nothing is waiting to be noticed any more.
function M.seen()
  if reported then
    report("clear")
  end
end

-- ── sound ───────────────────────────────────────────────────────────────

--- The command that plays the configured sound, or nil.
function M.sound_command()
  local sound = opts().sound
  if not sound or sound == "" then
    return nil
  end
  local is_path = sound:find("/", 1, true) ~= nil
  if vim.fn.has("mac") == 1 and vim.fn.executable("afplay") == 1 then
    local path = is_path and vim.fn.expand(sound) or ("/System/Library/Sounds/%s.aiff"):format(sound)
    return vim.uv.fs_stat(path) and { "afplay", path } or nil
  elseif is_path and vim.fn.executable("paplay") == 1 then
    return { "paplay", vim.fn.expand(sound) }
  elseif vim.fn.executable("canberra-gtk-play") == 1 then
    return { "canberra-gtk-play", "-i", "message-new-instant" }
  end
  return nil
end

local function play()
  local cmd = M.sound_command()
  if cmd then
    pcall(vim.system, cmd, { detach = true }, function() end)
  end
end

-- ── desktop banner ──────────────────────────────────────────────────────

--- The command that shows a desktop notification, or nil. The text is
--- passed as arguments, never spliced into a script: titles come from GitHub.
---@param title string
---@param body string
function M.banner_command(title, body)
  if opts().desktop == false then
    return nil
  end
  if vim.fn.has("mac") == 1 then
    if vim.fn.executable("terminal-notifier") == 1 then
      return { "terminal-notifier", "-title", title, "-message", body, "-group", "nvim-review" }
    elseif vim.fn.executable("osascript") == 1 then
      return {
        "osascript",
        "-e", "on run argv",
        "-e", "display notification (item 2 of argv) with title (item 1 of argv)",
        "-e", "end run",
        title, body,
      }
    end
  elseif vim.fn.executable("notify-send") == 1 then
    return { "notify-send", "--app-name=nvim-review", "--", title, body }
  end
  return nil
end

--- Who raises the desktop notification: "terminal", "command", nil for
--- nobody, or "unknown" while the terminal has not answered yet.
---
--- A terminal that takes status reports is left to do it: it can raise the
--- notification as its own, so that clicking it leads to the pane this
--- Neovim runs in. One raised by a command belongs to the command's app, and
--- clicking it opens that app instead (Script Editor, for osascript).
function M.banner_route()
  local setting = opts().desktop
  if setting == false then
    return nil
  end
  if setting ~= true then
    local ok = M.status_supported()
    if ok == nil then
      return "unknown"
    elseif ok then
      return "terminal"
    end
  end
  return M.banner_command("", "") and "command" or nil
end

local function banner(lines)
  local route = M.banner_route()
  if route == "unknown" then
    return M.detect(function()
      banner(lines)
    end)
  elseif route ~= "command" then
    return
  end
  -- A leading "-" or "\\" would be read as an option or an escape by some of these.
  local body = table.concat(lines, "\n"):gsub("^[-\\]", " %0")
  local cmd = M.banner_command("Reviews", body)
  if cmd then
    pcall(vim.system, cmd, { detach = true }, function(res)
      if res.code ~= 0 then
        util.log("WARN", "Desktop notification failed: " .. vim.trim(res.stderr or ""))
      end
    end)
  end
end

-- ── delivery ────────────────────────────────────────────────────────────

--- Announce events found by an inbox check.
---@param events NvimReviewEvent[]
---@param o? { quiet?: boolean }  quiet: the inbox is in front of you; skip the sound and the status
function M.deliver(events, o)
  if opts().enabled == false or #events == 0 then
    return
  end
  events = M.fresh(events)
  if #events == 0 then
    return
  end
  local lines = M.describe(events)
  util.notify(table.concat(lines, "\n"))
  if o and o.quiet then
    return
  end
  play()
  banner(lines)
  report("done", #lines == 1 and lines[1] or (#events .. " updates: " .. table.concat(lines, "; ")))
end

--- Send a sample through every channel, to hear and see what it is like.
function M.ping()
  local lines = { "Review requested: #123 An example pull request (someone)" }
  util.notify(lines[1] .. "\n(This is a test. The terminal status is removed when you open the inbox.)")
  play()
  banner(lines)
  report("done", lines[1])
  if not M.sound_command() then
    util.notify("No sound: " .. (opts().sound and "the configured sound was not found" or "notify.sound is off") .. ".")
  end
end

return M
