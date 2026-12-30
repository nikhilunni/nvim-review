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

--- Remove the worktrees of pull requests that are not open in this Neovim.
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
  util.notify(("Removed %d worktree%s%s."):format(removed, removed == 1 and "" or "s",
    kept > 0 and (", kept " .. kept .. " (in use, or could not be removed)") or ""))
end

--- :Review command entry point.
function M.command(args)
  local arg = vim.trim(args or "")
  if arg == "" or arg == "inbox" then
    M.inbox()
  elseif arg == "clean" then
    M.clean()
  else
    M.open(arg)
  end
end

return M
