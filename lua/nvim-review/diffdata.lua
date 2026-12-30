-- Loads a pull request's changes from the local clone into the session.
local async = require("nvim-review.async")
local classify = require("nvim-review.classify")
local config = require("nvim-review.config")
local diff = require("nvim-review.diff")
local gh = require("nvim-review.gh.client")
local git = require("nvim-review.git")
local highlight = require("nvim-review.ui.highlight")
local queries = require("nvim-review.gh.queries")

local M = {}

local MAX_BYTES = 1024 * 1024
local BIG_DIFF = 600

local function is_binary(text)
  return text ~= nil and text:sub(1, 8000):find("\0", 1, true) ~= nil
end

--- Compute a file's hunks and comment ranges on first use.
function M.ensure(file)
  if file.hunks or file.binary or file.too_large then
    return file
  end
  file.base_lines = diff.lines(file.base_text)
  file.head_lines = diff.lines(file.head_text)
  -- vim.diff wants a trailing newline on both sides to compare the last line fairly.
  local old = #file.base_lines > 0 and (table.concat(file.base_lines, "\n") .. "\n") or ""
  local new = #file.head_lines > 0 and (table.concat(file.head_lines, "\n") .. "\n") or ""
  file.hunks = diff.hunks(old, new)
  file.can_left, file.can_right = diff.commentable(old, new, #file.base_lines, #file.head_lines)
  return file
end

--- Syntax highlights for one side of a file, cached.
function M.captures(file, side)
  local key = side == "L" and "hl_base" or "hl_head"
  if file[key] == nil then
    local text = side == "L" and file.base_text or file.head_text
    if file.lang and text and #text < MAX_BYTES / 2 then
      file[key] = highlight.captures(text, file.lang)
    else
      file[key] = {}
    end
  end
  return file[key]
end

local NO_CLONE = "No local clone of %s/%s was found (looked in the current directory and under: %s)."

--- Without a clone: file list, merge base and contents straight from GitHub.
--- Slower and limited to reading; opening real files needs a clone.
local function from_api(s)
  local pr = s.pr
  local compare = gh.runner({
    "gh", "api", ("repos/%s/%s/compare/%s...%s"):format(s.owner, s.name, pr.baseRefOid, pr.headRefOid),
    "--jq", ".merge_base_commit.sha",
  }, {})
  local base = vim.trim(compare.stdout or "")
  if compare.code ~= 0 or not base:match("^%x+$") then
    error("Could not find where this branch left " .. (pr.baseRefName or "its base") .. ": " .. vim.trim(compare.stderr or ""), 0)
  end
  local tip = pr.headRefOid
  local pages = gh.rest("GET", ("repos/%s/%s/pulls/%d/files?per_page=100"):format(s.owner, s.name, s.number), nil,
    { "--paginate", "--slurp" }) or {}
  local status = { added = "A", removed = "D", renamed = "R", copied = "C" }
  local files = {}
  for _, page in ipairs(pages) do
    for _, f in ipairs(page) do
      files[#files + 1] = {
        path = f.filename,
        old_path = f.previous_filename,
        status = status[f.status] or "M",
        additions = f.additions or 0,
        deletions = f.deletions or 0,
        binary = false,
      }
    end
  end

  local wanted = {}
  for _, f in ipairs(files) do
    if f.status ~= "A" then
      wanted[#wanted + 1] = base .. ":" .. (f.old_path or f.path)
    end
    if f.status ~= "D" then
      wanted[#wanted + 1] = tip .. ":" .. f.path
    end
  end
  local contents, binary = {}, {}
  for start = 1, #wanted, 40 do
    local vars, decls, fields = { owner = s.owner, name = s.name }, {}, {}
    for i = start, math.min(start + 39, #wanted) do
      local key = "e" .. i
      vars[key] = wanted[i]
      decls[#decls + 1] = "$" .. key .. ": String!"
      fields[#fields + 1] = ("%s: object(expression: $%s) { ... on Blob { text isBinary isTruncated } }"):format(key, key)
    end
    local query = ("query($owner: String!, $name: String!, %s) { repository(owner: $owner, name: $name) { %s } }"):format(
      table.concat(decls, ", "), table.concat(fields, " "))
    local data = gh.graphql(query, vars, { partial = true })
    for i = start, math.min(start + 39, #wanted) do
      local blob = data.repository and data.repository["e" .. i]
      if blob then
        if blob.isBinary or blob.isTruncated or blob.text == nil then
          binary[wanted[i]] = true
        else
          contents[wanted[i]] = blob.text
        end
      end
    end
  end
  for _, f in ipairs(files) do
    if binary[base .. ":" .. (f.old_path or f.path)] or binary[tip .. ":" .. f.path] then
      f.binary = true
    end
  end
  return files, contents, base, tip
end

--- Whether a file starts folded.
local function starts_collapsed(file)
  if file.viewed then
    return true
  end
  if file.category == "generated" or file.binary or file.too_large then
    return true
  end
  if file.status == "D" then
    return true
  end
  return file.additions + file.deletions > BIG_DIFF
end

--- Load (or reload) the diff for session `s`. Async; call inside async.run.
---@param s NvimReviewSession
---@param range? { base: string, head: string, label: string }  restrict to a commit range
function M.load_async(s, range)
  local pr = s.pr
  local clone = git.find_clone(s.owner, s.name)
  local files, contents, attrs, viewed, base, tip = nil, nil, {}, {}, nil, nil
  local head = pr.headRefOid
  local root, merge_base, behind, fetched

  local function viewed_states()
    return (gh.paginate(queries.files, s:vars(), function(d)
      return d.repository and d.repository.pullRequest and d.repository.pullRequest.files
    end))
  end

  if not clone then
    if range then
      error(NO_CLONE:format(s.owner, s.name, table.concat(config.options.clone_roots, ", "))
        .. " Showing part of a pull request needs one.", 0)
    end
    local results = async.all({
      function()
        return { from_api(s) }
      end,
      viewed_states,
    })
    if not results[1][1] then
      error(results[1][2], 0)
    end
    files, contents, base, tip = unpack(results[1][2])
    merge_base = base
    for _, node in ipairs(results[2][1] and results[2][2] or {}) do
      viewed[node.path] = node.viewerViewedState
    end
  else
    root = clone.root
    local fetch_err = ""
    fetched = true
    -- Skip the network when both ends are already here.
    if not (git.has_commit(root, head) and pr.baseRefOid and git.has_commit(root, pr.baseRefOid)) then
      fetched, fetch_err = git.fetch_pr(root, clone.remote, s.number, pr.baseRefName)
    end
    if not git.has_commit(root, head) then
      error(("Could not fetch pull request #%d into %s: %s"):format(s.number, root,
        fetch_err ~= "" and fetch_err or "the head commit is missing after fetching"), 0)
    end
    local base_tip = pr.baseRefOid
    if not base_tip or not git.has_commit(root, base_tip) then
      base_tip = clone.remote .. "/" .. pr.baseRefName
    end
    merge_base = git.merge_base(root, base_tip, head)
    if not merge_base or merge_base == "" then
      error("Could not find where this branch left " .. (pr.baseRefName or "its base") .. ".", 0)
    end
    base, tip = merge_base, head
    if range then
      base, tip = range.base, range.head
    end

    files = git.changed_files(root, base, tip)
    local specs, paths = {}, {}
    for _, f in ipairs(files) do
      paths[#paths + 1] = f.path
      if not f.binary then
        if f.status ~= "A" then
          specs[#specs + 1] = base .. ":" .. (f.old_path or f.path)
        end
        if f.status ~= "D" then
          specs[#specs + 1] = tip .. ":" .. f.path
        end
      end
    end
    local results = async.all({
      function()
        return git.contents(root, specs)
      end,
      function()
        return git.attrs(root, tip, paths)
      end,
      viewed_states,
      function()
        return git.behind_count(root, base_tip, head)
      end,
    })
    if not results[1][1] then
      error(results[1][2], 0)
    end
    contents = results[1][2]
    attrs = results[2][1] and results[2][2] or {}
    for _, node in ipairs(results[3][1] and results[3][2] or {}) do
      viewed[node.path] = node.viewerViewedState
    end
    behind = results[4][1] and results[4][2] or nil
  end

  local previous = {}
  for _, f in ipairs(s.files or {}) do
    previous[f.path] = f
  end

  for _, f in ipairs(files) do
    f.base_text = f.status ~= "A" and contents[base .. ":" .. (f.old_path or f.path)] or nil
    f.head_text = f.status ~= "D" and contents[tip .. ":" .. f.path] or nil
    if is_binary(f.base_text) or is_binary(f.head_text) then
      f.binary = true
    end
    if (f.base_text and #f.base_text > MAX_BYTES) or (f.head_text and #f.head_text > MAX_BYTES) then
      f.too_large = true
    end
    f.category = classify.category(f.path, attrs[f.path])
    f.lang = highlight.lang_for(f.path, f.head_text or f.base_text)
    f.viewed = viewed[f.path] == "VIEWED"
    f.changed_since_viewed = viewed[f.path] == "DISMISSED"
    f.context = config.options.context
    f.open_gaps = {}
    f.expanded = {}
    f.collapsed = starts_collapsed(f)
    f.preview = f.category == "test" and config.options.tests.preview
    local old = previous[f.path]
    if old and not range then
      -- Keep what the reader had open across a refresh.
      f.collapsed = old.viewed == f.viewed and old.collapsed or f.collapsed
      f.context, f.open_gaps, f.expanded, f.preview = old.context, old.open_gaps, old.expanded, old.preview
    end
  end

  -- Reading order: code first, then tests, docs, generated; alphabetical inside.
  local order = { code = 1, test = 2, docs = 3, generated = 4 }
  table.sort(files, function(x, y)
    if order[x.category] ~= order[y.category] then
      return order[x.category] < order[y.category]
    end
    return x.path < y.path
  end)

  s.files = files
  s.diff = {
    root = root,
    remote = clone and clone.remote,
    base = base,
    head = tip,
    pr_head = head,
    merge_base = merge_base,
    range = range,
    behind = behind,
    fetched = fetched,
  }
  s.stale = false

  local ok, tests = pcall(require, "nvim-review.tests.summary")
  if ok then
    for _, f in ipairs(files) do
      if f.category == "test" and not f.binary and not f.too_large then
        M.ensure(f)
        local good, err = pcall(tests.attach, s, f)
        if not good then
          f.tests_error = err
        end
      end
    end
  end
end

--- Make sure the PR's worktree exists; sets s.worktree. Async.
function M.worktree_async(s)
  if not s.diff then
    error("The pull request's changes are still loading.", 0)
  end
  if not s.diff.root then
    error(NO_CLONE:format(s.owner, s.name, table.concat(config.options.clone_roots, ", "))
      .. " Opening real files needs one: clone the repository there, or add its parent directory to `clone_roots`.", 0)
  end
  if s.worktree and s.worktree_head == s.diff.pr_head and vim.fn.isdirectory(s.worktree) == 1 then
    return s.worktree
  end
  local path, err = git.worktree(s.diff.root, s:slug(), s.diff.pr_head)
  if not path then
    error("Could not create the worktree for this pull request: " .. (err or "unknown error"), 0)
  end
  s.worktree, s.worktree_head = path, s.diff.pr_head
  pcall(git.link_dependencies, s.diff.root, path, config.options.link_dependencies)
  if s:alive() and s.win and vim.api.nvim_win_is_valid(s.win) then
    -- Make the worktree the tab's directory so pickers and LSP roots resolve there.
    pcall(vim.api.nvim_win_call, s.win, function()
      require("nvim-review.git").guard_directory_changes()
      vim.cmd.tcd(vim.fn.fnameescape(path))
    end)
  end
  return path
end

--- Load the diff in the background and redraw when it is ready.
function M.load(s, range)
  if s.diff_loading then
    return
  end
  s.diff_loading = true
  s.diff_error = nil
  s:redraw()
  async.run(function()
    -- The overview carries the commit ids the diff needs.
    local waited = 0
    while not s.loaded and not s.error and waited < 30000 do
      async.sleep(50)
      waited = waited + 50
    end
    if not s.loaded then
      error(s.error or "Timed out waiting for the pull request to load.", 0)
    end
    M.load_async(s, range)
    s.diff_loading = false
    s:redraw()
    if not range and s.diff.root then
      local ok, err = pcall(M.worktree_async, s)
      if not ok then
        s.worktree_error = err
      end
      s:redraw()
    end
  end, function(err)
    s.diff_loading = false
    s.diff_error = err
    s:redraw()
  end)
end

return M
