-- Minimal coroutine helpers so that process and network calls read top to bottom.
local M = {}

local steps = setmetatable({}, { __mode = "k" })

local function report(msg)
  vim.schedule(function()
    vim.notify("nvim-review: " .. tostring(msg), vim.log.levels.ERROR)
  end)
end

--- Write a failure and where it happened to the plugin's log.
local function record(co, msg)
  pcall(function()
    require("nvim-review.util").log("ERROR", debug.traceback(co, msg))
  end)
end

--- Run `fn` as a coroutine. Errors go to `on_err` (default: a notification).
---@param fn fun()
---@param on_err? fun(err: string)
function M.run(fn, on_err)
  local co = coroutine.create(fn)
  local function step(...)
    local ok, err = coroutine.resume(co, ...)
    if not ok then
      local msg = type(err) == "string" and err or vim.inspect(err)
      -- A Lua error (it names a file and line) is a bug: keep its traceback.
      if msg:find("%.lua:%d+:") then
        record(co, msg)
      end
      local handler = on_err or report
      handler(msg)
    end
  end
  steps[co] = step
  step()
end

--- Suspend until `start`'s callback fires, then return the callback's arguments.
---@param start fun(cb: fun(...))
function M.await(start)
  local co = coroutine.running()
  assert(co and steps[co], "await called outside async.run")
  local sync, early = true, nil
  start(function(...)
    local args = vim.F.pack_len(...)
    if sync then
      early = args
      return
    end
    vim.schedule(function()
      steps[co](vim.F.unpack_len(args))
    end)
  end)
  sync = false
  if early then
    return vim.F.unpack_len(early)
  end
  return coroutine.yield()
end

--- Run a process; returns the vim.system result object.
---@param cmd string[]
---@param opts? table
function M.system(cmd, opts)
  opts = vim.tbl_extend("keep", opts or {}, { text = true })
  return M.await(function(cb)
    local ok, err = pcall(vim.system, cmd, opts, cb)
    if not ok then
      cb({ code = 127, stdout = "", stderr = tostring(err) })
    end
  end)
end

--- Run several async functions concurrently; returns their results in order.
--- Each result is `{ ok, value_or_error }`.
---@param fns (fun(): any)[]
function M.all(fns)
  if #fns == 0 then
    return {}
  end
  return M.await(function(cb)
    local results, left = {}, #fns
    for i, fn in ipairs(fns) do
      local function done(ok, value)
        results[i] = { ok, value }
        left = left - 1
        if left == 0 then
          cb(results)
        end
      end
      M.run(function()
        done(true, fn())
      end, function(err)
        done(false, err)
      end)
    end
  end)
end

--- Pause for `ms` milliseconds.
function M.sleep(ms)
  M.await(function(cb)
    vim.defer_fn(cb, ms)
  end)
end

--- True when called from inside async.run.
function M.inside()
  local co = coroutine.running()
  return co ~= nil and steps[co] ~= nil
end

return M
