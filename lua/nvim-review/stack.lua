-- Stacked pull requests: a pull request whose base branch is another open
-- pull request's head branch sits on top of it. The chain is read from
-- GitHub's branch data, so it works however the stack was made.
local M = {}

local MAX_DEPTH = 30

--- Find the stack around `current`.
--- `lookup(base, head)` returns
---   { default = "main", parents = { pr… }, children = { pr… } }
--- where parents are open pull requests whose head branch is `base` and
--- children are open pull requests whose base branch is `head`. Either name
--- may be nil to skip that half.
---
--- Returns nil when the pull request stands alone, else
---   { base = "main", items = { pr… }, index = n, forks = { pr… } }
--- with items ordered from the first to merge to the last, `index` pointing at
--- `current`, and `forks` holding the pull requests that sit side by side on
--- the last item when the stack branches there.
function M.resolve(current, lookup)
  local seen = { [current.number] = true }
  local below, above, forks = {}, {}, {}

  local function fresh(nodes, same_repo_only)
    local out = {}
    for _, pr in ipairs(nodes or {}) do
      if not seen[pr.number] and not (same_repo_only and pr.isCrossRepository) then
        out[#out + 1] = pr
      end
    end
    table.sort(out, function(a, b)
      return a.number < b.number
    end)
    return out
  end

  -- A branch in a fork cannot be the base of a pull request here.
  local first = lookup(current.baseRefName, not current.isCrossRepository and current.headRefName or nil)
  local default = first.default

  -- Down to the base.
  local reply, cursor = first, current
  for _ = 1, MAX_DEPTH do
    if cursor.baseRefName == default then
      break
    end
    local parent = fresh(reply.parents, true)[1]
    if not parent then
      break
    end
    seen[parent.number] = true
    table.insert(below, 1, parent)
    cursor = parent
    reply = lookup(cursor.baseRefName, nil)
  end

  -- Up to the tip, stopping where the stack branches.
  reply = first
  for _ = 1, MAX_DEPTH do
    local children = fresh(reply.children)
    if #children == 0 then
      break
    elseif #children > 1 then
      forks = children
      break
    end
    local child = children[1]
    seen[child.number] = true
    above[#above + 1] = child
    if child.isCrossRepository then
      break
    end
    reply = lookup(nil, child.headRefName)
  end

  if #below == 0 and #above == 0 and #forks == 0 then
    return nil
  end
  local items = {}
  vim.list_extend(items, below)
  items[#items + 1] = current
  vim.list_extend(items, above)
  return {
    base = (below[1] or current).baseRefName,
    items = items,
    index = #below + 1,
    forks = forks,
  }
end

--- The pull request `current` sits on, if any.
function M.below(stack)
  return stack and stack.items[stack.index - 1] or nil
end

--- Pull requests one step away: dir -1 toward the base, +1 away from it.
---@return table[]
function M.neighbours(stack, dir)
  if not stack then
    return {}
  end
  local item = stack.items[stack.index + dir]
  if item then
    return { item }
  end
  if dir > 0 and stack.index == #stack.items then
    return stack.forks
  end
  return {}
end

--- Load the stack for a session from GitHub. Call inside a coroutine.
function M.load(s)
  local gh = require("nvim-review.gh.client")
  local queries = require("nvim-review.gh.queries")
  local function lookup(base, head)
    -- An empty branch name matches nothing, which keeps this to one query shape.
    local data = gh.graphql(queries.stack, {
      owner = s.owner,
      name = s.name,
      base = base or "",
      head = head or "",
      with_parents = base ~= nil,
      with_children = head ~= nil,
    })
    local repo = data.repository or {}
    return {
      default = repo.defaultBranchRef and repo.defaultBranchRef.name,
      parents = repo.parents and repo.parents.nodes,
      children = repo.children and repo.children.nodes,
    }
  end
  return M.resolve(s.pr, lookup)
end

return M
