-- The comment editor: a small markdown window for new threads, replies and edits.
local async = require("nvim-review.async")
local diffdata = require("nvim-review.diffdata")
local mutations = require("nvim-review.gh.mutations")
local util = require("nvim-review.util")

local M = {}

local counter = 0
local participants = {}

--- completefunc: logins of people on the pull request, after an "@".
function M.complete(findstart, base)
  if findstart == 1 then
    local line = vim.api.nvim_get_current_line()
    local col = vim.api.nvim_win_get_cursor(0)[2]
    local start = col
    while start > 0 and line:sub(start, start):match("[%w%-_]") do
      start = start - 1
    end
    if line:sub(start, start) == "@" then
      return start
    end
    return -3
  end
  local out = {}
  for _, login in ipairs(participants) do
    if login:lower():find(base:lower(), 1, true) == 1 then
      out[#out + 1] = login
    end
  end
  return out
end

local function collect_participants(s)
  local seen, list = {}, {}
  local function add(login)
    if login and not seen[login] then
      seen[login] = true
      list[#list + 1] = login
    end
  end
  add(s.pr.author and s.pr.author.login)
  for _, node in ipairs(s.pr.participants and s.pr.participants.nodes or {}) do
    add(node.login)
  end
  for _, t in ipairs(s.threads or {}) do
    for _, c in ipairs(t.comments.nodes) do
      add(c.author and c.author.login)
    end
  end
  participants = list
end

--- Open the editor.
---@param s NvimReviewSession
---@param opts { title: string, key: string, initial?: string[], cursor?: integer[], modes: { review?: boolean, now?: boolean, save?: boolean }, on_submit: fun(body: string, mode: "review"|"now"|"save") }
function M.open(s, opts)
  collect_participants(s)
  counter = counter + 1
  local draft = s.drafts[opts.key]
  local lines = draft or opts.initial or { "" }
  local buf = vim.api.nvim_create_buf(false, false)
  vim.api.nvim_buf_set_name(buf, ("review://compose/%d"):format(counter))
  vim.bo[buf].buftype = "acwrite"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = "markdown"
  vim.bo[buf].completefunc = "v:lua.require'nvim-review.ui.compose'.complete"
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modified = false

  local hints = {}
  if opts.modes.review then
    hints[#hints + 1] = "<C-s> add to review"
  end
  if opts.modes.now then
    hints[#hints + 1] = (opts.modes.review and "<M-s>" or "<C-s>") .. " post now"
  end
  if opts.modes.save then
    hints[#hints + 1] = "<C-s> save"
  end
  hints[#hints + 1] = "<C-c> cancel (draft kept)"

  local width = math.min(92, vim.o.columns - 6)
  local height = math.max(6, math.min(14, #lines + 4))
  local below = vim.o.lines - vim.fn.screenrow() - 4
  local win = vim.api.nvim_open_win(buf, true, {
    relative = "cursor",
    row = below >= height + 2 and 1 or -(height + 2),
    col = -vim.fn.wincol() + 6,
    width = width,
    height = height,
    style = "minimal",
    border = "rounded",
    title = " " .. opts.title .. " ",
    footer = " " .. table.concat(hints, " · ") .. " ",
    footer_pos = "left",
  })
  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true
  vim.wo[win].winhighlight = "FloatBorder:NvimReviewBorder"

  local closed = false
  local function close(keep_draft)
    if closed then
      return
    end
    closed = true
    local text = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    local empty = vim.trim(table.concat(text, "\n")) == ""
    local unchanged = opts.initial and vim.deep_equal(text, opts.initial)
    s.drafts[opts.key] = (keep_draft and not empty and not unchanged) and text or nil
    vim.cmd("stopinsert")
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_close(win, true)
    end
    s:redraw()
  end

  local function submit(mode)
    local body = vim.trim(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n"))
    if body == "" then
      util.notify("Nothing written yet.")
      return
    end
    close(false)
    opts.on_submit(body, mode)
  end

  local primary = opts.modes.review and "review" or (opts.modes.save and "save" or "now")
  local function map(lhs, fn, modes)
    vim.keymap.set(modes or { "n", "i" }, lhs, fn, { buffer = buf, nowait = true, silent = true })
  end
  map("<C-s>", function() submit(primary) end)
  if opts.modes.review and opts.modes.now then
    map("<M-s>", function() submit("now") end)
  end
  map("<C-c>", function() close(true) end)
  map("q", function() close(true) end, "n")
  map("<Esc>", function() close(true) end, "n")
  vim.keymap.set("i", "@", "@<C-x><C-u>", { buffer = buf })
  vim.api.nvim_create_autocmd("BufWriteCmd", {
    buffer = buf,
    callback = function()
      submit(primary)
    end,
  })
  vim.api.nvim_create_autocmd("WinLeave", {
    buffer = buf,
    once = true,
    callback = function()
      vim.schedule(function()
        close(true)
      end)
    end,
  })

  if opts.cursor then
    pcall(vim.api.nvim_win_set_cursor, win, opts.cursor)
  else
    vim.api.nvim_win_set_cursor(win, { #lines, 0 })
  end
  if opts.cursor then
    vim.cmd("startinsert")
  else
    vim.cmd("startinsert!")
  end
end

--- Run a write, then reload what it can have changed. `what` names it in the
--- error message. `scope` "threads" is for writes that only touch review
--- threads; anything else reloads the pull request, and forgets what is
--- remembered about its stack, since its state may have changed.
local function write(s, what, fn, scope)
  local opts = scope == "threads" and { only = "threads" } or { force = true }
  async.run(function()
    fn()
    s:refresh(opts)
  end, function(err)
    util.err(("Could not %s: %s"):format(what, err))
    s:refresh(opts)
  end)
end
M.write = write

local function label(target)
  local name = vim.fs.basename(target.file.path)
  if target.whole_file then
    return name .. " (whole file)"
  end
  local side = target.side == "L" and "old" or "new"
  if target.start_line and target.start_line ~= target.line then
    return ("%s:%d–%d (%s)"):format(name, target.start_line, target.line, side)
  end
  return ("%s:%d (%s)"):format(name, target.line, side)
end

--- Start a comment on a line, a range of lines, or a whole file.
---@param target { file: table, side?: "L"|"R", line?: integer, start_side?: "L"|"R", start_line?: integer, suggestion?: boolean, whole_file?: boolean }
function M.new_thread(s, target)
  local file = target.file
  if not s.diff or s.diff.head ~= s.diff.pr_head then
    util.warn("Comments can only be added while all commits are shown (gc returns to all commits).")
    return
  end
  if not target.whole_file then
    diffdata.ensure(file)
    local function ok(side, line)
      local set = side == "L" and file.can_left or file.can_right
      return set and set[line]
    end
    local fine = ok(target.side, target.line)
    if target.start_line then
      fine = fine and ok(target.start_side or target.side, target.start_line)
    end
    if not fine then
      util.confirm("GitHub only accepts comments on lines in or next to a change. Comment on the whole file instead?", function()
        M.new_thread(s, { file = file, whole_file = true })
      end)
      return
    end
    if target.suggestion and (target.side == "L" or target.start_side == "L") then
      util.warn("A suggestion replaces new code, so it cannot be made on a removed line.")
      return
    end
  end

  local initial, cursor
  if target.suggestion then
    initial = { "```suggestion" }
    for line = target.start_line or target.line, target.line do
      initial[#initial + 1] = file.head_lines[line] or ""
    end
    initial[#initial + 1] = "```"
    cursor = { 2, #(initial[2] or "") }
  end

  local api_target = {
    path = file.path,
    line = target.line,
    side = target.side,
    start_line = target.start_line,
    start_side = target.start_side,
    whole_file = target.whole_file,
  }
  M.open(s, {
    title = (target.suggestion and "Suggest · " or "Comment · ") .. label(target),
    key = ("new|%s|%s|%s|%s"):format(file.path, target.side or "F", target.start_line or "", target.line or ""),
    initial = initial,
    cursor = cursor,
    modes = { review = true, now = true },
    on_submit = function(body, mode)
      write(s, "add the comment", function()
        if mode == "now" then
          local posted
          if target.whole_file then
            posted = not s.pending_review and mutations.add_file_thread_now(s, api_target, body) ~= nil
          else
            posted = mutations.add_thread_now(s, api_target, body)
          end
          if not posted then
            mutations.add_thread_to_review(s, api_target, body)
            util.notify("You have a pending review, and GitHub only takes new comments into it. Added there; press S to submit.")
          else
            util.notify("Comment posted.")
          end
        else
          mutations.add_thread_to_review(s, api_target, body)
          util.notify("Added to your pending review. Press S to submit it.")
        end
      end, "threads")
    end,
  })
end

function M.reply(s, thread)
  M.open(s, {
    title = "Reply · " .. vim.fs.basename(thread.path) .. (thread.line and (":" .. thread.line) or ""),
    key = "reply|" .. thread.id,
    modes = { review = true, now = true },
    on_submit = function(body, mode)
      write(s, "post the reply", function()
        if mode == "now" and not s.pending_review then
          mutations.reply_now(s, thread, body)
          util.notify("Reply posted.")
        else
          mutations.reply_in_review(s, thread, body)
          util.notify(mode == "now"
            and "You have a pending review, and GitHub only takes new comments into it. Added there; press S to submit."
            or "Reply added to your pending review. Press S to submit it.")
        end
      end, "threads")
    end,
  })
end

function M.edit(s, comment)
  M.open(s, {
    title = "Edit comment",
    key = "edit|" .. comment.id,
    initial = vim.split((comment.body or ""):gsub("\r", ""), "\n", { plain = true }),
    modes = { save = true },
    on_submit = function(body)
      write(s, "save the comment", function()
        mutations.edit_comment(comment, body)
        util.notify("Comment saved.")
      end, "threads")
    end,
  })
end

function M.pr_comment(s)
  M.open(s, {
    title = ("Comment on #%d"):format(s.number),
    key = "pr",
    modes = { now = true },
    on_submit = function(body)
      write(s, "post the comment", function()
        mutations.comment_on_pr(s, body)
        util.notify("Comment posted.")
      end)
    end,
  })
end

--- Number of unsent drafts in this session.
function M.draft_count(s)
  local n = 0
  for _ in pairs(s.drafts) do
    n = n + 1
  end
  return n
end

return M
