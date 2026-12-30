local cache = require("nvim-review.cache")
local config = require("nvim-review.config")

describe("cache", function()
  it("keeps a value for the kind's lifetime and no longer", function()
    cache.clear()
    config.options.cache = { inbox = 120, stack = 300 }
    cache.put("inbox", "k", { 1 }, os.time() - 100)
    local value, age = cache.get("inbox", "k")
    eq({ 1 }, value)
    eq(true, age >= 100 and age < 105)
    cache.put("inbox", "old", { 2 }, os.time() - 121)
    eq(nil, (cache.get("inbox", "old")))
    eq({ 2 }, (cache.peek("inbox", "old")), "still there to show while reloading")
    cache.put("stack", "k", "s", os.time() - 121)
    eq("s", (cache.get("stack", "k")), "kinds have their own lifetimes")
  end)

  it("can be turned off per kind", function()
    cache.clear()
    config.options.cache = { inbox = 0, stack = 300 }
    cache.put("inbox", "k", { 1 })
    eq(nil, (cache.get("inbox", "k")))
    config.options.cache = { inbox = 120, stack = 300 }
  end)

  it("never expires what cannot change", function()
    cache.clear()
    cache.put("behind", "base/head", 3, os.time() - 10 * 24 * 3600)
    eq(3, (cache.get("behind", "base/head")))
  end)

  it("forgets by prefix", function()
    cache.clear()
    cache.put("stack", "github.com/acme/web#1|main|a", 1)
    cache.put("stack", "github.com/acme/web#2|a|b", 2)
    cache.put("stack", "github.com/acme/api#1|main|a", 3)
    cache.drop("stack", "github.com/acme/web#")
    eq(nil, (cache.get("stack", "github.com/acme/web#1|main|a")))
    eq(3, (cache.get("stack", "github.com/acme/api#1|main|a")))
  end)

  it("round-trips through disk and checks the key", function()
    local old = vim.env.XDG_CACHE_HOME
    vim.env.XDG_CACHE_HOME = vim.fn.tempname()
    cache.save("inbox", "host\nquery\n50", { { number = 7, title = "t" } })
    local value, age = cache.load("inbox", "host\nquery\n50")
    eq(7, value[1].number)
    eq(true, age < 5)
    eq(nil, (cache.load("inbox", "host\nother\n50")))
    vim.env.XDG_CACHE_HOME = old
  end)
end)

describe("inbox after a review", function()
  local inbox = require("nvim-review.ui.inbox")
  it("moves the pull request without asking GitHub", function()
    cache.clear()
    config.options.cache = { inbox = 120, stack = 300 }
    local host = "github.com\n"
    local base = "is:pr is:open archived:false"
    local function pr(n, login)
      return { number = n, headRefOid = "h" .. n, author = { login = login }, repository = { nameWithOwner = "acme/web" } }
    end
    local direct, team, reviewed = { pr(1, "a"), pr(2, "b") }, { pr(1, "a"), pr(3, "c") }, { pr(9, "z") }
    cache.put("inbox", host .. base .. " user-review-requested:@me\n50", direct)
    cache.put("inbox", host .. base .. " review-requested:@me\n50", team)
    cache.put("inbox", host .. base .. " reviewed-by:@me -author:@me\n50", reviewed)
    inbox.state.repo, inbox.state.home, inbox.state.data = nil, nil, nil
    inbox.note_review(pr(1, "a"), "APPROVE", { login = "me" })
    eq({ 2 }, vim.tbl_map(function(p) return p.number end, direct))
    eq({ 3 }, vim.tbl_map(function(p) return p.number end, team))
    eq({ 1, 9 }, vim.tbl_map(function(p) return p.number end, reviewed))
    eq("APPROVED", reviewed[1].viewerLatestReview.state)
    eq("h1", reviewed[1].viewerLatestReview.commit.oid, "so it is not offered for re-review")
  end)
end)
