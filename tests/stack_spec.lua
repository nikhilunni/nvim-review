local stack = require("nvim-review.stack")
local model = require("nvim-review.model")

--- A fake repository: open pull requests looked up by branch, as GitHub does.
local function repo(prs)
  local calls = 0
  return function(base, head)
    calls = calls + 1
    local reply = { default = "main", parents = {}, children = {} }
    for _, pr in ipairs(prs) do
      if base and pr.headRefName == base then
        reply.parents[#reply.parents + 1] = pr
      end
      if head and pr.baseRefName == head then
        reply.children[#reply.children + 1] = pr
      end
    end
    return reply
  end, function()
    return calls
  end
end

local function pr(number, base, head, extra)
  return vim.tbl_extend("force", { number = number, baseRefName = base, headRefName = head, title = "pr " .. number }, extra or {})
end

local function numbers(list)
  return vim.tbl_map(function(p)
    return p.number
  end, list)
end

describe("stacked pull requests", function()
  local a, b, c, d = pr(1, "main", "a"), pr(2, "a", "b"), pr(3, "b", "c"), pr(4, "c", "d")

  it("finds the whole chain from the middle, in merge order", function()
    local found = stack.resolve(c, (repo({ a, b, c, d })))
    eq({ 1, 2, 3, 4 }, numbers(found.items))
    eq(3, found.index)
    eq("main", found.base)
    eq(2, stack.below(found).number)
    eq({ 4 }, numbers(stack.neighbours(found, 1)))
    eq({ 2 }, numbers(stack.neighbours(found, -1)))
  end)

  it("finds it from either end", function()
    local bottom = stack.resolve(a, (repo({ a, b, c, d })))
    eq({ 1, 2, 3, 4 }, numbers(bottom.items))
    eq(1, bottom.index)
    eq(nil, stack.below(bottom))
    eq({}, stack.neighbours(bottom, -1))
    local top = stack.resolve(d, (repo({ a, b, c, d })))
    eq(4, top.index)
    eq({}, stack.neighbours(top, 1))
  end)

  it("returns nothing for a pull request that stands alone", function()
    local lookup, calls = repo({ a, pr(9, "main", "other") })
    eq(nil, stack.resolve(pr(9, "main", "other"), lookup))
    eq(1, calls(), "one lookup is enough to know")
    eq({}, stack.neighbours(nil, 1))
  end)

  it("does not treat the default branch as a pull request to sit on", function()
    -- Someone opened a pull request from main into a release branch.
    local release = pr(7, "release", "main")
    local found = stack.resolve(a, (repo({ a, release })))
    eq(nil, found)
  end)

  it("stops where the stack branches and offers both sides", function()
    local left, right = pr(5, "b", "left"), pr(6, "b", "right")
    local found = stack.resolve(a, (repo({ a, b, left, right, pr(8, "left", "deeper") })))
    eq({ 1, 2 }, numbers(found.items))
    eq({ 5, 6 }, numbers(found.forks))
    local from_tip = stack.resolve(b, (repo({ a, b, left, right })))
    eq({ 5, 6 }, numbers(stack.neighbours(from_tip, 1)))
  end)

  it("ignores a fork's branch that happens to share a name", function()
    -- A pull request from a fork whose branch is also called "a" is not a's parent.
    local outsider = pr(11, "main", "a", { isCrossRepository = true })
    local found = stack.resolve(b, (repo({ outsider, b })))
    eq(nil, found)
    -- And nothing in this repository can be stacked on a fork's branch.
    local from_fork = pr(12, "main", "b", { isCrossRepository = true })
    eq(nil, stack.resolve(from_fork, (repo({ from_fork, c }))))
  end)

  it("survives branches that point at each other", function()
    local x, y = pr(20, "y", "x"), pr(21, "x", "y")
    local found = stack.resolve(x, (repo({ x, y })))
    eq({ 21, 20 }, numbers(found.items))
  end)

  it("names the pull request in the way of a merge", function()
    local text = model.merge_summary({ state = "OPEN", mergeStateStatus = "CLEAN" }, {}, b)
    eq("Blocked: #2 below it has to merge first", text)
    eq("Ready to merge", (model.merge_summary({ state = "OPEN", mergeStateStatus = "CLEAN" }, {}, nil)))
  end)
end)
