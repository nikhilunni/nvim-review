-- The diff: every changed file in one scrollable, read-only buffer.
local config = require("nvim-review.config")
local diff = require("nvim-review.diff")
local diffdata = require("nvim-review.diffdata")
local highlight = require("nvim-review.ui.highlight")
local thread_ui = require("nvim-review.ui.thread")
local util = require("nvim-review.util")
local view = require("nvim-review.ui.view")
local Doc = require("nvim-review.ui.doc")

local M = {}

local THREAD_HINTS = "r reply · x resolve · e edit · <Tab> fold"

local function gutter_width(file)
  local n = math.max(#(file.base_lines or {}), #(file.head_lines or {}))
  return math.max(3, #tostring(n))
end

local function indent_width(file)
  return 2 * gutter_width(file) + 6
end

local function threads_shown(s)
  -- Thread positions refer to the PR's head, so they only line up when the
  -- diff shown ends at that commit.
  return s.diff and s.diff.head == s.diff.pr_head
end

--- Rows of a file with the reader's context settings applied.
function M.file_rows(s, file, tindex)
  diffdata.ensure(file)
  local keep_new, keep_old = {}, {}
  local entry = tindex and tindex[file.path]
  if entry then
    for line in pairs(entry.R) do
      keep_new[line] = true
    end
    for line in pairs(entry.L) do
      keep_old[line] = true
    end
  end
  return diff.rows(file.hunks, #file.base_lines, #file.head_lines, {
    context = file.context or config.options.context,
    keep_new = keep_new,
    keep_old = keep_old,
    open_gaps = file.open_gaps,
  })
end

local function scope_for(file)
  if file.scope_fn == nil then
    if file.lang and file.head_text and #file.head_text < 400000 then
      file.scope_fn = highlight.scopes(file.head_text, file.lang, file.head_lines)
    else
      file.scope_fn = false
    end
  end
  return file.scope_fn or nil
end

local function add_thread(doc, s, file, thread, indent, width)
  local box = math.max(40, math.min(config.options.thread_width, width - indent - 1))
  local lines, meta = thread_ui.lines(thread, {
    width = box,
    viewer = s.viewer and s.viewer.login,
    open = s.thread_open[thread.id],
    hints = THREAD_HINTS,
  })
  local pad = string.rep(" ", indent)
  for i, line in ipairs(lines) do
    local chunks = { { pad } }
    vim.list_extend(chunks, line)
    doc:add(chunks, {
      kind = "thread",
      file = file,
      thread = thread,
      comment = meta[i].comment,
      first = i == 1,
      key = ("thread|%s|%d"):format(thread.id, i),
    })
  end
end

local function add_code(doc, s, file, row, w, tindex, width)
  local side = row.kind == "del" and "L" or "R"
  local n = side == "L" and row.old or row.new
  local text = (side == "L" and file.base_lines or file.head_lines)[n] or ""
  local blank = string.rep(" ", w)
  local old_s = row.kind ~= "add" and util.rpad(tostring(row.old), w) or blank
  local new_s = row.kind ~= "del" and util.rpad(tostring(row.new), w) or blank
  local gutter = " " .. old_s .. " " .. new_s .. " │"
  local sign, sign_hl, line_hl = " ", nil, nil
  if row.kind == "add" then
    sign, sign_hl, line_hl = "+", "NvimReviewAdd", "NvimReviewAddLine"
  elseif row.kind == "del" then
    sign, sign_hl, line_hl = "-", "NvimReviewDel", "NvimReviewDelLine"
  end
  local offset = #gutter + 2
  local marks = {}
  for _, c in ipairs(diffdata.captures(file, side)[n - 1] or {}) do
    marks[#marks + 1] = { c[1] + offset, c[2] == -1 and -1 or c[2] + offset, c[3] }
  end
  if row.pair then
    local other = (side == "L" and file.head_lines or file.base_lines)[row.pair] or ""
    local os_, oe, ns_, ne
    if side == "L" then
      os_, oe = diff.inline(text, other)
      if os_ then
        marks[#marks + 1] = { os_ + offset, oe + offset, "NvimReviewDelWord", 5000 }
      end
    else
      os_, oe, ns_, ne = diff.inline(other, text)
      if os_ then
        marks[#marks + 1] = { ns_ + offset, ne + offset, "NvimReviewAddWord", 5000 }
      end
    end
  end
  doc:add({ { gutter, "NvimReviewGutter" }, { sign .. " ", sign_hl }, { text } }, {
    kind = "line",
    file = file,
    row = row,
    side = side,
    line = n,
    offset = offset,
    key = ("line|%s|%s|%d"):format(file.path, side, n),
  }, { marks = marks, line_hl = line_hl })

  local entry = tindex and tindex[file.path]
  local here = entry and entry[side][n]
  if here then
    for _, thread in ipairs(here) do
      add_thread(doc, s, file, thread, indent_width(file), width)
    end
  end
end

local function add_gap(doc, file, row, width)
  local text = (" ┄┄┄ %d unchanged line%s ┄┄┄"):format(row.count, row.count == 1 and "" or "s")
  local chunks = { { text, "NvimReviewGap" } }
  local scope = scope_for(file)
  if scope then
    local name = scope(row.new_at + row.count - 1)
    if name and name ~= "" then
      local room = width - util.width(text) - 4
      if room > 12 then
        name = util.trunc(name, room)
        chunks[#chunks + 1] = { string.rep(" ", width - util.width(text) - util.width(name) - 1) }
        chunks[#chunks + 1] = { name, "NvimReviewDim" }
      end
    end
  end
  doc:add(chunks, {
    kind = "gap",
    file = file,
    row = row,
    key = ("gap|%s|%d|%d"):format(file.path, row.gap_id, row.new_at),
  })
end

local function add_rows(doc, s, file, rows, tindex, width, belongs)
  local w = gutter_width(file)
  local previous_shown = true
  for _, row in ipairs(rows) do
    local shown = belongs == nil or belongs(row)
    if shown then
      if row.kind == "gap" then
        add_gap(doc, file, row, width)
      else
        add_code(doc, s, file, row, w, tindex, width)
      end
    end
    previous_shown = shown
  end
  return previous_shown
end

local status_icons = {
  added = { "⊞", "NvimReviewAdd" },
  removed = { "⊟", "NvimReviewDel" },
  modified = { "◪", "NvimReviewChange" },
  other = { "◦", "NvimReviewDim" },
}
local result_icons = {
  passed = { "✓", "NvimReviewOk" },
  failed = { "✗", "NvimReviewErr" },
  running = { "⟳", "NvimReviewWarn" },
  skipped = { "–", "NvimReviewDim" },
}

--- Does `row` belong to test case `case`?
function M.row_in_case(case, row, siblings)
  if row.kind == "gap" then
    return false
  end
  if case.other then
    if row.kind == "ctx" then
      return false
    end
    for _, sibling in ipairs(siblings or {}) do
      if not sibling.other and M.row_in_case(sibling, row) then
        return false
      end
    end
    return true
  end
  local hr, br = case.head_range, case.base_range
  if row.kind == "del" then
    if br then
      return row.old >= br[1] and row.old <= br[2]
    end
    return hr ~= nil and row.new_at >= hr[1] and row.new_at <= hr[2]
  end
  if hr then
    return row.new >= hr[1] and row.new <= hr[2]
  end
  return false
end

local function add_tests(doc, s, file, rows, tindex, width)
  local tests = file.tests
  local name_w = math.max(20, width - 34)
  doc:add({
    { "   " .. util.pad("Test", name_w + 4), "NvimReviewDim" },
    { util.rpad("Changes", 12), "NvimReviewDim" },
    { util.rpad("Result", 10), "NvimReviewDim" },
  }, { kind = "testhdr", file = file, key = "testhdr|" .. file.path })

  local ok, runner = pcall(require, "nvim-review.tests.neotest")
  local entry = tindex and tindex[file.path]

  for _, case in ipairs(tests.cases) do
    -- Open a test the first time an unresolved thread turns up inside it.
    if entry and case.head_range then
      for line, list in pairs(entry.R) do
        if line >= case.head_range[1] and line <= case.head_range[2] then
          for _, t in ipairs(list) do
            if not t.isResolved and not file.auto_opened[t.id] then
              file.auto_opened[t.id] = true
              file.expanded[case.id] = true
            end
          end
        end
      end
    end
    local open = file.expanded[case.id]
    local icon = status_icons[case.other and "other" or case.status]
    local changes = {}
    if case.additions > 0 then
      changes[#changes + 1] = { "+" .. case.additions, "NvimReviewAdd" }
    end
    if case.deletions > 0 then
      if #changes > 0 then
        changes[#changes + 1] = { " " }
      end
      changes[#changes + 1] = { "−" .. case.deletions, "NvimReviewDel" }
    end
    local changes_w = 0
    for _, c in ipairs(changes) do
      changes_w = changes_w + util.width(c[1])
    end
    local name_hl = case.status == "removed" and "NvimReviewDim" or nil
    local chunks = {
      { "   " .. icon[1] .. " ", icon[2] },
      { util.pad(case.name, name_w - 2), case.other and "NvimReviewDim" or name_hl },
      { open and " ▾ " or " ▸ ", "NvimReviewDim" },
      { string.rep(" ", 12 - changes_w) },
    }
    vim.list_extend(chunks, changes)
    local result = ok and not case.other and case.status ~= "removed" and runner.status(s, file, case) or nil
    local shown = result and result_icons[result]
    chunks[#chunks + 1] = { util.rpad(shown and shown[1] or (case.other or case.status == "removed") and "" or "·", 8),
      shown and shown[2] or "NvimReviewDim" }
    doc:add(chunks, {
      kind = "test",
      file = file,
      case = case,
      key = ("test|%s|%s"):format(file.path, case.id),
    })
    if open then
      add_rows(doc, s, file, rows, tindex, width, function(row)
        return M.row_in_case(case, row, tests.cases)
      end)
    end
  end
end

local function add_file(doc, s, file, tindex, width, index, total)
  local name = vim.fs.basename(file.path)
  local dir = vim.fs.dirname(file.path)
  dir = dir == "." and "" or (dir .. "/")
  local tags = {}
  if file.status == "A" then
    tags[#tags + 1] = "new"
  elseif file.status == "D" then
    tags[#tags + 1] = "deleted"
  elseif file.status == "R" then
    tags[#tags + 1] = "renamed from " .. file.old_path
  elseif file.status == "C" then
    tags[#tags + 1] = "copied from " .. file.old_path
  end
  if file.category == "generated" then
    tags[#tags + 1] = "generated"
  end
  if file.binary then
    tags[#tags + 1] = "binary"
  end

  local right = {}
  if not file.binary then
    right[#right + 1] = { "+" .. file.additions, "NvimReviewAdd" }
    right[#right + 1] = { " −" .. file.deletions, "NvimReviewDel" }
  end
  if not s.diff.range then
    if file.viewed then
      right[#right + 1] = { "   [x] reviewed", "NvimReviewReviewed" }
    elseif file.changed_since_viewed then
      right[#right + 1] = { "   [~] changed  ", "NvimReviewWarn" }
    else
      right[#right + 1] = { "   [ ] reviewed", "NvimReviewDim" }
    end
  end
  local right_w = 0
  for _, c in ipairs(right) do
    right_w = right_w + util.width(c[1])
  end

  local left = {
    { file.collapsed and "▸  " or "▾  ", "NvimReviewDim" },
    { name, "NvimReviewFile" },
  }
  local used = 3 + util.width(name)
  local tag_text = #tags > 0 and ("  " .. table.concat(tags, " · ")) or ""
  local room = width - used - right_w - util.width(tag_text) - 5
  if dir ~= "" and room > 8 then
    local short = util.short_dir(dir, room)
    left[#left + 1] = { "  " .. short, "NvimReviewPath" }
    used = used + 2 + util.width(short)
  end
  if tag_text ~= "" then
    tag_text = util.trunc(tag_text, math.max(4, width - used - right_w - 3))
    left[#left + 1] = { tag_text, "NvimReviewWarn" }
    used = used + util.width(tag_text)
  end
  left[#left + 1] = { string.rep(" ", math.max(2, width - used - right_w - 1)) }
  vim.list_extend(left, right)
  doc:add(left, {
    kind = "file",
    file = file,
    index = index,
    total = total,
    key = "file|" .. file.path,
  }, { line_hl = "NvimReviewFileHeader" })

  if file.collapsed then
    return
  end
  if file.binary then
    doc:add({ { "   Binary file; nothing to show.", "NvimReviewDim" } }, { kind = "note", file = file, key = "note|" .. file.path })
    return
  end
  if file.too_large then
    doc:add({ { "   Too large to show here. Press <CR> to open the file.", "NvimReviewDim" } },
      { kind = "note", file = file, key = "note|" .. file.path })
    return
  end

  local entry = tindex and tindex[file.path]
  if entry then
    for _, thread in ipairs(entry.file) do
      add_thread(doc, s, file, thread, 3, width)
    end
    for _, thread in ipairs(entry.outdated) do
      add_thread(doc, s, file, thread, 3, width)
    end
  end

  local rows = M.file_rows(s, file, tindex)
  if #file.hunks == 0 then
    doc:add({ { file.status == "R" and "   Renamed without changes." or "   No line changes (mode or whitespace-at-end only).", "NvimReviewDim" } },
      { kind = "note", file = file, key = "note|" .. file.path })
    return
  end
  if file.preview and file.tests and #file.tests.cases > 0 then
    add_tests(doc, s, file, rows, tindex, width)
  else
    add_rows(doc, s, file, rows, tindex, width)
  end
end

--- Files in display order, honouring "hide reviewed".
function M.visible_files(s)
  local out = {}
  for _, f in ipairs(s.files or {}) do
    if not (s.hide_reviewed and f.viewed) then
      out[#out + 1] = f
    end
  end
  return out
end

function M.render(s)
  local screen = s.screens.diff
  if not screen or not vim.api.nvim_buf_is_valid(screen.buf) then
    return
  end
  local buf = screen.buf
  local win = vim.fn.bufwinid(buf)
  local width = win ~= -1 and vim.api.nvim_win_get_width(win) or vim.o.columns
  local doc = Doc.new()
  local cursor = win ~= -1 and vim.api.nvim_win_get_cursor(win) or { 1, 0 }
  local anchor = screen.rows[cursor[1]]
  local top = win ~= -1 and vim.api.nvim_win_call(win, function()
    return vim.fn.line("w0")
  end) or 1

  if s.diff_error then
    doc:blank()
    for _, l in ipairs(util.wrap(s.diff_error, width - 4)) do
      doc:add({ { "  " .. l, "NvimReviewErr" } })
    end
    doc:blank()
    doc:add({ { "  Press R to try again, or o for the overview.", "NvimReviewDim" } })
  elseif not s.files then
    doc:blank()
    doc:add({ { "  Fetching the pull request's commits…", "NvimReviewDim" } })
  else
    local files = M.visible_files(s)
    local reviewed, adds, dels = 0, 0, 0
    for _, f in ipairs(s.files) do
      reviewed = reviewed + (f.viewed and 1 or 0)
      adds, dels = adds + f.additions, dels + f.deletions
    end
    local open, pending = s:thread_counts()
    local summary = {
      { " commits: ", "NvimReviewDim" },
      { s.diff.range and s.diff.range.label or ("all (" .. (s.pr.commits and s.pr.commits.totalCount or "?") .. ")") },
      { "     threads: ", "NvimReviewDim" },
      { open .. " open", open > 0 and "NvimReviewInfo" or "NvimReviewDim" },
    }
    if pending > 0 then
      summary[#summary + 1] = { " · " .. pending .. " pending", "NvimReviewPending" }
    end
    summary[#summary + 1] = { "     reviewed ", "NvimReviewDim" }
    summary[#summary + 1] = { reviewed .. "/" .. #s.files, reviewed == #s.files and "NvimReviewOk" or nil }
    summary[#summary + 1] = { "     +" .. adds, "NvimReviewAdd" }
    summary[#summary + 1] = { " −" .. dels, "NvimReviewDel" }
    if s.hide_reviewed then
      summary[#summary + 1] = { "     reviewed files hidden (gh)", "NvimReviewDim" }
    end
    local under = require("nvim-review.stack").below(s.stack)
    if under then
      summary[#summary + 1] = { ("     on top of #%d"):format(under.number), "NvimReviewInfo" }
    end
    doc:add(summary, { kind = "summary", key = "summary" })
    if s.stale then
      doc:add({ { " New commits were pushed to this pull request. Press R to load them.", "NvimReviewWarn" } },
        { kind = "summary", key = "stale" })
    end
    if s.diff and not s.diff.root then
      doc:add({ { " No local clone of this repository: reading from GitHub. Opening real files, LSP and tests need a clone.", "NvimReviewDim" } },
        { kind = "summary", key = "noclone" })
    end
    if s.worktree_error then
      doc:add({ { " " .. util.trunc(s.worktree_error, width - 2), "NvimReviewWarn" } }, { kind = "summary", key = "wterr" })
    end
    if s.diff.range and not threads_shown(s) then
      doc:add({ { " Showing part of the pull request: comments are hidden and cannot be added. gc returns to all commits.", "NvimReviewDim" } },
        { kind = "summary", key = "rangenote" })
    end
    doc:add({ { string.rep("─", width), "NvimReviewBorder" } }, { kind = "summary", key = "rule" })

    local tindex = threads_shown(s) and thread_ui.index(s.threads) or nil
    for i, file in ipairs(files) do
      file.auto_opened = file.auto_opened or {}
      local ok, err = pcall(add_file, doc, s, file, tindex, width, i, #files)
      if not ok then
        doc:add({ { "   Could not draw this file: " .. tostring(err), "NvimReviewErr" } },
          { kind = "note", file = file, key = "err|" .. file.path })
      end
    end
    -- Threads on files that have since left the pull request.
    if tindex then
      local present = {}
      for _, f in ipairs(s.files) do
        present[f.path] = true
      end
      local orphans = {}
      for path, entry in pairs(tindex) do
        if not present[path] then
          for _, group in ipairs({ entry.file, entry.outdated }) do
            vim.list_extend(orphans, group)
          end
          for _, side in ipairs({ entry.R, entry.L }) do
            for _, list in pairs(side) do
              vim.list_extend(orphans, list)
            end
          end
        end
      end
      if #orphans > 0 then
        doc:add({ { "   Comments on files no longer in this pull request", "NvimReviewSection" } },
          { kind = "note", key = "orphans" }, { line_hl = "NvimReviewFileHeader" })
        for _, thread in ipairs(orphans) do
          doc:add({ { "   " .. thread.path, "NvimReviewPath" } }, { kind = "note", key = "orphan|" .. thread.id })
          add_thread(doc, s, nil, thread, 3, width)
        end
      end
    end
    if #files == 0 then
      doc:blank()
      doc:add({ { s.hide_reviewed and "  Every file is reviewed. Press gh to show them." or "  This pull request changes no files.", "NvimReviewDim" } })
    end
  end

  doc:render(buf, view.ns)
  screen.rows = doc.data
  screen.count = doc:count()

  if win ~= -1 then
    vim.wo[win][0].winbar = require("nvim-review.ui.overview").winbar(s, "diff")
    local target
    if anchor and anchor.key then
      for row = 1, doc:count() do
        local data = doc.data[row]
        if data and data.key == anchor.key then
          target = row
          break
        end
      end
      -- The row is gone (its file was folded): fall back to the file header.
      if not target and anchor.file then
        for row = 1, doc:count() do
          local data = doc.data[row]
          if data and data.kind == "file" and data.file.path == anchor.file.path then
            target = row
            break
          end
        end
      end
    end
    target = math.min(target or cursor[1], doc:count())
    local delta = target - cursor[1]
    pcall(vim.api.nvim_win_call, win, function()
      vim.fn.winrestview({ topline = math.max(1, top + delta), lnum = target, col = cursor[2] })
    end)
  end
end

-- ───────────────────────────────────────────────────────────── actions ──

local function here(s)
  return s.screens.diff.rows[view.row()]
end

local function jump(s, dir, pred, label)
  local screen = s.screens.diff
  if not view.jump(screen.rows, screen.count or 0, dir, pred, false) then
    util.notify("No " .. (dir == 1 and "next " or "previous ") .. label .. ".")
  end
end

--- Where a paragraph motion stops: a code line with nothing on it, a row of
--- folded unchanged lines, a file header, or a line that is not part of any
--- file (the separator under the header, the end of the buffer).
local function is_paragraph_break(data)
  if not data then
    return true
  elseif data.kind == "gap" or data.kind == "file" then
    return true
  elseif data.kind == "line" then
    local row, file = data.row, data.file
    local text = (row.kind == "del" and file.base_lines[row.old] or file.head_lines[row.new]) or ""
    return not text:find("%S")
  end
  return false
end

--- `}` and `{` over the code in the diff, with counts, in normal, visual and
--- operator-pending mode.
local function paragraph(s, dir)
  return function()
    local screen = s.screens.diff
    local last = vim.api.nvim_buf_line_count(0)
    local line = view.row()
    for _ = 1, vim.v.count1 do
      local i = line + dir
      -- Leave the break the cursor is on or next to, then run to the next one.
      while i >= 1 and i <= last and is_paragraph_break(screen.rows[i]) do
        i = i + dir
      end
      while i >= 1 and i <= last and not is_paragraph_break(screen.rows[i]) do
        i = i + dir
      end
      line = math.max(1, math.min(last, i))
    end
    if line ~= view.row() then
      if vim.fn.mode() == "n" then
        vim.cmd("normal! m'")
      end
      vim.api.nvim_win_set_cursor(0, { line, 0 })
    end
  end
end

local function is_change_start(data)
  if not data then
    return false
  end
  if data.kind == "line" then
    return data.row.first == true
  end
  return data.kind == "test" and not data.file.expanded[data.case.id]
end

local function file_of(s)
  local data = here(s)
  return data and data.file, data
end

local function toggle(s)
  local data = here(s)
  if not data then
    return
  end
  if data.kind == "gap" then
    data.file.open_gaps[data.row.gap_id] = true
  elseif data.kind == "test" then
    data.file.expanded[data.case.id] = not data.file.expanded[data.case.id]
  elseif data.kind == "thread" then
    local open = s.thread_open[data.thread.id]
    if open == nil then
      open = thread_ui.default_open(data.thread)
    end
    s.thread_open[data.thread.id] = not open
  elseif data.file then
    data.file.collapsed = not data.file.collapsed
  else
    return
  end
  M.render(s)
end

local function set_all(s, collapsed)
  for _, f in ipairs(s.files or {}) do
    f.collapsed = collapsed
  end
  M.render(s)
end

local function context(s, delta)
  local file = file_of(s)
  if not file then
    return
  end
  local current = file.context == math.huge and 200 or (file.context or config.options.context)
  file.context = math.max(0, current + delta)
  file.open_gaps = {}
  file.collapsed = false
  M.render(s)
end

local function whole_file(s)
  local file = file_of(s)
  if not file then
    return
  end
  if file.context == math.huge then
    file.context = config.options.context
  else
    file.context = math.huge
  end
  file.open_gaps = {}
  file.collapsed = false
  file.preview = false
  M.render(s)
end

local function toggle_preview(s)
  local file = file_of(s)
  if not file then
    return
  end
  if file.category ~= "test" or not file.tests or #file.tests.cases == 0 then
    util.notify("No test cases were found in this file, so there is no preview to switch to.")
    return
  end
  file.preview = not file.preview
  file.collapsed = false
  M.render(s)
end

--- Where the cursor is, in terms a real file understands.
---@return table|nil file, integer|nil line (new-file line), integer|nil col
local function file_position(s)
  local data = here(s)
  if not data or not data.file then
    return nil
  end
  local file = data.file
  if data.kind == "line" then
    local col = math.max(0, vim.api.nvim_win_get_cursor(0)[2] - data.offset)
    return file, data.row.new or data.row.new_at, col, data
  elseif data.kind == "gap" then
    return file, data.row.new_at, 0, data
  elseif data.kind == "thread" then
    return file, data.thread.line or data.thread.originalLine or 1, 0, data
  elseif data.kind == "test" then
    local range = data.case.head_range
    return file, range and range[1] or 1, 0, data
  end
  diffdata.ensure(file)
  local first = file.hunks and file.hunks[1]
  return file, first and math.max(1, first[3]) or 1, 0, data
end
M.file_position = file_position

local function dive(s)
  local data = here(s)
  if data and data.kind == "gap" then
    return toggle(s)
  end
  local file, line, col = file_position(s)
  if not file then
    return
  end
  if file.status == "D" then
    util.notify("This file is deleted in the pull request, so there is no file to open.")
    return
  end
  require("nvim-review.ui.overlay").open(s, file, line, col)
end

local function lsp(s, method)
  local file, line, col, data = file_position(s)
  if not file or not data or data.kind ~= "line" or data.side ~= "R" then
    util.notify("Put the cursor on a line of the new code first.")
    return
  end
  require("nvim-review.lsp").request(s, file, line, col, method)
end

--- The comment target under the cursor or covered by the visual selection.
local function comment_target(s, visual)
  local screen = s.screens.diff
  local last = view.row()
  local first = last
  if visual then
    first = vim.fn.line("v")
    if first > last then
      first, last = last, first
    end
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true), "nx", false)
  end
  local a, b
  for row = first, last do
    local data = screen.rows[row]
    if data and data.kind == "line" then
      a = a or data
      b = data
    end
  end
  if not a then
    local data = screen.rows[last]
    if data and data.kind == "thread" then
      return nil, data.thread
    end
    util.notify("Put the cursor on a line of code to comment on it (gC comments on the whole file).")
    return nil
  end
  if a.file ~= b.file then
    util.notify("A comment cannot span two files.")
    return nil
  end
  return { file = a.file, start = a, finish = b, row = last }
end

local function comment(s, opts)
  return function()
    local mode = vim.fn.mode()
    local visual = mode == "v" or mode == "V" or mode == "\22"
    local target, thread = comment_target(s, visual)
    local compose = require("nvim-review.ui.compose")
    if thread then
      return compose.reply(s, thread)
    end
    if target then
      compose.new_thread(s, {
        file = target.file,
        side = target.finish.side,
        line = target.finish.line,
        start_side = target.start ~= target.finish and target.start.side or nil,
        start_line = target.start ~= target.finish and target.start.line or nil,
        suggestion = opts and opts.suggestion,
      })
    end
  end
end

local function on_thread(s, fn_name)
  return function()
    local data = here(s)
    if not data or data.kind ~= "thread" then
      util.notify("Put the cursor on a comment thread first (]t jumps to the next one).")
      return
    end
    require("nvim-review.actions")[fn_name](s, data.thread, data.comment)
  end
end

local function pick_file(s)
  local files = M.visible_files(s)
  vim.ui.select(files, {
    prompt = "Go to file",
    format_item = function(f)
      return ("%s %s  +%d −%d"):format(f.viewed and "✓" or " ", f.path, f.additions, f.deletions)
    end,
  }, function(file)
    if not file then
      return
    end
    file.collapsed = false
    M.render(s)
    M.goto_key(s, "file|" .. file.path)
  end)
end

--- Move the cursor to the row with `key`.
function M.goto_key(s, key)
  local screen = s.screens.diff
  local win = vim.fn.bufwinid(screen.buf)
  if win == -1 then
    return false
  end
  for row = 1, screen.count or 0 do
    local data = screen.rows[row]
    if data and data.key == key then
      vim.api.nvim_win_set_cursor(win, { row, 0 })
      vim.api.nvim_win_call(win, function()
        vim.cmd("normal! zt")
      end)
      return true
    end
  end
  return false
end

--- Reveal a line of a file in the diff and put the cursor on it.
function M.reveal(s, path, side, line)
  for _, f in ipairs(s.files or {}) do
    if f.path == path then
      f.collapsed = false
      f.preview = false
      diffdata.ensure(f)
      local key = ("line|%s|%s|%d"):format(path, side, line)
      M.render(s)
      if not M.goto_key(s, key) then
        f.context = math.huge
        M.render(s)
        if not M.goto_key(s, key) then
          M.goto_key(s, "file|" .. path)
        end
      end
      vim.cmd("normal! zz")
      return true
    end
  end
  return false
end

local function pick_symbol(s)
  local items = {}
  for _, file in ipairs(M.visible_files(s)) do
    if not file.binary and not file.too_large and file.status ~= "D" then
      diffdata.ensure(file)
      local scope = scope_for(file)
      local seen = {}
      for _, h in ipairs(file.hunks) do
        local line = h[4] > 0 and h[3] or h[3] + 1
        local name, row
        if scope then
          name, row = scope(math.max(0, math.min(#file.head_lines, line) - 1))
        end
        if name and not seen[row] then
          seen[row] = true
          items[#items + 1] = { file = file, line = line, text = name }
        end
      end
    end
  end
  if #items == 0 then
    util.notify("No changed functions or types were found (this needs a tree-sitter parser for the language).")
    return
  end
  vim.ui.select(items, {
    prompt = "Go to changed symbol",
    format_item = function(item)
      return ("%s  —  %s"):format(util.trunc(item.text, 70), vim.fs.basename(item.file.path))
    end,
  }, function(item)
    if item then
      M.reveal(s, item.file.path, "R", item.line)
    end
  end)
end

local function tests(s, scope)
  return function()
    local ok, runner = pcall(require, "nvim-review.tests.neotest")
    if not ok then
      util.warn("Test running is not available: " .. tostring(runner))
      return
    end
    local data = here(s)
    runner.run(s, scope, data)
  end
end

local function actions(s)
  local act = function(name)
    return function()
      require("nvim-review.actions")[name](s)
    end
  end
  return {
    { "next_hunk", "]c", function() jump(s, 1, is_change_start, "change") end, "Next change", group = "Move" },
    { "prev_hunk", "[c", function() jump(s, -1, is_change_start, "change") end, "Previous change", group = "Move" },
    { "next_paragraph", "}", paragraph(s, 1), "Next blank line, fold or file", mode = { "n", "x", "o" }, group = "Move" },
    { "prev_paragraph", "{", paragraph(s, -1), "Previous blank line, fold or file", mode = { "n", "x", "o" }, group = "Move" },
    { "next_file", "]f", function() jump(s, 1, function(d) return d and d.kind == "file" end, "file") end, "Next file", group = "Move" },
    { "prev_file", "[f", function() jump(s, -1, function(d) return d and d.kind == "file" end, "file") end, "Previous file", group = "Move" },
    { "next_thread", "]t", function() jump(s, 1, function(d) return d and d.kind == "thread" and d.first end, "thread") end, "Next comment thread", group = "Move" },
    { "prev_thread", "[t", function() jump(s, -1, function(d) return d and d.kind == "thread" and d.first end, "thread") end, "Previous comment thread", group = "Move" },
    { "next_unreviewed", "]u", function() jump(s, 1, function(d) return d and d.kind == "file" and not d.file.viewed end, "unreviewed file") end, "Next unreviewed file", group = "Move" },
    { "prev_unreviewed", "[u", function() jump(s, -1, function(d) return d and d.kind == "file" and not d.file.viewed end, "unreviewed file") end, "Previous unreviewed file", group = "Move" },
    { "next_pending", "]p", function() jump(s, 1, function(d) return d and d.kind == "thread" and d.comment and d.comment.state == "PENDING" and d.first ~= nil end, "pending comment") end, "Next pending comment of yours", group = "Move" },
    { "prev_pending", "[p", function() jump(s, -1, function(d) return d and d.kind == "thread" and d.comment and d.comment.state == "PENDING" end, "pending comment") end, "Previous pending comment of yours", group = "Move" },
    { "pick_file", "gf", function() pick_file(s) end, "Go to file…", group = "Move" },
    { "pick_symbol", "gs", function() pick_symbol(s) end, "Go to changed function or type…", group = "Move" },

    { "toggle", "<Tab>", function() toggle(s) end, "Fold or unfold the file, test or thread here", group = "Fold" },
    { "collapse_all", "zM", function() set_all(s, true) end, "Fold every file", group = "Fold" },
    { "expand_all", "zR", function() set_all(s, false) end, "Unfold every file", group = "Fold" },
    { "more_context", "+", function() context(s, 10) end, "Show 10 more unchanged lines around changes", group = "Fold" },
    { "less_context", "-", function() context(s, -10) end, "Show 10 fewer", group = "Fold" },
    { "whole_file", "ge", function() whole_file(s) end, "Show the whole file / back to changes only", group = "Fold" },
    { "test_preview", "gS", function() toggle_preview(s) end, "Test file: switch between test list and plain diff", group = "Fold" },

    { "open_file", "<CR>", function() dive(s) end, "Open the real file here (LSP, tree-sitter)", group = "Explore" },
    { "definition", "gd", function() lsp(s, "definition") end, "Go to definition", group = "Explore" },
    { "hover", "K", function() lsp(s, "hover") end, "Hover documentation", group = "Explore" },
    { "references", "grr", function() lsp(s, "references") end, "List references", group = "Explore" },

    { "comment", "c", comment(s), "Comment on the line or selection (on a thread: reply)", mode = { "n", "x" }, group = "Comment" },
    { "suggest", "s", comment(s, { suggestion = true }), "Suggest a change to the line or selection", mode = { "n", "x" }, group = "Comment" },
    { "file_comment", "gC", function()
      local file = file_of(s)
      if file then
        require("nvim-review.ui.compose").new_thread(s, { file = file, whole_file = true })
      end
    end, "Comment on the whole file", group = "Comment" },
    { "reply", "r", on_thread(s, "reply"), "Reply to the thread", group = "Comment" },
    { "resolve", "x", on_thread(s, "toggle_resolved"), "Resolve or unresolve the thread", group = "Comment" },
    { "edit", "e", on_thread(s, "edit_comment"), "Edit your comment", group = "Comment" },
    { "delete", "dd", on_thread(s, "delete_comment"), "Delete your comment", group = "Comment" },
    { "react", "ga", on_thread(s, "react"), "Add or remove a reaction", group = "Comment" },

    { "reviewed", "m", function()
      local file = file_of(s)
      if file then
        require("nvim-review.actions").toggle_viewed(s, file)
      end
    end, "Mark the file reviewed (or not)", group = "Review" },
    { "submit", "S", act("submit"), "Submit your review…", group = "Review" },
    { "approve", "A", act("approve"), "Approve", group = "Review" },

    { "run_test", "t", tests(s, "case"), "Run the test under the cursor", group = "Tests" },
    { "run_file_tests", "T", tests(s, "file"), "Run the changed tests in this file", group = "Tests" },
    { "run_all_tests", "gT", tests(s, "all"), "Run every changed test in the pull request", group = "Tests" },
    { "test_output", "gO", tests(s, "output"), "Show the output of the test under the cursor", group = "Tests" },

    { "overview", "o", function() s:show("overview") end, "Overview", group = "View" },
    { "stack_next", "]s", function() require("nvim-review.actions").stack_move(s, 1) end, "Stack: the pull request on top of this one", group = "Move" },
    { "stack_prev", "[s", function() require("nvim-review.actions").stack_move(s, -1) end, "Stack: the pull request this one sits on", group = "Move" },
    { "commits", "gc", act("pick_commits"), "Show only some commits…", group = "View" },
    { "hide_reviewed", "gh", function()
      s.hide_reviewed = not s.hide_reviewed
      M.render(s)
    end, "Hide or show reviewed files", group = "View" },
    { "inbox", "gi", function() require("nvim-review").inbox() end, "Go to the inbox (this pull request stays open)", group = "View" },
    { "browser", "gx", function()
      local data = here(s)
      if data and data.kind == "thread" and data.thread.comments.nodes[1] then
        util.open_url(data.thread.comments.nodes[1].url)
      else
        util.open_url(s.pr.url .. "/files")
      end
    end, "Open on GitHub", group = "View" },
    { "refresh", "R", function() s:refresh({ diff = true, force = true }) end, "Ask GitHub again", group = "View" },
    { "close", "q", function() s:close() end, "Close this pull request", group = "View" },
  }
end

function M.attach(s)
  local screen = s.screens.diff
  s.thread_open = s.thread_open or {}
  if not screen or not vim.api.nvim_buf_is_valid(screen.buf) then
    screen = {
      buf = view.buffer(("review://%s/diff"):format(s.key), "nvim-review-diff"),
      render = M.render,
      rows = {},
    }
    s.screens.diff = screen
    vim.bo[screen.buf].tabstop = 4
    view.map(screen.buf, "diff", actions(s))
    vim.api.nvim_create_autocmd("WinResized", {
      buffer = screen.buf,
      callback = function()
        M.render(s)
      end,
    })
  end
  view.show(s.win, screen.buf, {
    statusline = view.hints({
      { "]c", "change" }, { "]f", "file" }, { "]t", "thread" }, { "<CR>", "open file" },
      { "c", "comment" }, { "m", "reviewed" }, { "t", "run test" }, { "S", "submit" }, { "g?", "keys" },
    }),
  })
  M.render(s)
  if not s.files and not s.diff_loading then
    diffdata.load(s)
  end
end

return M
