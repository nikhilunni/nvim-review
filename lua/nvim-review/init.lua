local M = {}

local ready = false

local function ensure()
  if ready then
    return
  end
  ready = true
  require("nvim-review.ui.highlight").setup()
  require("nvim-review.ui.avatar_image").setup()
  vim.api.nvim_create_autocmd("ColorScheme", {
    group = vim.api.nvim_create_augroup("nvim-review-highlights", { clear = true }),
    callback = function()
      require("nvim-review.ui.highlight").setup()
    end,
  })
end

--- Optional. Call with a table of options to change the defaults.
function M.setup(opts)
  require("nvim-review.config").setup(opts)
  ensure()
end

--- Open the inbox.
function M.inbox()
  ensure()
  require("nvim-review.ui.inbox").open()
end

--- Open a pull request: a number, owner/name#number or a URL.
function M.open(target, view)
  ensure()
  local session = require("nvim-review.session")
  local repo, number, err = session.parse_target(tostring(target))
  if not repo then
    require("nvim-review.util").err(err)
    return
  end
  return session.open(repo, number, { view = view })
end

--- Remove the worktrees of pull requests that are not open in this Neovim,
--- and everything saved from GitHub.
function M.clean()
  local config = require("nvim-review.config")
  local util = require("nvim-review.util")
  local dir = vim.fs.normalize(config.options.worktree_dir)
  local in_use = {}
  for _, s in pairs(require("nvim-review.session").sessions) do
    if s.worktree then
      in_use[vim.fs.normalize(s.worktree)] = true
    end
  end
  local removed, kept = 0, 0
  for name, kind in vim.fs.dir(dir) do
    local path = dir .. "/" .. name
    if kind == "directory" then
      if in_use[path] then
        kept = kept + 1
      else
        local common = vim.system({ "git", "-C", path, "rev-parse", "--path-format=absolute", "--git-common-dir" }, { text = true }):wait()
        local main = common.code == 0 and vim.fs.dirname(vim.trim(common.stdout)) or nil
        local r = main and vim.system({ "git", "-C", main, "worktree", "remove", "--force", path }, { text = true }):wait()
        if r and r.code == 0 then
          removed = removed + 1
        else
          kept = kept + 1
        end
      end
    end
  end
  local files = require("nvim-review.cache").wipe()
  util.notify(("Removed %d worktree%s%s, and %d saved response%s."):format(removed, removed == 1 and "" or "s",
    kept > 0 and (" (kept " .. kept .. ": in use, or could not be removed)") or "", files, files == 1 and "" or "s"))
end

--- Load the plugin's code afresh and reopen what was open: the pull requests
--- (each on the screen it was showing) and the inbox. Folds, cursor positions
--- and comment text not yet added to a review are not carried over.
function M.restart()
  local session = require("nvim-review.session")
  local inbox = require("nvim-review.ui.inbox")
  local user = require("nvim-review.config").user
  local current = session.current()
  local had_inbox = inbox.state.buf ~= nil and vim.api.nvim_buf_is_valid(inbox.state.buf)
  local on_inbox = had_inbox and vim.api.nvim_get_current_buf() == inbox.state.buf

  local open = {}
  for _, s in pairs(session.sessions) do
    open[#open + 1] = {
      target = ("%s/%s#%d"):format(s.owner, s.name, s.number),
      view = s.view == "diff" and "diff" or "overview",
      current = s == current,
    }
  end
  table.sort(open, function(a, b)
    return (a.current and 1 or 0) < (b.current and 1 or 0)
  end)
  for _, s in pairs(vim.tbl_values(session.sessions)) do
    pcall(s.close, s)
  end
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_get_name(buf):match("^review://") then
      pcall(vim.api.nvim_buf_delete, buf, { force = true })
    end
  end
  for name in pairs(package.loaded) do
    if name == "nvim-review" or name:match("^nvim%-review%.") then
      package.loaded[name] = nil
    end
  end

  -- From here on, everything is the new code.
  local fresh = require("nvim-review")
  if user then
    fresh.setup(user)
  end
  if had_inbox then
    fresh.inbox()
  end
  for _, item in ipairs(open) do
    fresh.open(item.target, item.view)
  end
  if on_inbox then
    fresh.inbox()
  end
  require("nvim-review.util").notify(("Restarted%s."):format(
    #open > 0 and (", reopened " .. #open .. " pull request" .. (#open == 1 and "" or "s")) or ""))
end

--- :Review command entry point.
function M.command(args)
  local arg = vim.trim(args or "")
  if arg == "" or arg == "inbox" then
    M.inbox()
  elseif arg == "clean" then
    M.clean()
  elseif arg == "restart" then
    M.restart()
  elseif arg == "ping" then
    ensure()
    require("nvim-review.notify").ping()
  elseif arg == "log" then
    local path = require("nvim-review.util").log_path()
    if not vim.uv.fs_stat(path) then
      require("nvim-review.util").notify("Nothing has been logged yet.")
      return
    end
    vim.cmd("botright split " .. vim.fn.fnameescape(path))
    vim.bo.readonly, vim.bo.modifiable = true, false
    vim.cmd("normal! G")
  else
    M.open(arg)
  end
end

return M
