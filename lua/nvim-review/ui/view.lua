-- Shared plumbing for the plugin's own screens: scratch buffers, window
-- options, keymaps with user overrides, and the g? help sheet.
local config = require("nvim-review.config")

local M = {}

M.ns = vim.api.nvim_create_namespace("nvim-review")

--- Create a read-only scratch buffer.
function M.buffer(name, filetype)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].swapfile = false
  vim.bo[buf].modifiable = false
  vim.bo[buf].filetype = filetype
  pcall(vim.api.nvim_buf_set_name, buf, name)
  return buf
end

--- Show `buf` in `win` with the options every screen wants.
function M.show(win, buf, opts)
  opts = opts or {}
  vim.api.nvim_win_set_buf(win, buf)
  local wo = vim.wo[win][0]
  wo.number = false
  wo.relativenumber = false
  wo.signcolumn = "no"
  wo.foldcolumn = "0"
  wo.wrap = false
  wo.list = false
  wo.spell = false
  wo.cursorline = true
  wo.colorcolumn = ""
  wo.statuscolumn = ""
  wo.conceallevel = 0
  wo.winfixbuf = false
  if opts.winbar then
    wo.winbar = opts.winbar
  end
  if opts.statusline then
    wo.statusline = opts.statusline
  end
end

--- Escape text for use in 'winbar' / 'statusline'.
function M.esc(s)
  return (tostring(s):gsub("%%", "%%%%"))
end

--- Build a statusline string of key hints: { { "<CR>", "open" }, ... }.
function M.hints(pairs_)
  local parts = {}
  for _, p in ipairs(pairs_) do
    parts[#parts + 1] = ("%%#NvimReviewKey#%s%%#NvimReviewDim# %s"):format(M.esc(p[1]), M.esc(p[2]))
  end
  return " " .. table.concat(parts, "   ") .. "%*"
end

---@class NvimReviewAction
---@field [1] string   action name
---@field [2] string|string[]|false  default key(s)
---@field [3] function handler
---@field [4] string   description
---@field mode? string|string[]
---@field group? string

--- Bind a screen's actions to a buffer, honouring config.keymaps[screen].
---@param buf integer
---@param screen string
---@param actions NvimReviewAction[]
function M.map(buf, screen, actions)
  local overrides = (config.options.keymaps or {})[screen] or {}
  local resolved = {}
  for _, action in ipairs(actions) do
    local name, keys, fn, desc = action[1], action[2], action[3], action[4]
    if overrides[name] ~= nil then
      keys = overrides[name]
    end
    if keys then
      if type(keys) == "string" then
        keys = { keys }
      end
      for _, key in ipairs(keys) do
        vim.keymap.set(action.mode or "n", key, fn, { buffer = buf, desc = desc, nowait = true, silent = true })
      end
      resolved[#resolved + 1] = { keys = keys, desc = desc, group = action.group or "" }
    end
  end
  vim.b[buf].nvim_review_screen = screen
  M.help_tables[buf] = resolved
  vim.keymap.set("n", "g?", function()
    M.help(buf, screen)
  end, { buffer = buf, desc = "Show keys", nowait = true })
  vim.api.nvim_create_autocmd("BufWipeout", {
    buffer = buf,
    once = true,
    callback = function()
      M.help_tables[buf] = nil
    end,
  })
end

M.help_tables = {}

--- Float listing every key on a screen.
function M.help(buf, title)
  local Doc = require("nvim-review.ui.doc")
  local doc = Doc.new()
  local entries = M.help_tables[buf] or {}
  local key_width = 0
  for _, e in ipairs(entries) do
    key_width = math.max(key_width, vim.fn.strdisplaywidth(table.concat(e.keys, " ")))
  end
  local group
  for _, e in ipairs(entries) do
    if e.group ~= group then
      if group ~= nil then
        doc:blank()
      end
      group = e.group
      if group ~= "" then
        doc:add({ { " " .. group, "NvimReviewSection" } })
      end
    end
    local keys = table.concat(e.keys, " ")
    doc:add({
      { "  " .. keys .. string.rep(" ", key_width - vim.fn.strdisplaywidth(keys) + 3), "NvimReviewKey" },
      { e.desc },
    })
  end
  M.float(doc, { title = " Keys: " .. title .. " " })
end

--- Show a document in a centred float that closes on q / <Esc>.
--- Returns buf, win.
function M.float(doc, opts)
  opts = opts or {}
  local width = opts.width or 0
  if width == 0 then
    for _, line in ipairs(doc.lines) do
      width = math.max(width, vim.fn.strdisplaywidth(line))
    end
    width = width + 2
  end
  width = math.max(20, math.min(width, vim.o.columns - 4))
  local height = math.max(1, math.min(opts.height or #doc.lines, vim.o.lines - 6))
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  doc:render(buf, M.ns)
  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    width = width,
    height = height,
    row = math.max(0, math.floor((vim.o.lines - height) / 2) - 1),
    col = math.floor((vim.o.columns - width) / 2),
    style = "minimal",
    border = "rounded",
    title = opts.title,
    footer = opts.footer,
    footer_pos = opts.footer and "left" or nil,
  })
  vim.wo[win].cursorline = opts.cursorline or false
  vim.wo[win].wrap = false
  local function close()
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_close(win, true)
    end
  end
  for _, key in ipairs({ "q", "<Esc>", "<C-c>" }) do
    vim.keymap.set("n", key, close, { buffer = buf, nowait = true })
  end
  return buf, win, close
end

--- Cursor row (1-based) of a window.
function M.row(win)
  return vim.api.nvim_win_get_cursor(win or 0)[1]
end

--- Move the cursor to the next/previous row for which `pred(data, row)` holds.
---@param data table  row -> data
---@param dir 1|-1
---@param wrap? boolean
function M.jump(data, count, dir, pred, wrap)
  local row = M.row()
  local n = count
  local function scan(from, to)
    for r = from, to, dir do
      if pred(data[r], r) then
        return r
      end
    end
  end
  local target = scan(row + dir, dir == 1 and n or 1)
  if not target and wrap ~= false then
    target = scan(dir == 1 and 1 or n, row)
  end
  if target then
    vim.cmd("normal! m'")
    vim.api.nvim_win_set_cursor(0, { target, 0 })
    return true
  end
  return false
end

return M
