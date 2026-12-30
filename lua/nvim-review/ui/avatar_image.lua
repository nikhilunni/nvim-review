-- Author pictures drawn inline with the kitty graphics protocol, using its
-- Unicode-placeholder mode so that a picture is part of the text and scrolls with it.
local config = require("nvim-review.config")

local M = {}

local dir = vim.fn.stdpath("cache") .. "/nvim-review/avatars"
local PLACEHOLDER = "\u{10EEEE}"
local ROW0 = "\u{0305}"
local COLS = { "\u{0305}", "\u{030D}" }
local FIRST_ID = 0x52560 -- arbitrary base, to stay clear of ids other plugins pick

local state = {
  supported = nil, -- nil: not probed yet
  ready = {}, -- login -> image id
  pending = {},
  failed = {},
  count = 0,
  redraw_timer = nil,
}
M.state = state

local function in_tmux()
  return vim.env.TMUX ~= nil and vim.env.TMUX ~= ""
end

local function send(data)
  if in_tmux() then
    data = "\27Ptmux;" .. data:gsub("\27", "\27\27") .. "\27\\"
  end
  if vim.api.nvim_ui_send then
    vim.api.nvim_ui_send(data)
  else
    io.stdout:write(data)
    io.stdout:flush()
  end
end

--- Terminals known to draw Unicode placeholders. Others may answer the
--- graphics query yet print the placeholders as stray glyphs.
local function known_placeholder_terminal()
  local env = vim.env
  if env.KITTY_WINDOW_ID or (env.TERM or ""):find("kitty") then
    return "kitty"
  end
  if env.GHOSTTY_RESOURCES_DIR or (env.TERM or ""):find("ghostty") or (env.TERM_PROGRAM or ""):lower() == "ghostty" then
    return "ghostty"
  end
  for _, name in ipairs(config.options.avatar_terminals or {}) do
    if (env.TERM_PROGRAM or ""):lower() == name:lower() then
      return name
    end
  end
  return nil
end

-- Note: the protocol has a query escape, but its reply comes back on the
-- input stream and Neovim 0.11 passes it on as typed keys. So support is
-- decided from the terminal's identity alone and nothing is ever queried.

--- Inside tmux, escapes only reach the terminal when passthrough is allowed.
local function tmux_passthrough()
  local r = vim.system({ "tmux", "show", "-gv", "allow-passthrough" }, { text = true }):wait()
  local value = vim.trim(r.stdout or "")
  return r.code == 0 and (value == "on" or value == "all")
end

local function schedule_redraw()
  if state.redraw_timer then
    return
  end
  state.redraw_timer = vim.defer_fn(function()
    state.redraw_timer = nil
    for _, s in pairs(require("nvim-review.session").sessions) do
      s:redraw()
    end
    local inbox = require("nvim-review.ui.inbox")
    if inbox.state.buf then
      inbox.render()
    end
  end, 120)
end

local function is_png(path)
  local f = io.open(path, "rb")
  if not f then
    return false
  end
  local magic = f:read(8)
  f:close()
  return magic == "\137PNG\r\n\26\n"
end

local function transmit(id, path)
  local f = io.open(path, "rb")
  if not f then
    return false
  end
  local data = vim.base64.encode(f:read("*a"))
  f:close()
  local pos, first = 1, true
  while pos <= #data do
    local chunk = data:sub(pos, pos + 4095)
    pos = pos + 4096
    local more = pos <= #data and 1 or 0
    if first then
      -- a=T: transmit and place; U=1: a virtual placement shown through
      -- placeholder cells; two cells wide, one row high; q=2: no replies.
      send(("\27_Gq=2,f=100,a=T,U=1,i=%d,c=2,r=1,m=%d;%s\27\\"):format(id, more, chunk))
      first = false
    else
      send(("\27_Gq=2,m=%d;%s\27\\"):format(more, chunk))
    end
  end
  return true
end

local function fetch(login, url)
  state.pending[login] = true
  vim.fn.mkdir(dir, "p")
  local safe = login:gsub("[^%w%-_.]", "_")
  local raw, png = dir .. "/" .. safe .. ".img", dir .. "/" .. safe .. ".png"

  local function finish(ok)
    state.pending[login] = nil
    if not ok then
      state.failed[login] = true
      return
    end
    state.count = state.count + 1
    local id = FIRST_ID + state.count
    if not transmit(id, png) then
      state.failed[login] = true
      return
    end
    vim.api.nvim_set_hl(0, "NvimReviewAvatar" .. id, { fg = ("#%06x"):format(id) })
    state.ready[login] = id
    schedule_redraw()
  end

  local function convert()
    if is_png(raw) then
      vim.uv.fs_rename(raw, png, function(err)
        vim.schedule(function()
          finish(not err)
        end)
      end)
      return
    end
    local cmd
    if vim.fn.executable("sips") == 1 then
      cmd = { "sips", "-s", "format", "png", raw, "--out", png }
    elseif vim.fn.executable("magick") == 1 then
      cmd = { "magick", raw, png }
    elseif vim.fn.executable("convert") == 1 then
      cmd = { "convert", raw, png }
    end
    if not cmd then
      return finish(false)
    end
    vim.system(cmd, {}, function(r)
      vim.schedule(function()
        finish(r.code == 0 and is_png(png))
      end)
    end)
  end

  local stat = vim.uv.fs_stat(png)
  if stat and os.time() - stat.mtime.sec < 7 * 86400 then
    return finish(true)
  end
  if vim.fn.executable("curl") ~= 1 or not url or url == "" then
    return finish(false)
  end
  vim.system({ "curl", "-sSL", "--max-time", "10", "-o", raw, url }, {}, function(r)
    vim.schedule(function()
      if r.code ~= 0 then
        return finish(false)
      end
      convert()
    end)
  end)
end

--- The chunk that shows `login`'s picture, or nil while it is not available
--- (the caller then draws initials).
function M.chunk(login, url)
  local id = state.ready[login]
  if id then
    return { PLACEHOLDER .. ROW0 .. COLS[1] .. PLACEHOLDER .. ROW0 .. COLS[2], "NvimReviewAvatar" .. id }
  end
  if not state.pending[login] and not state.failed[login] then
    fetch(login, url)
  end
  return nil
end

--- Decide once whether pictures can be used, and switch them on if so.
function M.setup()
  if state.supported ~= nil then
    return
  end
  state.supported = false
  local want = config.options.avatars
  if want == false or #vim.api.nvim_list_uis() == 0 then
    return
  end
  local function enable()
    state.supported = true
    require("nvim-review.ui.avatar").image = M.chunk
    schedule_redraw()
  end
  if want == "force" then
    return enable()
  end
  if not vim.o.termguicolors then
    return
  end
  if not known_placeholder_terminal() then
    return
  end
  if in_tmux() and not tmux_passthrough() then
    return
  end
  enable()
end

--- Why pictures are on or off, for :checkhealth.
function M.describe()
  if config.options.avatars == false then
    return false, "turned off by the `avatars` option"
  end
  if state.supported then
    return true, "on"
  end
  if not vim.o.termguicolors then
    return false, "off: 'termguicolors' is not set"
  end
  if not known_placeholder_terminal() then
    return false, "off: this terminal is not known to draw inline images (kitty and Ghostty are; to try another, add its $TERM_PROGRAM to `avatar_terminals`)"
  end
  if in_tmux() then
    return false, "off: tmux is not passing escapes through (run `tmux set -g allow-passthrough on`)"
  end
  return false, "off"
end

return M
