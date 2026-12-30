local async = require("nvim-review.async")
local gh = require("nvim-review.gh.client")
local model = require("nvim-review.model")
local session = require("nvim-review.session")

local function with_runner(replies, fn)
  local calls, original = {}, gh.runner
  gh.runner = function(cmd, opts)
    calls[#calls + 1] = { cmd = cmd, body = opts.stdin and vim.json.decode(opts.stdin) or nil }
    local reply = table.remove(replies, 1)
    return { code = reply.code or 0, stdout = reply.out and vim.json.encode(reply.out) or (reply.raw or ""), stderr = reply.err or "" }
  end
  local done, err, result = false, nil, nil
  async.run(function()
    result = fn()
    done = true
  end, function(e)
    err, done = e, true
  end)
  vim.wait(5000, function()
    return done
  end)
  gh.runner = original
  return result, err, calls
end

describe("GitHub client", function()
  it("sends the query and variables as JSON and returns data", function()
    local data, err, calls = with_runner({ { out = { data = { viewer = { login = "me" } } } } }, function()
      return gh.graphql("query($n: Int!){ x }", { n = 3 })
    end)
    eq(nil, err)
    eq("me", data.viewer.login)
    eq({ "gh", "api", "graphql", "--input", "-" }, calls[1].cmd)
    eq({ n = 3 }, calls[1].body.variables)
  end)

  it("turns JSON nulls into nil", function()
    local data = with_runner({ { out = { data = { pr = { author = vim.NIL, title = "t" } } } } }, function()
      return gh.graphql("q")
    end)
    eq(nil, data.pr.author)
  end)

  it("raises GraphQL errors with their messages", function()
    local _, err = with_runner({ { out = { errors = { { message = "Resource not accessible" } } } } }, function()
      return gh.graphql("q")
    end)
    eq("Resource not accessible", err)
  end)

  it("explains a missing or logged-out gh", function()
    local _, err = with_runner({ { code = 127, err = "ENOENT" } }, function()
      return gh.graphql("q")
    end)
    ok(err:find("gh auth login", 1, true) and err:find("cli.github.com", 1, true))
    _, err = with_runner({ { code = 4, err = "To get started with GitHub CLI, please run:  gh auth login" } }, function()
      return gh.graphql("q")
    end)
    ok(err:find("not logged in", 1, true))
  end)

  it("follows a connection across pages", function()
    local function page(nodes, next_cursor)
      return { out = { data = { c = { nodes = nodes, pageInfo = { hasNextPage = next_cursor ~= nil, endCursor = next_cursor } } } } }
    end
    local nodes, _, calls = with_runner({ page({ 1, 2 }, "abc"), page({ 3 }) }, function()
      return (gh.paginate("q", { number = 1 }, function(d)
        return d.c
      end))
    end)
    eq({ 1, 2, 3 }, nodes)
    eq("abc", calls[2].body.variables.after)
  end)
end)

describe("pull request model", function()
  it("summarises reviewers, letting a new request replace an old review", function()
    local reviewers = model.reviewers({
      latestOpinionatedReviews = { nodes = {
        { author = { login = "a" }, state = "APPROVED" },
        { author = { login = "b" }, state = "CHANGES_REQUESTED" },
      } },
      reviewRequests = { nodes = {
        { requestedReviewer = { __typename = "User", login = "b" } },
        { requestedReviewer = { __typename = "Team", slug = "platform" } },
      } },
    })
    eq({ "a approved", "b requested", "@platform requested" }, vim.tbl_map(function(r)
      return r.name .. " " .. r.state
    end, reviewers))
  end)

  it("says what blocks a merge", function()
    local text = model.merge_summary({
      state = "OPEN", reviewDecision = "REVIEW_REQUIRED", mergeable = "MERGEABLE", mergeStateStatus = "BLOCKED",
    }, { { required = true, state = "fail" }, { required = false, state = "fail" } })
    eq("Blocked: approval required, 1 required check failing", text)
    eq("Ready to merge", (model.merge_summary({ state = "OPEN", mergeStateStatus = "CLEAN" }, {})))
  end)

  it("reads a pull request from a number, a short form or a URL", function()
    local repo, number = session.parse_target("https://github.com/acme/web/pull/42/files")
    eq({ "acme", "web", 42 }, { repo.owner, repo.name, number })
    repo, number = session.parse_target("acme/web#7")
    eq({ "acme", "web", 7 }, { repo.owner, repo.name, number })
    local none, _, err = session.parse_target("not a pr")
    eq(nil, none)
    ok(err:find("owner/name#number", 1, true))
  end)
end)

describe("review state", function()
  it("uses GitHub's decision when there is one", function()
    eq("approved", model.review_state({ reviewDecision = "APPROVED" }))
    eq("changes", model.review_state({ reviewDecision = "CHANGES_REQUESTED" }))
    eq("none", model.review_state({ reviewDecision = "REVIEW_REQUIRED",
      latestOpinionatedReviews = { nodes = { { state = "APPROVED" } } } }))
  end)

  it("falls back to the reviewers' latest reviews", function()
    eq("none", model.review_state({}))
    eq("approved", model.review_state({ latestOpinionatedReviews = { nodes = { { state = "APPROVED" } } } }))
    eq("changes", model.review_state({ latestOpinionatedReviews = { nodes = {
      { state = "APPROVED" }, { state = "CHANGES_REQUESTED" } } } }))
  end)
end)

describe("inbox filter completion", function()
  local inbox = require("nvim-review.ui.inbox")
  local function pr(login, repo, labels)
    local nodes = {}
    for _, name in ipairs(labels or {}) do
      nodes[#nodes + 1] = { name = name }
    end
    return { author = { login = login }, repository = { nameWithOwner = repo }, labels = { nodes = nodes } }
  end

  it("offers term names, then values, keeping what was typed before", function()
    inbox.state.partial, inbox.state.data = nil, {
      direct = { pr("jdoe", "acme/web", { "backend" }), pr("Asmith", "acme/api", { "needs review" }) },
      mine = { pr("jdoe", "acme/web"), pr("joan", "acme/web") },
    }
    eq({ "author:", "label:", "review:", "checks:", "draft:", "repo:" }, inbox.complete_filter(""))
    eq({ "review:", "repo:" }, inbox.complete_filter("re"))
    eq({ "author:jdoe", "author:joan" }, inbox.complete_filter("author:j"))
    eq({ "author:Asmith", "author:jdoe", "author:joan" }, inbox.complete_filter("author:"))
    eq({ "author:Asmith" }, inbox.complete_filter("author:smi"), "matches inside a name too")
    eq({ "paging review:unapproved" }, inbox.complete_filter("paging review:un"))
    eq({ "author:jdoe checks:failing", "author:jdoe checks:passing", "author:jdoe checks:running" },
      inbox.complete_filter("author:jdoe checks:"))
    eq({ "label:backend", "label:needs" }, inbox.complete_filter("label:"))
    eq({ "repo:acme/api", "repo:acme/web" }, inbox.complete_filter("repo:"))
    eq({}, inbox.complete_filter("author:zzz"))
    inbox.state.data = nil
  end)
end)
