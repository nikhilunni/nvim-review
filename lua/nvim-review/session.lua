-- One open pull request: its data, its tabpage and its two screens.
local async = require("nvim-review.async")
local cache = require("nvim-review.cache")
local config = require("nvim-review.config")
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
  self.preview = nil
  self.error = nil
  self:load_behind()
  self:remember()
end

function Session:disk_key()
  return table.concat({ config.options.github_host or "github.com", self.owner, self.name, tostring(self.number) }, "/")
end

--- Keep what was just loaded for the next time this pull request is opened.
--- A merged or closed one will not be reviewed again, so it is dropped.
function Session:remember()
  if not self.loaded then
    return
  end
  if self.pr.state ~= "OPEN" then
    cache.remove("pr", self:disk_key())
    return
  end
  cache.save("pr", self:disk_key(), { pr = self.pr, repo = self.repo, threads = self.threads, viewer = self.viewer })
end

--- Paint what was seen last time while the real data loads. It is only for
--- reading: `loaded` stays false, so nothing can be written against it.
function Session:recall()
  local saved, age = cache.load("pr", self:disk_key())
  if saved and saved.pr and saved.viewer then
    self.pr, self.repo, self.threads, self.viewer = saved.pr, saved.repo, saved.threads or {}, saved.viewer
    self.preview = os.time() - age
  end
end

--- How far the branch is behind its base. GitHub's own "can update" flag is
--- only reliable in repositories that require up-to-date branches, so count.
--- The answer for a given pair of commits never changes, so each pair is
--- asked about once.
function Session:load_behind()
  self.behind = nil
  local pr = self.pr
  local tip = pr.baseRef and pr.baseRef.target and pr.baseRef.target.oid
  if pr.state ~= "OPEN" or not tip or not pr.headRefOid then
    return
  end
  local key = table.concat({ config.options.github_host or "github.com", self.owner, self.name, tip, pr.headRefOid }, "/")
  local known = cache.get("behind", key) or cache.load("behind", key)
  if known then
    self.behind = known
    cache.put("behind", key, known)
    return
  end
  local ok, cmp = pcall(gh.rest, "GET", ("repos/%s/%s/compare/%s...%s"):format(self.owner, self.name, tip, pr.headRefOid),
    nil, { "--jq", "{behind_by}" })
  if ok and type(cmp) == "table" and cmp.behind_by then
    self.behind = cmp.behind_by
    cache.put("behind", key, cmp.behind_by)
    cache.save("behind", key, cmp.behind_by)
  end
end

--- Only the review threads: all that a comment, reply, edit, resolve or
--- reaction can change.
function Session:fetch_threads()
  self.threads = gh.paginate(queries.threads, self:vars(), function(d)
    return d.repository and d.repository.pullRequest and d.repository.pullRequest.reviewThreads
  end) or {}
  self:remember()
end

--- Reload from GitHub and redraw. Safe to call from anywhere.
---@param opts? { diff?: boolean, only?: "threads", force?: boolean }
---   only = "threads": reload just the review threads
---   force: also ask again for what is normally reused (the stack)
function Session:refresh(opts)
  if self.loading then
    -- Whatever is asked for while a reload runs, the next one covers it all.
    self.reload_again = (opts and opts.only == "threads" and self.reload_again ~= "all") and "threads" or "all"
    self.reload_force = self.reload_force or (opts and opts.force)
    return
  end
  self.loading = true
  self:redraw()
  if opts and opts.only == "threads" and self.loaded then
    async.run(function()
      self:fetch_threads()
      self.loading = false
      self:redraw()
      self:refresh_again()
    end, function(err)
      self.loading = false
      self:redraw()
      util.err(err)
    end)
    return
  end
  if opts and opts.force then
    cache.drop("stack", self:stack_prefix())
  end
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
    self:refresh_again()
  end, function(err)
    self.loading = false
    self.error = err
    self:redraw()
    util.err(err)
  end)
end

function Session:refresh_again()
  local again, force = self.reload_again, self.reload_force
  self.reload_again, self.reload_force = nil, nil
  if again then
    self:refresh({ only = again == "threads" and "threads" or nil, force = force })
  end
end

--- Stack answers are remembered per repository.
function Session:stack_prefix()
  return table.concat({ config.options.github_host or "github.com", self.owner, self.name }, "/") .. "#"
end

--- Find the pull requests stacked under and on top of this one. Runs after
--- the screens have painted; a failure only means no stack is shown.
function Session:load_stack()
  if not (self.pr and self.pr.state == "OPEN" and self.pr.baseRefName) then
    self.stack, self.stack_loaded = nil, true
    return
  end
  -- Which branches sit on which changes rarely, so the answer is reused for a
  -- while. The key holds this pull request's own branches: retarget or rename
  -- one and the old answer is no longer found.
  local key = self:stack_prefix() .. table.concat({ self.number, self.pr.baseRefName, self.pr.headRefName or "" }, "|")
  local known = cache.get("stack", key)
  if known then
    self.stack, self.stack_loaded = known.stack or nil, true
    self:redraw()
    return
  end
  async.run(function()
    self.stack = require("nvim-review.stack").load(self)
    self.stack_loaded = true
    cache.put("stack", key, { stack = self.stack or false })
    -- One walk answers the question for every pull request in the stack, so
    -- stepping through it with ]s and [s asks nothing more.
    if self.stack then
      for i, item in ipairs(self.stack.items) do
        if i ~= self.stack.index then
          local theirs = self:stack_prefix() .. table.concat({ item.number, item.baseRefName, item.headRefName or "" }, "|")
          cache.put("stack", theirs, { stack = vim.tbl_extend("force", {}, self.stack, { index = i }) })
        end
      end
    end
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
  s:recall()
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
