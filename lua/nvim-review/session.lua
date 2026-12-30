-- One open pull request: its data, its tabpage and its two screens.
local async = require("nvim-review.async")
local gh = require("nvim-review.gh.client")
local model = require("nvim-review.model")
local queries = require("nvim-review.gh.queries")
local util = require("nvim-review.util")

local M = {}

---@type table<string, NvimReviewSession>
M.sessions = {}

---@class NvimReviewSession
---@field key string
---@field owner string
---@field name string
---@field number integer
---@field pr table            pull request data (starts as the inbox row, then the full overview)
---@field repo table|nil      repository settings
---@field threads table[]     review threads
---@field files table[]|nil   changed files once the diff is loaded
---@field tab integer
---@field win integer
---@field view string
local Session = {}
Session.__index = Session

function Session:vars()
  return { owner = self.owner, name = self.name, number = self.number }
end

function Session:slug()
  return ("%s-%s-%d"):format(self.owner, self.name, self.number)
end

function Session:alive()
  return self.tab and vim.api.nvim_tabpage_is_valid(self.tab)
end

--- Redraw whichever screens exist.
function Session:redraw()
  if not self:alive() then
    return
  end
  for _, screen in pairs(self.screens) do
    if screen.render then
      screen.render(self)
    end
  end
end

--- Fetch the overview (and threads) from GitHub. Async.
function Session:fetch()
  local results = async.all({
    function()
      return gh.graphql(queries.overview, self:vars())
    end,
    function()
      return (gh.paginate(queries.threads, self:vars(), function(d)
        return d.repository and d.repository.pullRequest and d.repository.pullRequest.reviewThreads
      end))
    end,
    function()
      return gh.viewer()
    end,
  })
  for _, r in ipairs(results) do
    if not r[1] then
      error(r[2], 0)
    end
  end
  local data = results[1][2]
  if not (data.repository and data.repository.pullRequest) then
    error(("Pull request %s was not found, or you cannot see it."):format(self.key), 0)
  end
  self.repo = data.repository
  self.pr = data.repository.pullRequest
  self.repo.pullRequest = nil
  self.threads = results[2][2] or {}
  self.viewer = results[3][2]
  self.pending_review = nil
  for _, review in ipairs(self.pr.pendingReviews and self.pr.pendingReviews.nodes or {}) do
    if review.author and review.author.login == self.viewer.login then
      self.pending_review = review
    end
  end
  self.loaded = true
  self.error = nil
  -- How far the branch is behind its base. GitHub's own "can update" flag is
  -- only reliable in repositories that require up-to-date branches, so count.
  self.behind = nil
  if self.pr.state == "OPEN" and self.pr.baseRefName and self.pr.headRefOid then
    -- By branch name: the base commit GitHub reports for a pull request can lag behind the branch.
    local ok, cmp = pcall(gh.rest, "GET", ("repos/%s/%s/compare/%s...%s"):format(
      self.owner, self.name, self.pr.baseRefName, self.pr.headRefOid), nil, { "--jq", "{behind_by}" })
    if ok and type(cmp) == "table" then
      self.behind = cmp.behind_by
    end
  end
end

--- Reload from GitHub and redraw. Safe to call from anywhere.
function Session:refresh(opts)
  if self.loading then
    self.reload_again = true
    return
  end
  self.loading = true
  self:redraw()
  async.run(function()
    local old_head = self.pr and self.pr.headRefOid
    self:fetch()
    self.loading = false
    if self.diff and old_head and self.pr.headRefOid ~= self.diff.head then
      self.stale = true
    end
    if self.screens.diff and (opts and opts.diff or not self.diff) and not self.diff_loading then
      require("nvim-review.diffdata").load(self)
    end
    self:redraw()
    self:load_stack()
    if self.reload_again then
      self.reload_again = nil
      self:refresh(opts)
    end
  end, function(err)
    self.loading = false
    self.error = err
    self:redraw()
    util.err(err)
  end)
end

--- Find the pull requests stacked under and on top of this one. Runs after
--- the screens have painted; a failure only means no stack is shown.
function Session:load_stack()
  if not (self.pr and self.pr.state == "OPEN" and self.pr.baseRefName) then
    self.stack, self.stack_loaded = nil, true
    return
  end
  async.run(function()
    self.stack = require("nvim-review.stack").load(self)
    self.stack_loaded = true
    self:redraw()
  end, function()
    self.stack_loaded = true
  end)
end

--- Number of unresolved threads and of the viewer's pending comments.
function Session:thread_counts()
  local open, pending, resolved = 0, 0, 0
  for _, t in ipairs(self.threads or {}) do
    if t.isResolved then
      resolved = resolved + 1
    else
      open = open + 1
    end
    for _, c in ipairs(t.comments.nodes) do
      if c.state == "PENDING" then
        pending = pending + 1
      end
    end
  end
  return open, pending, resolved
end

--- Switch the session's window to a screen: "overview" or "diff".
function Session:show(name)
  if not self:alive() then
    return
  end
  vim.api.nvim_set_current_tabpage(self.tab)
  if not (self.win and vim.api.nvim_win_is_valid(self.win)) then
    self.win = vim.api.nvim_tabpage_get_win(self.tab)
  end
  vim.api.nvim_set_current_win(self.win)
  self.view = name
  local module = name == "diff" and require("nvim-review.ui.review") or require("nvim-review.ui.overview")
  module.attach(self)
end

function Session:close()
  M.sessions[self.key] = nil
  local tab = self.tab
  self.tab = nil
  local screens = {}
  for _, screen in pairs(self.screens) do
    screens[#screens + 1] = screen
  end
  for _, screen in ipairs(screens) do
    if screen.detach then
      -- A real file: leave the buffer alone, just take the overlay off.
      pcall(screen.detach)
    elseif screen.buf and vim.api.nvim_buf_is_valid(screen.buf) then
      pcall(vim.api.nvim_buf_delete, screen.buf, { force = true })
    end
  end
  -- A finished pull request does not need its worktree any more.
  if self.loaded and self.pr.state ~= "OPEN" and self.diff and self.diff.root and self.worktree then
    local root, slug = self.diff.root, self:slug()
    async.run(function()
      require("nvim-review.git").remove_worktree(root, slug)
    end, function() end)
  end
  if self.on_close then
    for _, fn in ipairs(self.on_close) do
      pcall(fn)
    end
  end
  if tab and vim.api.nvim_tabpage_is_valid(tab) then
    if #vim.api.nvim_list_tabpages() > 1 then
      local nr = vim.api.nvim_tabpage_get_number(tab)
      pcall(vim.cmd, nr .. "tabclose")
    else
      vim.cmd("enew")
    end
  end
  local inbox = require("nvim-review.ui.inbox")
  if inbox.state.buf and vim.api.nvim_buf_is_valid(inbox.state.buf) then
    local wins = vim.fn.win_findbuf(inbox.state.buf)
    if #wins > 0 then
      vim.api.nvim_set_current_win(wins[1])
    elseif #vim.api.nvim_list_tabpages() == 1 and vim.api.nvim_buf_get_name(0) == "" then
      require("nvim-review.ui.view").show(0, inbox.state.buf)
      inbox.render()
    end
  end
end

--- The session that owns the current tabpage, if any.
function M.current()
  local key = vim.t.nvim_review_key
  return key and M.sessions[key] or nil
end

--- Open a pull request (or focus it if already open).
---@param repo { owner: string, name: string }
---@param number integer
---@param opts? { view?: string, seed?: table }
function M.open(repo, number, opts)
  opts = opts or {}
  local key = model.key(repo.owner, repo.name, number)
  local s = M.sessions[key]
  if s and s:alive() then
    s:show(opts.view or s.view or "overview")
    return s
  end
  s = setmetatable({
    key = key,
    owner = repo.owner,
    name = repo.name,
    number = number,
    pr = opts.seed or { number = number, title = "", repository = { nameWithOwner = repo.owner .. "/" .. repo.name } },
    threads = {},
    thread_open = {},
    drafts = {},
    screens = {},
    on_close = {},
    loaded = false,
  }, Session)
  M.sessions[key] = s
  vim.cmd("tabnew")
  s.tab = vim.api.nvim_get_current_tabpage()
  s.win = vim.api.nvim_get_current_win()
  vim.t.nvim_review_key = key
  local scratch = vim.api.nvim_get_current_buf()
  s:show(opts.view or "overview")
  if vim.api.nvim_buf_is_valid(scratch) and vim.api.nvim_buf_get_name(scratch) == "" then
    pcall(vim.api.nvim_buf_delete, scratch, {})
  end
  s:refresh()
  return s
end

--- Parse "123", "owner/name#123" or a pull request URL.
function M.parse_target(arg)
  local owner, name, number = arg:match("github[%w.]*/([^/]+)/([^/]+)/pull/(%d+)")
  if not owner then
    owner, name, number = arg:match("^([^/%s]+)/([^#%s]+)#(%d+)$")
  end
  if owner then
    return { owner = owner, name = name }, tonumber(number)
  end
  number = arg:match("^#?(%d+)$")
  if number then
    local repo = require("nvim-review.git").current_repo()
    if not repo then
      return nil, nil, "A bare number needs a repository: run this inside a clone, or pass owner/name#number or a URL."
    end
    return { owner = repo.owner, name = repo.name }, tonumber(number)
  end
  return nil, nil, "Could not read `" .. arg .. "` as a pull request. Use a number, owner/name#number or a URL."
end

return M
