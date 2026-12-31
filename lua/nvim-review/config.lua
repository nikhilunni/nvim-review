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
  cache = {
    -- Seconds between checks for changes while the inbox is on screen, and
    -- the longest the inbox is shown without checking. 0: only when R is pressed.
    inbox = 120,
    -- Seconds to reuse the answer to "which pull requests are stacked on which".
    stack = 300,
    -- Keep the inbox and opened pull requests on disk, so a new Neovim shows
    -- them at once and only asks GitHub what changed.
    disk = true,
    days = 7,    -- delete a disk entry this long after it was last written
    max_mb = 50, -- and the oldest entries beyond this size
  },
  -- News from the inbox check: someone asked for your review, a pull request
  -- you reviewed got new commits, one of yours was approved, and so on.
  notify = {
    enabled = true,
    -- A macOS system sound by name (Glass, Tink, Pop, Ping, Hero, Purr, …),
    -- or the path of a sound file. false: silent.
    sound = "Glass",
    -- A desktop notification (a banner, on macOS).
    --   "auto": a terminal that takes status reports (below) raises its own,
    --           and clicking it leads to this pane; anywhere else the plugin
    --           raises one with terminal-notifier, osascript or notify-send.
    --   true:   always raise one with a command. Clicking it opens that
    --           command's app, not the terminal.
    --   false:  never.
    desktop = "auto",
    -- Report to the terminal with the Program Status Protocol (OSC 7501), so
    -- the pane shows that something is waiting. "auto": ask the terminal
    -- whether it supports the protocol and report only if it says yes.
    -- true: report without asking. false: never.
    status = "auto",
    -- Keep checking after you leave the inbox (about 30 points an hour).
    -- false: only while the inbox is on screen.
    background = true,
    on = {
      review_requested = true,
      new_commits = true, -- on a pull request you have reviewed
      approved = true, -- one of yours
      changes_requested = true, -- one of yours
      checks_failed = true, -- one of yours
    },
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
  -- While a pull request is open, do not announce (DirChanged) a directory
  -- change caused by moving to a tab whose directory is outside any
  -- repository. Plugins that scan the new directory would freeze the editor
  -- on a home directory. false: announce every change.
  quiet_directory_changes = true,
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
