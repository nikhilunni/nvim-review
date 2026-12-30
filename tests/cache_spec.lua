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

  it("keeps the disk within its age and size limits", function()
    local old = vim.env.XDG_CACHE_HOME
    vim.env.XDG_CACHE_HOME = vim.fn.tempname()
    config.options.cache = { disk = true, days = 7, max_mb = 1 }
    local big = string.rep("x", 400 * 1024)
    for i = 1, 4 do
      cache.save("pr", "k" .. i, big)
      -- Make the order unambiguous: k1 is the oldest.
      local dir = vim.fn.stdpath("cache") .. "/nvim-review/responses"
      for name in vim.fs.dir(dir) do
        local stat = vim.uv.fs_stat(dir .. "/" .. name)
        vim.uv.fs_utime(dir .. "/" .. name, stat.atime.sec - 10, stat.mtime.sec - 10)
      end
    end
    cache.prune(true)
    eq(nil, (cache.load("pr", "k1")), "the oldest went first")
    eq(nil, (cache.load("pr", "k2")))
    eq(big, (cache.load("pr", "k4")))
    -- And age: a file last written eight days ago is deleted.
    local dir = vim.fn.stdpath("cache") .. "/nvim-review/responses"
    for name in vim.fs.dir(dir) do
      vim.uv.fs_utime(dir .. "/" .. name, os.time() - 8 * 86400, os.time() - 8 * 86400)
    end
    cache.prune(true)
    eq(nil, (cache.load("pr", "k4")))
    cache.save("pr", "gone", 1)
    cache.remove("pr", "gone")
    eq(nil, (cache.load("pr", "gone")))
    config.options.cache = nil
    vim.env.XDG_CACHE_HOME = old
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

describe("inbox sync", function()
  local async = require("nvim-review.async")
  local gh = require("nvim-review.gh.client")
  local inbox = require("nvim-review.ui.inbox")

  --- A pretend GitHub holding pull requests and the four lists.
  local function github(world)
    local calls = {}
    local original = gh.runner
    gh.runner = function(_, opts)
      local body = vim.json.decode(opts.stdin)
      local vars, out = body.variables, {}
      if body.query:find("viewer { login }", 1, true) then
        calls[#calls + 1] = { "check", #(vars.k1 or {}) }
        out.viewer = { login = world.viewer }
        for _, key in ipairs({ "direct", "team", "reviewed", "mine" }) do
          out[key] = { nodes = vim.tbl_map(function(id) return { id = id } end, world.lists[key] or {}) }
        end
        if vars.k1 then
          out.k1 = vim.tbl_map(function(id) return world.prs[id] or vim.NIL end, vars.k1)
        end
      else
        calls[#calls + 1] = { "rows", vars.ids }
        out.nodes = vim.tbl_map(function(id) return world.prs[id] or vim.NIL end, vars.ids)
      end
      return { code = 0, stdout = vim.json.encode({ data = out }), stderr = "" }
    end
    return calls, function() gh.runner = original end
  end

  local function run(fn)
    local done, result, err = false, nil, nil
    async.run(function() result = { fn() } done = true end, function(e) err, done = e, true end)
    vim.wait(5000, function() return done end)
    if err then error(err, 0) end
    return unpack(result)
  end

  local function pr(id, n, updated)
    return { id = id, number = n, title = "pr " .. n, updatedAt = updated, headRefOid = "h" .. n, state = "OPEN",
      repository = { nameWithOwner = "acme/web" }, author = { login = "a" } }
  end

  it("reads everything once, then only what changed", function()
    local world = { viewer = "me", prs = { A = pr("A", 1, "t1"), B = pr("B", 2, "t1"), C = pr("C", 3, "t1") },
      lists = { direct = { "A", "B" }, team = { "A", "B" }, mine = { "C" } } }
    local calls, restore = github(world)

    local snap, stats = run(function() return inbox.sync(false, nil) end)
    eq({ checked = 0, loaded = 3 }, stats)
    eq({ { "check", 0 }, { "rows", { "A", "B", "C" } } }, calls)
    eq({ "A", "B" }, snap.order.direct)
    eq("me", snap.viewer)

    -- Nothing happened: one request, no rows read.
    for i = #calls, 1, -1 do calls[i] = nil end
    for _, row in pairs(snap.prs) do row.fetched_at = os.time() end
    snap, stats = run(function() return inbox.sync(false, snap) end)
    eq({ checked = 3, loaded = 0 }, stats)
    eq({ { "check", 3 } }, calls)

    -- B got a push, A was merged and left every list, D is new, C only changed a cheap field.
    for i = #calls, 1, -1 do calls[i] = nil end
    for _, row in pairs(snap.prs) do row.fetched_at = os.time() end
    world.prs.B = pr("B", 2, "t2")
    world.prs.B.title = "pr 2, pushed"
    world.prs.D = pr("D", 4, "t1")
    world.prs.C.reviewDecision = "APPROVED"
    world.lists = { direct = { "B", "D" }, team = { "B", "D" }, mine = { "C" } }
    snap, stats = run(function() return inbox.sync(false, snap) end)
    eq({ { "check", 3 }, { "rows", { "B", "D" } } }, calls)
    eq({ "B", "D" }, snap.order.direct)
    eq(nil, snap.prs.A, "a pull request no list holds is dropped")
    eq("pr 2, pushed", snap.prs.B.title)
    eq("APPROVED", snap.prs.C.reviewDecision, "cheap fields are taken from the check itself")

    -- A row is read again in full once it is old, even if it looks unchanged.
    for i = #calls, 1, -1 do calls[i] = nil end
    for _, row in pairs(snap.prs) do row.fetched_at = os.time() end
    snap.prs.C.fetched_at = os.time() - 31 * 60
    snap = run(function() return inbox.sync(false, snap) end)
    eq({ { "check", 3 }, { "rows", { "C" } } }, calls)

    -- Another account: nothing held can be trusted.
    for i = #calls, 1, -1 do calls[i] = nil end
    world.viewer = "someone-else"
    snap, stats = run(function() return inbox.sync(false, snap) end)
    eq(3, stats.loaded)
    eq("someone-else", snap.viewer)

    -- R reads everything again.
    for i = #calls, 1, -1 do calls[i] = nil end
    snap, stats = run(function() return inbox.sync(false, snap, true) end)
    eq({ checked = 0, loaded = 3 }, stats)
    restore()
  end)

  it("moves a pull request you just reviewed without asking GitHub", function()
    cache.clear()
    config.options.cache = { inbox = 120, stack = 300, disk = false }
    local mine = pr("A", 1, "t1")
    local snap = { viewer = "me", at = os.time(), prs = { A = mine, B = pr("B", 2, "t1"), Z = pr("Z", 9, "t1") },
      order = { direct = { "A", "B" }, team = { "A" }, reviewed = { "Z" }, mine = {} } }
    cache.put("inbox", "github.com\n*\n50", snap)
    inbox.state.repo, inbox.state.data = nil, nil
    inbox.note_review(mine, "APPROVE", { login = "me" })
    eq({ "B" }, snap.order.direct)
    eq({}, snap.order.team)
    eq({ "A", "Z" }, snap.order.reviewed)
    eq("APPROVED", snap.prs.A.viewerLatestReview.state)
    eq("h1", snap.prs.A.viewerLatestReview.commit.oid, "so it is not offered for re-review")

    -- A check moments later still lists it as waiting on you; that is not believed yet.
    local world = { viewer = "me", prs = snap.prs, lists = { direct = { "A", "B" }, team = { "A" }, reviewed = { "Z" } } }
    local _, restore = github(world)
    for _, row in pairs(snap.prs) do row.fetched_at = os.time() end
    local after = run(function() return inbox.sync(false, snap) end)
    eq({ "B" }, after.order.direct)
    eq({ "A", "Z" }, after.order.reviewed)
    restore()
    config.options.cache = nil
  end)
end)
