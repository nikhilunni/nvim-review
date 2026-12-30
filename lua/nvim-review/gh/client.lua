-- Talks to GitHub through the `gh` CLI, which owns authentication.
local async = require("nvim-review.async")
local config = require("nvim-review.config")

local M = {}

-- Tests replace this to serve recorded responses.
---@type fun(cmd: string[], opts: table): table
M.runner = function(cmd, opts)
  return async.system(cmd, opts)
end

local function host_args()
  local host = config.options.github_host
  if host and host ~= "github.com" then
    return { "--hostname", host }
  end
  return {}
end

local function decode(text)
  local ok, value = pcall(vim.json.decode, text, { luanil = { object = true, array = true } })
  if ok then
    return value
  end
  return nil
end

local function explain(result)
  local msg = vim.trim(result.stderr or "")
  if result.code == 127 or msg:find("ENOENT") then
    return "the GitHub CLI `gh` was not found. Install it from https://cli.github.com and run `gh auth login`."
  end
  if msg:find("gh auth login") or msg:find("not logged in") or msg:find("authentication") then
    return "`gh` is not logged in. Run `gh auth login` in a terminal, then try again."
  end
  return msg ~= "" and msg or ("gh exited with code " .. tostring(result.code))
end

--- Run a GraphQL document. Returns `data`; raises on failure.
---@param query string
---@param variables? table
---@param opts? { partial?: boolean }  partial: return data even when errors came with it
function M.graphql(query, variables, opts)
  local body = vim.json.encode({
    query = query,
    variables = (variables and next(variables)) and variables or vim.empty_dict(),
  })
  local cmd = vim.list_extend({ "gh", "api", "graphql" }, host_args())
  vim.list_extend(cmd, { "--input", "-" })
  local result = M.runner(cmd, { stdin = body })
  local decoded = decode(result.stdout or "")
  if decoded and decoded.errors and #decoded.errors > 0 then
    if decoded.data and opts and opts.partial then
      return decoded.data, decoded.errors
    end
    local messages = {}
    for _, e in ipairs(decoded.errors) do
      messages[#messages + 1] = e.message
    end
    error(table.concat(messages, "; "), 0)
  end
  if result.code ~= 0 or not decoded then
    error(explain(result), 0)
  end
  return decoded.data
end

--- Call a REST endpoint. Returns the decoded body; raises on failure.
---@param method string
---@param path string  e.g. "repos/o/r/pulls/1/files"
---@param body? table
---@param extra? string[]  extra gh arguments
function M.rest(method, path, body, extra)
  local cmd = vim.list_extend({ "gh", "api", "-X", method }, host_args())
  vim.list_extend(cmd, extra or {})
  local opts = {}
  if body then
    vim.list_extend(cmd, { "--input", "-" })
    opts.stdin = vim.json.encode(body)
  end
  cmd[#cmd + 1] = path
  local result = M.runner(cmd, opts)
  if result.code ~= 0 then
    local decoded = decode(result.stdout or "")
    error(decoded and decoded.message or explain(result), 0)
  end
  if (result.stdout or "") == "" then
    return nil
  end
  return decode(result.stdout)
end

--- Follow one connection to its end.
--- `pick(data)` returns the connection table ({ nodes, pageInfo }).
--- The query must accept `$after: String`.
function M.paginate(query, variables, pick, max_pages)
  local nodes, after = {}, nil
  local first_data
  for _ = 1, max_pages or 30 do
    local vars = vim.tbl_extend("force", variables or {}, { after = after })
    local data = M.graphql(query, vars)
    first_data = first_data or data
    local conn = pick(data)
    if not conn then
      break
    end
    vim.list_extend(nodes, conn.nodes or {})
    if not (conn.pageInfo and conn.pageInfo.hasNextPage) then
      break
    end
    after = conn.pageInfo.endCursor
  end
  return nodes, first_data
end

local viewer
--- The logged-in user: { login, id, avatarUrl }.
function M.viewer()
  if not viewer then
    viewer = M.graphql("query{viewer{login id avatarUrl(size:64)}}").viewer
  end
  return viewer
end

function M.reset()
  viewer = nil
end

return M
