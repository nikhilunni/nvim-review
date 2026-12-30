local M = {}

---@class NvimReviewConfig
M.defaults = {
  inbox = {
    -- "auto": the current repository when Neovim is inside one with a GitHub
    -- remote, everything otherwise. "repo": always the current repository.
    -- "all": always everything.
    scope = "auto",
    -- Rows fetched per section.
    limit = 50,
  },
  -- Which remote names a repository's GitHub home. "auto" prefers `upstream`
  -- over `origin`, so that forks resolve to the repository that receives PRs.
  remote = "auto",
  -- Directories searched for a local clone when a PR belongs to a repository
  -- other than the current one.
  clone_roots = { "~/Projects" },
  -- Where PR worktrees are created.
  worktree_dir = vim.fn.stdpath("cache") .. "/nvim-review/worktrees",
  -- Directory names to symlink from your clone into each PR worktree, so that
  -- language servers and test runners find installed dependencies there.
  -- Set to {} to keep worktrees untouched.
  link_dependencies = { "node_modules" },
  -- Seconds to reuse an answer from GitHub before asking again; 0 turns one
  -- off. R on any screen always asks again.
  cache = {
    inbox = 120, -- the inbox lists
    stack = 300, -- which pull requests are stacked on which
  },
  -- After submitting a review: "inbox" closes the pull request and returns
  -- to the inbox, "stay" keeps it open.
  after_submit = "inbox",
  -- Author images in comment boxes. true: use them when the terminal supports
  -- inline images. false: always use initials. "force": skip detection.
  avatars = true,
  -- Extra terminals (matched against $TERM_PROGRAM) to treat as able to draw
  -- inline images, besides kitty and Ghostty.
  avatar_terminals = {},
  -- Prefix for review actions inside real file buffers.
  prefix = "<leader>r",
  -- Unchanged lines shown around each change.
  context = 3,
  -- Widest a comment box may be.
  thread_width = 84,
  tests = {
    -- Show test files as a list of changed test cases.
    preview = true,
    -- Extra glob patterns (vim.glob syntax) that mark a file as a test file.
    patterns = {},
  },
  -- Extra glob patterns that mark a file as generated.
  generated = {},
  -- Default merge method; nil uses the repository's own default.
  merge_method = nil,
  -- Override keys per screen: keymaps.inbox, keymaps.overview, keymaps.diff,
  -- keymaps.file. Map an action name to a key, or to false to disable it.
  keymaps = {},
  github_host = "github.com",
}

M.options = vim.deepcopy(M.defaults)

function M.setup(opts)
  M.user = opts -- kept so that a restart can apply the same options again
  M.options = vim.tbl_deep_extend("force", vim.deepcopy(M.defaults), opts or {})
  return M.options
end

return M
