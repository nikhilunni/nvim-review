-- Local git: repository detection, fetching PR commits, file contents, worktrees.
local async = require("nvim-review.async")
local config = require("nvim-review.config")
local util = require("nvim-review.util")

local M = {}

local ENV = { GIT_TERMINAL_PROMPT = "0", GIT_OPTIONAL_LOCKS = "0" }

--- Run git in `cwd`; returns the vim.system result.
function M.run(cwd, args, opts)
  local cmd = { "git" }
  if cwd then
    vim.list_extend(cmd, { "-C", cwd })
  end
  vim.list_extend(cmd, args)
  return async.system(cmd, vim.tbl_extend("force", { env = ENV }, opts or {}))
end

--- Run git and return trimmed stdout, or nil when it failed.
function M.out(cwd, args)
  local r = M.run(cwd, args)
  if r.code ~= 0 then
    return nil, vim.trim(r.stderr or "")
  end
  return vim.trim(r.stdout or "")
end

--- Split an "owner/name" style remote URL. Returns nil for other hosts.
function M.parse_remote(url)
  local host = config.options.github_host:gsub("%p", "%%%0")
  url = vim.trim(url):gsub("%.git$", ""):gsub("/$", "")
  local owner, name = url:match("^[%w%-_.]+@" .. host .. ":([^/]+)/(.+)$")
  if not owner then
    owner, name = url:match("^%a[%w+.-]*://[^/]*" .. host .. "[:%d]*/([^/]+)/(.+)$")
  end
  if owner and name and not name:find("/") then
    return owner, name
  end
  return nil
end

-- Synchronous on purpose: it is one fast local command and callers need the answer
-- before deciding what to draw.
local function sync(cwd, args)
  local r = vim.system(vim.list_extend({ "git", "-C", cwd }, args), { text = true, env = ENV }):wait()
  if r.code ~= 0 then
    return nil
  end
  return vim.trim(r.stdout or "")
end

--- Top-level directory of the repository containing `dir`, or nil.
function M.root(dir)
  dir = dir or vim.fn.getcwd()
  if vim.fn.isdirectory(dir) == 0 then
    return nil
  end
  local out = sync(dir, { "rev-parse", "--show-toplevel" })
  return out ~= "" and out or nil
end

--- The GitHub repository a clone belongs to: { owner, name, remote, root }.
function M.github_repo(root)
  if not root then
    return nil
  end
  local out = sync(root, { "remote", "-v" })
  if not out then
    return nil
  end
  local found = {}
  local order = {}
  for line in out:gmatch("[^\n]+") do
    local remote, url = line:match("^(%S+)%s+(%S+)")
    if remote and not found[remote] then
      local owner, name = M.parse_remote(url)
      if owner then
        found[remote] = { owner = owner, name = name, remote = remote, root = root }
        order[#order + 1] = remote
      end
    end
  end
  local want = config.options.remote
  if want ~= "auto" then
    return found[want]
  end
  return found.upstream or found.origin or (order[1] and found[order[1]])
end

--- The GitHub repository for the current working directory, if any.
function M.current_repo()
  return M.github_repo(M.root())
end

local function remotes_in_config(git_dir)
  local f = io.open(git_dir .. "/config", "r")
  if not f then
    return {}
  end
  local out, remote = {}, nil
  for line in f:lines() do
    local section = line:match('^%s*%[remote "(.-)"%]')
    if section then
      remote = section
    elseif line:match("^%s*%[") then
      remote = nil
    elseif remote then
      local url = line:match("^%s*url%s*=%s*(.+)$")
      if url then
        out[#out + 1] = { remote = remote, url = url }
      end
    end
  end
  f:close()
  return out
end

--- Find a local clone of owner/name. Looks at the current repository, then at
--- remembered locations, then one and two levels below each clone root.
--- @return { root: string, remote: string }|nil
function M.find_clone(owner, name)
  local key = (owner .. "/" .. name):lower()
  local function matches(root)
    if vim.fn.isdirectory(root .. "/.git") == 0 then
      return nil
    end
    for _, r in ipairs(remotes_in_config(root .. "/.git")) do
      local o, n = M.parse_remote(r.url)
      if o and (o .. "/" .. n):lower() == key then
        return { root = root, remote = r.remote }
      end
    end
  end

  local here = M.root()
  if here then
    local repo = M.github_repo(here)
    if repo and (repo.owner .. "/" .. repo.name):lower() == key then
      return { root = here, remote = repo.remote }
    end
    local hit = matches(here)
    if hit then
      return hit
    end
  end

  local state = util.state()
  state.clones = state.clones or {}
  if state.clones[key] then
    local hit = matches(state.clones[key])
    if hit then
      return hit
    end
    state.clones[key] = nil
  end

  for _, base in ipairs(config.options.clone_roots) do
    base = vim.fs.normalize(base)
    local direct = matches(base)
    if direct then
      return direct
    end
    for entry, kind in vim.fs.dir(base, { depth = 2 }) do
      if kind == "directory" or kind == "link" then
        local hit = matches(base .. "/" .. entry)
        if hit then
          state.clones[key] = hit.root
          util.save_state()
          return hit
        end
      end
    end
  end
  return nil
end

function M.has_commit(root, oid)
  return M.run(root, { "cat-file", "-e", oid .. "^{commit}" }).code == 0
end

--- Bring a PR's head and its base branch into the clone.
function M.fetch_pr(root, remote, number, base_ref)
  local args = {
    "fetch", "--no-tags", "--quiet", remote,
    ("+refs/pull/%d/head:refs/nvim-review/pr-%d"):format(number, number),
  }
  if base_ref then
    args[#args + 1] = ("+refs/heads/%s:refs/remotes/%s/%s"):format(base_ref, remote, base_ref)
  end
  local r = M.run(root, args)
  return r.code == 0, vim.trim(r.stderr or "")
end

function M.merge_base(root, a, b)
  return M.out(root, { "merge-base", a, b })
end

--- Files changed between two commits.
--- @return { path: string, old_path?: string, status: string, additions: integer, deletions: integer, binary: boolean }[]
function M.changed_files(root, base, head)
  local stat = M.run(root, { "diff", "--numstat", "-M", "-z", base, head })
  local names = M.run(root, { "diff", "--name-status", "-M", "-z", base, head })
  if stat.code ~= 0 or names.code ~= 0 then
    error("git diff failed: " .. vim.trim(stat.stderr or names.stderr or ""), 0)
  end
  local files, by_path = {}, {}
  local parts = vim.split(names.stdout, "\0", { plain = true })
  local i = 1
  while i <= #parts and parts[i] ~= "" do
    local code = parts[i]:sub(1, 1)
    local file
    if code == "R" or code == "C" then
      file = { status = code, old_path = parts[i + 1], path = parts[i + 2] }
      i = i + 3
    else
      file = { status = code, path = parts[i + 1] }
      i = i + 2
    end
    file.additions, file.deletions, file.binary = 0, 0, false
    files[#files + 1] = file
    by_path[file.path] = file
  end
  parts = vim.split(stat.stdout, "\0", { plain = true })
  i = 1
  while i <= #parts and parts[i] ~= "" do
    local adds, dels, path = parts[i]:match("^(%S+)\t(%S+)\t(.*)$")
    if path == "" then
      path = parts[i + 2]
      i = i + 3
    else
      i = i + 1
    end
    local file = by_path[path]
    if file then
      if adds == "-" then
        file.binary = true
      else
        file.additions, file.deletions = tonumber(adds), tonumber(dels)
      end
    end
  end
  return files
end

--- Read many blobs in one process.
--- @param specs string[]  "<rev>:<path>"
--- @return table<string, string>  spec -> content (missing specs are absent)
function M.contents(root, specs)
  if #specs == 0 then
    return {}
  end
  local r = M.run(root, { "cat-file", "--batch" }, { stdin = table.concat(specs, "\n") .. "\n", text = false })
  if r.code ~= 0 then
    error("git cat-file failed: " .. vim.trim(r.stderr or ""), 0)
  end
  local out, data, pos = {}, r.stdout or "", 1
  for _, spec in ipairs(specs) do
    local nl = data:find("\n", pos, true)
    if not nl then
      break
    end
    local header = data:sub(pos, nl - 1)
    local size = header:match("^%x+ %a+ (%d+)$")
    if size then
      size = tonumber(size)
      out[spec] = data:sub(nl + 1, nl + size)
      pos = nl + size + 2
    else
      pos = nl + 1
    end
  end
  return out
end

--- Git attributes used for classification.
--- @return table<string, table<string, string>>  path -> attribute -> value
function M.attrs(root, rev, paths)
  if #paths == 0 then
    return {}
  end
  local args = {
    "check-attr", "--stdin", "-z", "--source=" .. rev,
    "linguist-generated", "linguist-vendored", "linguist-documentation",
  }
  local r = M.run(root, args, { stdin = table.concat(paths, "\0") .. "\0" })
  local out = {}
  if r.code ~= 0 then
    return out
  end
  local parts = vim.split(r.stdout or "", "\0", { plain = true })
  for i = 1, #parts - 2, 3 do
    local path, attr, value = parts[i], parts[i + 1], parts[i + 2]
    if value ~= "unspecified" then
      out[path] = out[path] or {}
      out[path][attr] = value
    end
  end
  return out
end

--- Create or update the worktree for a PR, pinned to `oid`.
--- @return string|nil path, string|nil err
function M.worktree(root, slug, oid)
  local dir = vim.fs.normalize(config.options.worktree_dir)
  local path = dir .. "/" .. slug
  vim.fn.mkdir(dir, "p")
  M.run(root, { "worktree", "prune" })
  if vim.fn.isdirectory(path) == 1 and vim.uv.fs_stat(path .. "/.git") then
    local head = M.out(path, { "rev-parse", "HEAD" })
    if head == oid then
      return path
    end
    local r = M.run(path, { "checkout", "--detach", "--quiet", oid })
    if r.code ~= 0 then
      return nil, vim.trim(r.stderr or "")
    end
    return path
  end
  local r = M.run(root, { "worktree", "add", "--detach", "--quiet", path, oid })
  if r.code ~= 0 then
    return nil, vim.trim(r.stderr or "")
  end
  return path
end

--- Symlink dependency directories (such as node_modules) from the main clone
--- into a worktree, so language servers and test runners find what they need.
--- Looks up to three levels deep; never replaces anything that exists.
---@param names string[]
---@return integer linked
function M.link_dependencies(root, worktree, names)
  if not names or #names == 0 then
    return 0
  end
  local wanted = {}
  for _, name in ipairs(names) do
    wanted[name] = true
  end
  local linked = 0
  local function walk(rel, depth)
    local dir = rel == "" and root or (root .. "/" .. rel)
    local handle = vim.uv.fs_scandir(dir)
    if not handle then
      return
    end
    while true do
      local name, kind = vim.uv.fs_scandir_next(handle)
      if not name then
        break
      end
      local child = rel == "" and name or (rel .. "/" .. name)
      if wanted[name] and (kind == "directory" or kind == "link") then
        local target = worktree .. "/" .. child
        -- Only where the worktree has the surrounding directory and nothing in the way.
        if vim.uv.fs_stat(vim.fs.dirname(target)) and not vim.uv.fs_lstat(target) then
          if vim.uv.fs_symlink(root .. "/" .. child, target) then
            linked = linked + 1
          end
        end
      elseif kind == "directory" and depth < 3 and name:sub(1, 1) ~= "." then
        walk(child, depth + 1)
      end
    end
  end
  walk("", 0)
  return linked
end

--- Remove a PR worktree.
function M.remove_worktree(root, slug)
  local path = vim.fs.normalize(config.options.worktree_dir) .. "/" .. slug
  if vim.fn.isdirectory(path) == 1 then
    M.run(root, { "worktree", "remove", "--force", path })
  end
end

--- Commits in base that the head does not have.
function M.behind_count(root, base, head)
  local out = M.out(root, { "rev-list", "--count", head .. ".." .. base })
  return out and tonumber(out) or nil
end

--- A pull request's tab has the worktree as its directory, so moving between
--- it and another tab changes Neovim's directory each time. Plugins that
--- react to DirChanged can take that badly when the other tab's directory is
--- not a project: a test adapter that searches a directory tree for its
--- project files will search the whole home directory, with the editor
--- frozen meanwhile.
---
--- So: when switching windows or tabs moves Neovim into a directory that is
--- not inside a repository, that one DirChanged is not announced. The
--- directory itself still changes, and :cd and friends are untouched.
local guarded = false
function M.guard_directory_changes()
  if guarded then
    return
  end
  guarded = true
  vim.api.nvim_create_autocmd("DirChangedPre", {
    group = vim.api.nvim_create_augroup("nvim-review-cwd", { clear = true }),
    callback = function()
      local event = vim.v.event
      local config = require("nvim-review.config").options
      if not event.changed_window or config.quiet_directory_changes == false then
        return
      end
      if next(require("nvim-review.session").sessions) == nil then
        return
      end
      local dir = event.directory
      if type(dir) ~= "string" or (dir ~= vim.uv.os_homedir() and vim.fs.root(dir, ".git")) then
        return
      end
      local old = vim.o.eventignore
      vim.opt.eventignore:append("DirChanged")
      vim.schedule(function()
        vim.o.eventignore = old
      end)
    end,
  })
end

return M
