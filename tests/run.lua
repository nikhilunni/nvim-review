-- Runs every spec in tests/ with plain Lua assertions. No test framework needed:
--   nvim --headless -u NONE -l tests/run.lua
local root = vim.fs.dirname(vim.fs.dirname(vim.fs.normalize(debug.getinfo(1, "S").source:sub(2))))
vim.opt.rtp:prepend(root)
-- Tree-sitter parsers, if a plugin manager has installed some.
for _, dir in ipairs(vim.fn.glob(vim.fn.stdpath("data") .. "/*/nvim-treesitter", true, true)) do
  vim.opt.rtp:append(dir)
end
for _, dir in ipairs(vim.fn.glob(vim.fn.stdpath("data") .. "/site", true, true)) do
  vim.opt.rtp:append(dir)
end

local passed, failed, skipped = 0, 0, 0
local current = ""

function _G.describe(name, fn)
  local outer = current
  current = (outer == "" and "" or (outer .. " › ")) .. name
  fn()
  current = outer
end

function _G.it(name, fn)
  local ok, err = xpcall(fn, debug.traceback)
  if ok then
    passed = passed + 1
  elseif type(err) == "string" and err:find("SKIP:", 1, true) then
    skipped = skipped + 1
    io.stdout:write(("skip  %s › %s (%s)\n"):format(current, name, err:match("SKIP:([^\n]*)")))
  else
    failed = failed + 1
    io.stdout:write(("FAIL  %s › %s\n%s\n"):format(current, name, err))
  end
end

function _G.skip(reason)
  error("SKIP:" .. reason, 0)
end

function _G.eq(expected, actual, message)
  if not vim.deep_equal(expected, actual) then
    error(("%s\nexpected: %s\nactual:   %s"):format(message or "values differ", vim.inspect(expected), vim.inspect(actual)), 2)
  end
end

function _G.ok(value, message)
  if not value then
    error(message or "expected a truthy value", 2)
  end
end

local specs = vim.fn.glob(root .. "/tests/*_spec.lua", true, true)
table.sort(specs)
for _, spec in ipairs(specs) do
  dofile(spec)
end
io.stdout:write(("\n%d passed, %d failed, %d skipped\n"):format(passed, failed, skipped))
os.exit(failed == 0 and 0 or 1)
