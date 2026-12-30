local config = require("nvim-review.config")
local inbox = require("nvim-review.ui.inbox")
local notify = require("nvim-review.notify")

local function pr(id, n, extra)
  return vim.tbl_extend("force", { id = id, number = n, title = "pr " .. n, headRefOid = "h1", author = { login = "ann" } }, extra or {})
end

--- The summary taken before a check, written out by hand.
local function before(t)
  return vim.tbl_extend("force", { viewer = "me", rows = {}, waiting = {}, mine = {}, reviewed = {} }, t)
end

local function kinds(events)
  return vim.tbl_map(function(e) return e.kind .. " #" .. e.pr.number end, events)
end

describe("inbox news", function()
  it("announces a new review request once, however many lists hold it", function()
    local snap = { viewer = "me", prs = { A = pr("A", 1), B = pr("B", 2) },
      order = { direct = { "A", "B" }, team = { "A", "B" }, reviewed = {}, mine = {} } }
    local events = inbox.changes(before({ rows = { A = { head = "h1" } }, waiting = { A = true } }), snap)
    eq({ "review_requested #2" }, kinds(events))
  end)

  it("announces new commits on a pull request you reviewed", function()
    local reviewed = pr("A", 1, { headRefOid = "h2", viewerLatestReview = { commit = { oid = "h1" } } })
    local snap = { viewer = "me", prs = { A = reviewed }, order = { direct = {}, team = {}, reviewed = { "A" }, mine = {} } }
    eq({ "new_commits #1" }, kinds(inbox.changes(before({ rows = { A = { head = "h1" } }, reviewed = { A = true } }), snap)))
    -- Same head as before: nothing new.
    eq({}, inbox.changes(before({ rows = { A = { head = "h2" } }, reviewed = { A = true } }), snap))
    -- You reviewed the new head yourself in the meantime.
    reviewed.viewerLatestReview.commit.oid = "h2"
    eq({}, inbox.changes(before({ rows = { A = { head = "h1" } }, reviewed = { A = true } }), snap))
  end)

  it("says so once when a re-review is also requested", function()
    local again = pr("A", 1, { headRefOid = "h2", viewerLatestReview = { commit = { oid = "h1" } } })
    local snap = { viewer = "me", prs = { A = again }, order = { direct = { "A" }, team = {}, reviewed = { "A" }, mine = {} } }
    eq({ "review_requested #1" }, kinds(inbox.changes(before({ rows = { A = { head = "h1" } }, reviewed = { A = true } }), snap)))
  end)

  it("announces verdicts and failing checks on your own pull requests", function()
    local failing = { nodes = { { commit = { statusCheckRollup = { state = "FAILURE" } } } } }
    local snap = { viewer = "me", order = { direct = {}, team = {}, reviewed = {}, mine = { "A", "B", "C", "D" } }, prs = {
      A = pr("A", 1, { reviewDecision = "APPROVED" }),
      B = pr("B", 2, { reviewDecision = "CHANGES_REQUESTED" }),
      C = pr("C", 3, { commits = failing }),
      D = pr("D", 4, { reviewDecision = "APPROVED", commits = failing }),
    } }
    local was = before({ mine = { A = true, B = true, C = true, D = true }, rows = {
      A = { head = "h1", decision = "none" }, B = { head = "h1", decision = "none" },
      C = { head = "h1", decision = "none", checks = "PENDING" },
      D = { head = "h1", decision = "approved", checks = "FAILURE" },
    } })
    eq({ "approved #1", "changes_requested #2", "checks_failed #3" }, kinds(inbox.changes(was, snap)))
  end)

  it("says nothing on a first load or for another account", function()
    local snap = { viewer = "me", prs = { A = pr("A", 1) }, order = { direct = { "A" }, team = {}, reviewed = {}, mine = {} } }
    eq({}, inbox.changes(nil, snap))
    eq({}, inbox.changes(before({ viewer = "someone-else" }), snap))
  end)
end)

describe("notifications", function()
  it("names one pull request and counts several", function()
    local events = {
      { kind = "approved", pr = pr("A", 1) },
      { kind = "review_requested", pr = pr("B", 2) },
      { kind = "review_requested", pr = pr("C", 3) },
    }
    eq({ "2 new review requests", "Approved: #1 pr 1" }, notify.describe(events))
    eq({ "Review requested: #2 pr 2 (ann)" }, notify.describe({ events[2] }))
  end)

  it("announces a thing once, across Neovims, and respects what is switched off", function()
    local old = vim.env.XDG_STATE_HOME
    vim.env.XDG_STATE_HOME = vim.fn.tempname()
    config.options.notify = { on = { approved = false } }
    local events = {
      { kind = "review_requested", key = "review_requested:A:h1", pr = pr("A", 1) },
      { kind = "approved", key = "approved:B:h1", pr = pr("B", 2) },
    }
    eq(1, #notify.fresh(events))
    eq(0, #notify.fresh(events), "already announced: the record is on disk")
    config.options.notify = nil
    vim.env.XDG_STATE_HOME = old
  end)

  it("builds the terminal status report", function()
    eq("\027]7501;state=idle:app=nvim-review\027\\", notify.status_sequence("idle"))
    eq("\027]7501;state=blocked:app=nvim-review:kind=question:title=UmV2aWV3cw==:msg=" .. vim.base64.encode("Review requested: #2 pr 2") .. "\027\\",
      notify.status_sequence("blocked", "Review requested: #2 pr 2"))
  end)
end)
