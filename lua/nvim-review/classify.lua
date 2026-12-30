-- Sorts changed files into code, test, generated and docs.
local config = require("nvim-review.config")

local M = {}

local test_names = {
  "_test%.go$", "_test%.py$", "^test_[^/]*%.py$", "%.test%.[cm]?[jt]sx?$", "%.spec%.[cm]?[jt]sx?$",
  "Tests?%.kt$", "Tests?%.java$", "Spec%.kt$", "Spec%.scala$", "Spec%.groovy$", "Tests?%.scala$",
  "_spec%.rb$", "_test%.rb$", "_spec%.lua$", "_test%.lua$", "_test%.exs$", "Tests?%.swift$",
  "Tests?%.cs$", "_test%.cc$", "_test%.cpp$", "_test%.rs$", "_test%.zig$", "_test%.dart$",
  "IT%.kt$", "IT%.java$",
}
local test_dirs = {
  ["test"] = true, ["tests"] = true, ["__tests__"] = true, ["spec"] = true, ["specs"] = true,
  ["integrationTest"] = true, ["integration-test"] = true, ["testFixtures"] = true, ["e2e"] = true,
  ["androidTest"] = true, ["testdata"] = true, ["__mocks__"] = true,
}
local generated_names = {
  "^package%-lock%.json$", "^yarn%.lock$", "^pnpm%-lock%.yaml$", "^Cargo%.lock$", "^go%.sum$",
  "^Gemfile%.lock$", "^poetry%.lock$", "^uv%.lock$", "^composer%.lock$", "^flake%.lock$",
  "^gradle%.lockfile$", "^bun%.lockb?$", "^lazy%-lock%.json$", "%.lock$", "%.lock%.json$",
  "%.pb%.go$", "_pb2%.py$", "_pb2_grpc%.py$", "%.pb%.cc$", "%.pb%.h$", "%.g%.dart$",
  "%.generated%.[%w]+$", "%.gen%.[%w]+$", "_generated%.[%w]+$", "%.min%.js$", "%.min%.css$",
  "%.snap$", "%.map$",
}
local generated_dirs = {
  ["vendor"] = true, ["node_modules"] = true, ["dist"] = true, ["generated"] = true,
  ["__generated__"] = true, ["__snapshots__"] = true,
}
local docs_names = { "%.mdx?$", "%.rst$", "%.adoc$", "^LICENSE", "^CHANGELOG", "^README" }
local docs_dirs = { ["docs"] = true, ["doc"] = true }

local globs = {}
local function matches_glob(patterns, path)
  for _, pattern in ipairs(patterns or {}) do
    globs[pattern] = globs[pattern] or vim.glob.to_lpeg(pattern)
    if globs[pattern]:match(path) then
      return true
    end
  end
  return false
end

local function any(patterns, name)
  for _, pattern in ipairs(patterns) do
    if name:find(pattern) then
      return true
    end
  end
  return false
end

local function in_dir(dirs, path)
  for segment in path:gmatch("([^/]+)/") do
    if dirs[segment] then
      return true
    end
  end
  return false
end

--- @param path string  repository-relative path
--- @param attrs? table<string, string>  git attributes for the path
--- @return "code"|"test"|"generated"|"docs"
function M.category(path, attrs)
  local opts = config.options
  local name = vim.fs.basename(path)
  attrs = attrs or {}
  if attrs["linguist-generated"] == "set" or attrs["linguist-generated"] == "true"
    or attrs["linguist-vendored"] == "set" or attrs["linguist-vendored"] == "true" then
    return "generated"
  end
  if attrs["linguist-documentation"] == "set" or attrs["linguist-documentation"] == "true" then
    return "docs"
  end
  if matches_glob(opts.generated, path) then
    return "generated"
  end
  if matches_glob(opts.tests.patterns, path) then
    return "test"
  end
  if attrs["linguist-generated"] ~= "unset" and attrs["linguist-generated"] ~= "false" then
    if any(generated_names, name) or in_dir(generated_dirs, path) then
      return "generated"
    end
  end
  if any(test_names, name) or in_dir(test_dirs, path) then
    return "test"
  end
  if any(docs_names, name) or in_dir(docs_dirs, path) then
    return "docs"
  end
  return "code"
end

--- Line counts for the files a reviewer has to read (code only).
--- @param files { path: string, additions: integer, deletions: integer }[]
--- @return integer additions, integer deletions, boolean differs  differs: some files were left out
function M.implementation_size(files)
  local adds, dels, differs = 0, 0, false
  for _, f in ipairs(files) do
    if M.category(f.path) == "code" then
      adds = adds + (f.additions or 0)
      dels = dels + (f.deletions or 0)
    else
      differs = true
    end
  end
  return adds, dels, differs
end

return M
