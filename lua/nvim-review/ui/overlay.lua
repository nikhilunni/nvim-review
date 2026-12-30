-- Draws a pull request's changes and threads over the real file in its
-- worktree, without touching the file's contents.
local async = require("nvim-review.async")
local config = require("nvim-review.config")
local diffdata = require("nvim-review.diffdata")
local thread_ui = require("nvim-review.ui.thread")
local util = require("nvim-review.util")
local view = require("nvim-review.ui.view")

local M = {}

local ns = vim.api.nvim_create_namespace("nvim-review-overlay")
M.ns = ns

local function screen_name(file)
  return "file:" .. file.path
end

--- Chunks for one removed line, syntax highlighted, on the removed-line background.
local function deleted_chunks(file, old, width, textoff)
  local text = (file.base_lines[old] or ""):gsub("\t", "    ")
  local raw = file.base_lines[old] or ""
  -- Drawn from the window's left edge: a "-" in the sign column, then the old
  -- text in line with the code around it.
  local gutter = "-" .. string.rep(" ", math.max(1, textoff - 1))
  local chunks = { { gutter, { "NvimReviewDel", "NvimReviewDelLine" } } }
  local captures = raw:find("\t", 1, true) and {} or (diffdata.captures(file, "L")[old - 1] or {})
  if #captures == 0 then
    chunks[#chunks + 1] = { text, "NvimReviewDelLine" }
  else
    local hl_at = {}
    for _, c in ipairs(captures) do
      local finish = c[2] == -1 and #text or math.min(c[2], #text)
      for i = c[1] + 1, finish do
        hl_at[i] = c[3]
      end
    end
    local start = 1
    for i = 2, #text + 1 do
      if hl_at[i] ~= hl_at[start] or i == #text + 1 then
        local piece = text:sub(start, i - 1)
        chunks[#chunks + 1] = { piece, hl_at[start] and { hl_at[start], "NvimReviewDelLine" } or "NvimReviewDelLine" }
        start = i
      end
    end
  end
  local used = util.width(gutter) + util.width(text)
  if used < width then
    chunks[#chunks + 1] = { string.rep(" ", width - used), "NvimReviewDelLine" }
  end
  return chunks
end

local function thread_lines(s, thread, width)
  local box = math.max(40, math.min(config.options.thread_width, width - 8))
  local lines = thread_ui.lines(thread, {
    width = box,
    viewer = s.viewer and s.viewer.login,
    open = s.thread_open[thread.id],
  })
  local out = {}
  for _, line in ipairs(lines) do
    local chunks = { { "      " } }
    vim.list_extend(chunks, line)
    out[#out + 1] = chunks
  end
  return out
end

--- Threads anchored in this file, by new-file line (left-side ones by old line).
local function file_threads(s, file)
  local index = thread_ui.index(s.threads)[file.path]
  return index or { R = {}, L = {}, file = {}, outdated = {} }
end

function M.render(s, file)
  local screen = s.screens[screen_name(file)]
  if not screen or not vim.api.nvim_buf_is_valid(screen.buf) then
    return
  end
  local buf = screen.buf
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  screen.hunk_lines, screen.thread_lines = {}, {}
  if screen.hidden then
    return
  end
  diffdata.ensure(file)
  local count = vim.api.nvim_buf_line_count(buf)
  local win = vim.fn.bufwinid(buf)
  local full = win ~= -1 and vim.api.nvim_win_get_width(win) or vim.o.columns
  local textoff = win ~= -1 and vim.fn.getwininfo(win)[1].textoff or 0
  local width = full - 8
  local threads = file_threads(s, file)

  local function mark(line, opts)
    if line >= 1 and line <= count then
      pcall(vim.api.nvim_buf_set_extmark, buf, ns, line - 1, 0, opts)
    end
  end

  for _, h in ipairs(file.hunks or {}) do
    local sa, ca, sb, cb = h[1], h[2], h[3], h[4]
    local old_first = ca > 0 and sa or sa + 1
    local new_first = cb > 0 and sb or sb + 1
    screen.hunk_lines[#screen.hunk_lines + 1] = math.max(1, math.min(count, new_first))
    for line = new_first, new_first + cb - 1 do
      mark(line, {
        line_hl_group = "NvimReviewAddLine",
        sign_text = "+",
        sign_hl_group = "NvimReviewAdd",
        priority = 20,
      })
    end
    if ca > 0 then
      local virt = {}
      for old = old_first, old_first + ca - 1 do
        virt[#virt + 1] = deleted_chunks(file, old, full, textoff)
        for _, thread in ipairs(threads.L[old] or {}) do
          for _, line in ipairs(thread_lines(s, thread, width)) do
            table.insert(line, 1, { string.rep(" ", textoff) })
            virt[#virt + 1] = line
          end
        end
      end
      if new_first <= count then
        mark(new_first, { virt_lines = virt, virt_lines_above = true, virt_lines_leftcol = true })
        if cb == 0 then
          mark(new_first, { sign_text = "▔", sign_hl_group = "NvimReviewDel", priority = 15 })
        end
      else
        mark(count, { virt_lines = virt, virt_lines_leftcol = true })
      end
    end
  end

  local anchors = {}
  for line, list in pairs(threads.R) do
    anchors[#anchors + 1] = { line = line, list = list }
  end
  table.sort(anchors, function(a, b)
    return a.line < b.line
  end)
  for _, anchor in ipairs(anchors) do
    local virt = {}
    for _, thread in ipairs(anchor.list) do
      vim.list_extend(virt, thread_lines(s, thread, width))
    end
    mark(anchor.line, {
      virt_lines = virt,
      sign_text = "●",
      sign_hl_group = thread_ui.border_hl(anchor.list[1]),
      priority = 30,
    })
    screen.thread_lines[#screen.thread_lines + 1] = math.min(anchor.line, count)
  end
  if #threads.file + #threads.outdated > 0 then
    local virt = {}
    for _, list in ipairs({ threads.file, threads.outdated }) do
      for _, thread in ipairs(list) do
        vim.list_extend(virt, thread_lines(s, thread, width))
      end
    end
    mark(1, { virt_lines = virt, virt_lines_above = true })
  end

  if win ~= -1 then
    local index = 0
    for i, f in ipairs(s.files or {}) do
      if f == file then
        index = i
      end
    end
    local open = 0
    for _, list in pairs(threads.R) do
      for _, t in ipairs(list) do
        open = open + (t.isResolved and 0 or 1)
      end
    end
    vim.wo[win][0].winbar = ("%%#NvimReviewNumber# #%d %%#NvimReviewDim#· file %d/%d · %d change%s · %d open thread%s%%=%%#NvimReviewKey#<BS>%%#NvimReviewDim# back to diff   %%#NvimReviewKey#%s?%%#NvimReviewDim# keys %%*"):format(
      s.number, index, #(s.files or {}), #file.hunks, #file.hunks == 1 and "" or "s",
      open, open == 1 and "" or "s", view.esc(config.options.prefix)
    )
  end
end

--- The thread to act on at the cursor line of a real file.
local function thread_at(s, file, line)
  local list = file_threads(s, file).R[line]
  if not list then
    return nil
  end
  for _, t in ipairs(list) do
    if not t.isResolved then
      return t
    end
  end
  return list[1]
end

local function goto_line(lines, dir, label)
  local row = vim.api.nvim_win_get_cursor(0)[1]
  local target
  if dir == 1 then
    for _, l in ipairs(lines) do
      if l > row then
        target = l
        break
      end
    end
  else
    for i = #lines, 1, -1 do
      if lines[i] < row then
        target = lines[i]
        break
      end
    end
  end
  if target then
    vim.cmd("normal! m'")
    vim.api.nvim_win_set_cursor(0, { target, 0 })
    vim.cmd("normal! zz")
    return true
  end
  if label then
    util.notify("No " .. (dir == 1 and "next " or "previous ") .. label .. " in this file.")
  end
  return false
end

local function neighbour(s, file, dir)
  local files = require("nvim-review.ui.review").visible_files(s)
  for i, f in ipairs(files) do
    if f == file then
      local j = i + dir
      while files[j] and (files[j].status == "D" or files[j].binary) do
        j = j + dir
      end
      return files[j]
    end
  end
end

--- Return to the diff, on the line the cursor was on in the real file.
function M.back(s)
  local buf = vim.api.nvim_get_current_buf()
  local line = vim.api.nvim_win_get_cursor(0)[1]
  local path = vim.b[buf].nvim_review_path
  s:show("diff")
  if path then
    require("nvim-review.ui.review").reveal(s, path, "R", line)
  end
end

local function set_maps(s, file, buf)
  local screen = s.screens[screen_name(file)]
  local prefix = config.options.prefix
  local overrides = (config.options.keymaps or {}).file or {}
  local function map(name, mode, lhs, fn, desc)
    if overrides[name] ~= nil then
      lhs = overrides[name]
    end
    if lhs then
      vim.keymap.set(mode, lhs, fn, { buffer = buf, desc = "Review: " .. desc, silent = true })
      screen.maps[#screen.maps + 1] = { mode, lhs }
    end
  end
  local function with_thread(action)
    return function()
      local thread = thread_at(s, file, vim.api.nvim_win_get_cursor(0)[1])
      if not thread then
        util.notify("No comment thread on this line (]t jumps to the next one).")
        return
      end
      require("nvim-review.actions")[action](s, thread)
    end
  end
  local function comment(suggestion)
    return function()
      local mode = vim.fn.mode()
      local last = vim.fn.line(".")
      local first = last
      if mode == "v" or mode == "V" or mode == "\22" then
        first = vim.fn.line("v")
        if first > last then
          first, last = last, first
        end
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true), "nx", false)
      end
      require("nvim-review.ui.compose").new_thread(s, {
        file = file,
        side = "R",
        line = last,
        start_side = first ~= last and "R" or nil,
        start_line = first ~= last and first or nil,
        suggestion = suggestion,
      })
    end
  end

  map("next_hunk", "n", "]c", function() goto_line(screen.hunk_lines, 1, "change") end, "next change")
  map("prev_hunk", "n", "[c", function() goto_line(screen.hunk_lines, -1, "change") end, "previous change")
  map("next_thread", "n", "]t", function() goto_line(screen.thread_lines, 1, "thread") end, "next thread")
  map("prev_thread", "n", "[t", function() goto_line(screen.thread_lines, -1, "thread") end, "previous thread")
  map("next_file", "n", "]f", function()
    local next_file = neighbour(s, file, 1)
    if next_file then M.open(s, next_file) else util.notify("This is the last file.") end
  end, "next file")
  map("prev_file", "n", "[f", function()
    local prev = neighbour(s, file, -1)
    if prev then M.open(s, prev) else util.notify("This is the first file.") end
  end, "previous file")
  map("back", "n", "<BS>", function() M.back(s) end, "back to the diff")
  map("comment", { "n", "x" }, prefix .. "c", comment(false), "comment on line or selection")
  map("suggest", { "n", "x" }, prefix .. "s", comment(true), "suggest a change")
  map("reply", "n", prefix .. "r", with_thread("reply"), "reply to the thread here")
  map("resolve", "n", prefix .. "x", with_thread("toggle_resolved"), "resolve or unresolve the thread here")
  map("edit", "n", prefix .. "e", with_thread("edit_comment"), "edit your comment here")
  map("thread", "n", prefix .. "K", with_thread("show_thread"), "open the thread here in a window")
  map("fold_thread", "n", prefix .. "z", function()
    local thread = thread_at(s, file, vim.api.nvim_win_get_cursor(0)[1])
    if thread then
      local open = s.thread_open[thread.id]
      if open == nil then
        open = thread_ui.default_open(thread)
      end
      s.thread_open[thread.id] = not open
      M.render(s, file)
    end
  end, "fold or unfold the thread here")
  map("reviewed", "n", prefix .. "m", function()
    require("nvim-review.actions").toggle_viewed(s, file)
  end, "mark this file reviewed (or not)")
  map("run_test", "n", prefix .. "t", function()
    local ok, neotest = pcall(require, "neotest")
    if ok then
      neotest.run.run()
    else
      util.warn("Running tests needs the Neotest plugin.")
    end
  end, "run the nearest test")
  map("overlay", "n", prefix .. "o", function()
    screen.hidden = not screen.hidden
    M.render(s, file)
  end, "show or hide the changes overlay")
  map("diff", "n", prefix .. "d", function() M.back(s) end, "back to the diff")
  map("submit", "n", prefix .. "S", function() require("nvim-review.actions").submit(s) end, "submit your review")
  map("help", "n", prefix .. "?", function()
    local Doc = require("nvim-review.ui.doc")
    local doc = Doc.new()
    for _, m in ipairs(vim.api.nvim_buf_get_keymap(buf, "n")) do
      if m.desc and m.desc:find("^Review: ") then
        doc:add({ { "  " .. util.pad(m.lhs:gsub("^ ", "<leader>"), 14), "NvimReviewKey" }, { m.desc:sub(9) } })
      end
    end
    table.sort(doc.lines)
    doc.marks = {}
    view.float(doc, { title = " Review keys in a file " })
  end, "show these keys")
end

local function detach(s, file)
  local name = screen_name(file)
  local screen = s.screens[name]
  if not screen then
    return
  end
  s.screens[name] = nil
  if vim.api.nvim_buf_is_valid(screen.buf) then
    vim.api.nvim_buf_clear_namespace(screen.buf, ns, 0, -1)
    for _, m in ipairs(screen.maps) do
      pcall(vim.keymap.del, m[1], m[2], { buffer = screen.buf })
    end
    vim.b[screen.buf].nvim_review_path = nil
    for _, win in ipairs(vim.fn.win_findbuf(screen.buf)) do
      vim.wo[win][0].winbar = ""
    end
  end
end

local function attach(s, file, buf)
  local name = screen_name(file)
  local existing = s.screens[name]
  if existing and existing.buf == buf then
    return existing
  end
  local screen = {
    buf = buf,
    maps = {},
    hunk_lines = {},
    thread_lines = {},
    render = function()
      M.render(s, file)
    end,
    detach = function()
      detach(s, file)
    end,
  }
  s.screens[name] = screen
  vim.b[buf].nvim_review_path = file.path
  set_maps(s, file, buf)
  -- Other plugins (git signs, for one) bind ]c on attach, which can land after
  -- ours; put ours back once they have settled.
  for _, delay in ipairs({ 300, 1500 }) do
    vim.defer_fn(function()
      if s.screens[name] == screen and vim.api.nvim_buf_is_valid(buf) then
        screen.maps = {}
        set_maps(s, file, buf)
      end
    end, delay)
  end
  vim.api.nvim_create_autocmd({ "BufWipeout", "BufDelete" }, {
    buffer = buf,
    once = true,
    callback = function()
      s.screens[name] = nil
    end,
  })
  vim.api.nvim_create_autocmd("WinResized", {
    buffer = buf,
    callback = function()
      if s.screens[name] == screen then
        M.render(s, file)
      end
    end,
  })
  return screen
end

--- Give any file opened in the session's tab a way back to the diff.
local function watch_tab(s)
  if s.tab_watch then
    return
  end
  s.tab_watch = vim.api.nvim_create_autocmd("BufWinEnter", {
    callback = function(args)
      if not s:alive() or vim.api.nvim_get_current_tabpage() ~= s.tab then
        return
      end
      local buf = args.buf
      if vim.bo[buf].buftype ~= "" or vim.b[buf].nvim_review_path then
        return
      end
      if vim.fn.maparg("<BS>", "n", false, true).buffer ~= 1 then
        vim.keymap.set("n", "<BS>", function()
          if s:alive() then
            s:show("diff")
          end
        end, { buffer = buf, desc = "Review: back to the diff" })
      end
    end,
  })
  table.insert(s.on_close, function()
    pcall(vim.api.nvim_del_autocmd, s.tab_watch)
  end)
end

--- Open a changed file from the worktree with the overlay on.
---@param s NvimReviewSession
---@param file table
---@param line? integer
---@param col? integer
---@param done? fun(buf: integer)
function M.open(s, file, line, col, done)
  async.run(function()
    if not s.worktree and s.diff and s.diff.root then
      util.notify("Preparing the worktree…")
    end
    local ok, root = pcall(diffdata.worktree_async, s)
    if not ok then
      util.warn(root)
      return
    end
    local path = root .. "/" .. file.path
    if vim.fn.filereadable(path) == 0 then
      util.warn(file.path .. " does not exist in the pull request's worktree.")
      return
    end
    if not s:alive() then
      return
    end
    vim.api.nvim_set_current_tabpage(s.tab)
    if not vim.api.nvim_win_is_valid(s.win) then
      s.win = vim.api.nvim_get_current_win()
    end
    vim.api.nvim_set_current_win(s.win)
    watch_tab(s)
    vim.cmd("normal! m'")
    vim.cmd.edit({ args = { vim.fn.fnameescape(path) }, mods = { keepalt = false } })
    local buf = vim.api.nvim_get_current_buf()
    vim.wo[s.win][0].statusline = ""
    diffdata.ensure(file)
    if not line then
      local first = file.hunks and file.hunks[1]
      line = first and (first[4] > 0 and first[3] or first[3] + 1) or 1
    end
    line = math.max(1, math.min(line, vim.api.nvim_buf_line_count(buf)))
    pcall(vim.api.nvim_win_set_cursor, s.win, { line, col or 0 })
    attach(s, file, buf)
    M.render(s, file)
    vim.cmd("normal! zz")
    if done then
      done(buf)
    end
  end)
end

return M
