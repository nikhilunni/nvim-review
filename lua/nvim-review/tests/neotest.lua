-- Runs changed tests through Neotest and keeps their results for the diff.
local util = require("nvim-review.util")

local M = {}

local registered_client

--- Optional: register this as a Neotest consumer for a supported hook-up:
---   require("neotest").setup({ consumers = { review = require("nvim-review.tests.neotest").consumer } })
--- Without it the plugin borrows the client that Neotest's own `run` module holds.
function M.consumer(client)
  registered_client = client
  return {}
end

local function find_client()
  if registered_client then
    return registered_client
  end
  local ok, neotest = pcall(require, "neotest")
  if not ok then
    return nil, "Running tests needs the Neotest plugin (https://github.com/nvim-neotest/neotest)."
  end
  local run = neotest.run
  if not run or type(run.get_tree_from_args) ~= "function" then
    return nil, "Neotest is installed but not set up yet (call require('neotest').setup)."
  end
  for i = 1, 30 do
    local name, value = debug.getupvalue(run.get_tree_from_args, i)
    if not name then
      break
    end
    if name == "client" and value then
      registered_client = value
      return value
    end
  end
  return nil, "Could not reach Neotest's test runner. Add this to your Neotest setup: "
    .. "consumers = { review = require('nvim-review.tests.neotest').consumer }"
end

local function run_key(file, case)
  return file.path .. "\n" .. case.id
end

--- Result of the last run of a test case: "passed" | "failed" | "skipped" | "running" | nil.
function M.status(s, file, case)
  local run = s.test_runs and s.test_runs[run_key(file, case)]
  return run and run.status
end

--- The directory tests run in: the user's own checkout when it sits on the
--- pull request's head (dependencies are installed there), else the worktree.
local function project_dir(s)
  local head = vim.system({ "git", "-C", s.diff.root, "rev-parse", "HEAD" }, { text = true }):wait()
  if head.code == 0 and vim.trim(head.stdout) == s.diff.pr_head then
    return s.diff.root
  end
  return s.worktree
end

local function runnable(file)
  local out = {}
  for _, case in ipairs(file.tests and file.tests.cases or {}) do
    if not case.other and case.status ~= "removed" and case.head_range then
      out[#out + 1] = case
    end
  end
  return out
end

--- Neotest activates adapters for the directory it was started in. In a
--- repository made of several projects, a test file's own adapter (say, a
--- JavaScript runner under web/) is then never asked. This asks it directly.
--- It leans on Neotest internals, so every step is allowed to fail quietly.
local function adapter_for(client, path)
  local ok, id = pcall(function()
    local adapter = client._adapter_group:adapter_matching_path(path)
    if not adapter then
      return nil
    end
    local root = adapter.root(vim.fs.dirname(path)) or vim.uv.cwd()
    local adapter_id = ("%s:%s"):format(adapter.name, root)
    if not client._adapters[adapter_id] then
      client._adapters[adapter_id] = adapter
    end
    client:_update_positions(path, { adapter = adapter_id })
    return adapter_id
  end)
  return ok and id or nil
end

--- Run one file's cases. `only` limits the run to a single case; otherwise the
--- whole file runs once and each changed case picks up its result.
local function run_file(s, client, nio, dir, file, only)
  local path = dir .. "/" .. file.path
  local cases = only and { only } or runnable(file)
  if #cases == 0 then
    return
  end
  s.test_runs = s.test_runs or {}
  for _, case in ipairs(cases) do
    s.test_runs[run_key(file, case)] = { status = "running" }
  end
  nio.scheduler()
  s:redraw()

  local function fail(message)
    for _, case in ipairs(cases) do
      s.test_runs[run_key(file, case)] = nil
    end
    nio.scheduler()
    s:redraw()
    util.warn(message)
  end

  -- Each case's own position, found from a line inside it.
  local positions, adapter_id = {}, nil
  local function locate(args)
    for _, case in ipairs(cases) do
      local row = math.min(case.head_range[1], case.head_range[2]) -- 0-based line just inside the test
      local ok, tree, adapter = pcall(client.get_nearest, client, path, row, args)
      if ok and tree and tree:data().type ~= "dir" then
        positions[case] = tree
        adapter_id = adapter_id or adapter
      end
    end
  end
  locate({})
  if not adapter_id then
    local direct = adapter_for(client, path)
    if direct then
      locate({ adapter = direct })
      adapter_id = adapter_id or (next(positions) and direct or nil)
    end
  end
  if not adapter_id then
    return fail(("Neotest found no tests in %s. It needs an adapter for this language, and %s must be a project that adapter recognises."):format(
      vim.fs.basename(file.path), dir))
  end

  local target
  if only then
    target = positions[only]
  else
    local ok, tree = pcall(client.get_position, client, path, { adapter = adapter_id })
    target = ok and tree or nil
  end
  if not target then
    return fail("Neotest could not find " .. (only and "that test." or "that file."))
  end

  local ok, err = pcall(client.run_tree, client, target, { adapter = adapter_id })
  if not ok then
    return fail("The test run failed to start: " .. tostring(err))
  end
  local results = client:get_results(adapter_id) or {}
  local ran = 0
  for _, case in ipairs(cases) do
    local tree = positions[case]
    local id = tree and tree:data().id
    local result = id and results[id]
    local status = result and result.status or "skipped"
    ran = ran + (status ~= "skipped" and 1 or 0)
    s.test_runs[run_key(file, case)] = { status = status, id = id, adapter = adapter_id }
  end
  nio.scheduler()
  s:redraw()
  if ran == 0 then
    util.warn(("The runner reported nothing but skips for %s. That usually means it could not start in %s (missing dependencies or build output). gO on a test shows its output."):format(
      vim.fs.basename(file.path), dir))
  end
end

--- Entry point for the diff's test keys.
---@param scope "case"|"file"|"all"|"output"
---@param data table|nil  the row under the cursor
function M.run(s, scope, data)
  if scope == "output" then
    local case = data and data.kind == "test" and data.case
    local run = case and s.test_runs and s.test_runs[run_key(data.file, case)]
    if not run or not run.id then
      util.notify("No test output yet for this row. Press t to run the test.")
      return
    end
    require("neotest").output.open({ position_id = run.id, adapter = run.adapter, enter = true })
    return
  end

  local client, err = find_client()
  if not client then
    util.warn(err)
    return
  end
  if not s.diff or not s.diff.root then
    util.notify("Running tests needs a local clone of the repository.")
    return
  end
  if not s.worktree then
    util.notify("The pull request's worktree is not ready yet.")
    return
  end

  local jobs = {}
  if scope == "case" then
    if not (data and data.kind == "test") or data.case.other or data.case.status == "removed" then
      util.notify("Put the cursor on an added or changed test row first.")
      return
    end
    jobs[1] = { data.file, data.case }
  elseif scope == "file" then
    if not (data and data.file and data.file.tests) then
      util.notify("Put the cursor inside a test file first.")
      return
    end
    jobs[1] = { data.file }
  else
    for _, file in ipairs(s.files or {}) do
      if file.tests and #runnable(file) > 0 then
        jobs[#jobs + 1] = { file }
      end
    end
  end
  if #jobs == 0 then
    util.notify("No added or changed tests to run.")
    return
  end

  local nio = require("nio")
  local dir = project_dir(s)
  if dir == s.worktree and not s.told_about_worktree then
    s.told_about_worktree = true
    util.notify("Running in the pull request's worktree. It has no installed dependencies or build output, so the first run can be slow or fail for that reason.")
  end
  nio.run(function()
    for _, job in ipairs(jobs) do
      run_file(s, client, nio, dir, job[1], job[2])
    end
  end, function(success, run_err)
    if not success then
      util.err("Test run failed: " .. tostring(run_err))
    end
  end)
end

return M
