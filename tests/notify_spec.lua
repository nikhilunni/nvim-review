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
    eq("\027]7501;state=clear:id=nvim-review\027\\", notify.status_sequence("clear"))
    eq("\027]7501;state=done:id=nvim-review:app=nvim-review:title=UmV2aWV3cw==:msg=" .. vim.base64.encode("Review requested: #2 pr 2") .. "\027\\",
      notify.status_sequence("done", "Review requested: #2 pr 2"))
  end)

  it("reads the terminal's answer to the feature query", function()
    eq(true, notify.reply_supports("\027]7501;?:states=idle,working,done,blocked,error:kinds=permission,question,auth"))
    eq(true, notify.reply_supports("\027]7501;?"), "no list means the standard states")
    eq(true, notify.reply_supports("\027]7501;?:kinds=question:future=1"))
    eq(false, notify.reply_supports("\027]7501;?:states=idle,working"), "a terminal without the state we report")
    eq(false, notify.reply_supports("\027]11;rgb:1a1a/1b1b/2626"))
    eq(false, notify.reply_supports(nil))
  end)

  it("reports only when told to, or when the terminal has answered", function()
    config.options.notify = { status = false }
    eq(false, notify.status_supported())
    config.options.notify = { status = true }
    eq(true, notify.status_supported())
    -- Headless: there is no terminal to ask, so the answer is no.
    config.options.notify = { status = "auto" }
    local answer
    notify.detect(function(ok) answer = ok end)
    eq(false, answer)
    eq(false, notify.status_supported())
    config.options.notify = nil
  end)

  it("passes notification text as arguments, never as script", function()
    config.options.notify = { desktop = true }
    local cmd = notify.banner_command("Reviews", 'Fix "quotes" & $(rm -rf) `x`')
    if cmd then
      eq('Fix "quotes" & $(rm -rf) `x`', cmd[#cmd])
      for i = 1, #cmd - 2 do
        eq(nil, cmd[i]:find("rm -rf", 1, true))
      end
    end
    config.options.notify = { desktop = false }
    eq(nil, notify.banner_command("Reviews", "x"))
    config.options.notify = nil
  end)

  it("leaves the desktop notification to a terminal that takes status reports", function()
    config.options.notify = { desktop = true }
    local has_command = notify.banner_command("", "") ~= nil
    config.options.notify = { desktop = "auto", status = true }
    eq("terminal", notify.banner_route())
    config.options.notify = { desktop = false, status = true }
    eq(nil, notify.banner_route())
    -- No status reports (here: switched off), or told to: a command raises it.
    config.options.notify = { desktop = "auto", status = false }
    eq(has_command and "command" or nil, notify.banner_route())
    config.options.notify = { desktop = true, status = true }
    eq(has_command and "command" or nil, notify.banner_route())
    config.options.notify = nil
  end)

  it("keeps a report within what the protocol allows", function()
    -- One line, no control characters, and well under the size limits.
    local seq = notify.status_sequence("done", "tab\there\nnew line " .. string.rep("é", 600))
    local text = vim.base64.decode(seq:match("msg=([A-Za-z0-9+/=]+)"))
    eq(nil, text:find("%c"))
    eq(true, vim.startswith(text, "tab here new line "))
    eq(true, #text <= 400)
    eq(true, #seq < 4096)
    eq(true, pcall(vim.str_utfindex, text, "utf-8"), "not cut in the middle of a character")
    -- Every value uses only the characters a value may contain.
    for value in seq:sub(8, -3):gmatch("=([^:]*)") do
      eq(nil, value:find("[^A-Za-z0-9_.,+/=-]"))
    end
  end)
end)
