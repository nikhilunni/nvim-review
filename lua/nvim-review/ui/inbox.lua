-- The inbox: pull requests waiting on you, and your own.
local async = require("nvim-review.async")
local cache = require("nvim-review.cache")
local classify = require("nvim-review.classify")
local config = require("nvim-review.config")
local gh = require("nvim-review.gh.client")
local git = require("nvim-review.git")
local model = require("nvim-review.model")
local queries = require("nvim-review.gh.queries")
local util = require("nvim-review.util")
local view = require("nvim-review.ui.view")
local Doc = require("nvim-review.ui.doc")

local M = {}

local TABS = { "To review", "Created", "All" }

---@class NvimReviewInbox
local state = {
  buf = nil,
  tab = 1,
  repo = nil, -- { owner, name } when scoped to one repository
  home = nil, -- the repository Neovim was opened in, if any
  data = nil,
  filter = nil,
  show_snoozed = false,
  loading = false,
  error = nil,
  rows = {},
  collapsed = {},
}
M.state = state

local function snoozes()
  local s = util.state()
  s.snoozed = s.snoozed or {}
  return s.snoozed
end

local function is_snoozed(pr)
  local entry = snoozes()[pr.url]
  if not entry then
    return false
  end
  if entry.until_time and os.time() >= entry.until_time then
    snoozes()[pr.url] = nil
    return false
  end
  if entry.until_head and entry.until_head ~= pr.headRefOid then
    snoozes()[pr.url] = nil
    return false
  end
  return true
end

-- Lower sorts first: closest to being mergeable, then most recently updated.
local function rank(pr)
  local checks = model.checks_state(pr)
  local score = 0
  if pr.isDraft then
    score = score + 100
  end
  if checks == "FAILURE" then
    score = score + 20
  elseif checks == "PENDING" then
    score = score + 10
  end
  if pr.mergeable == "CONFLICTING" then
    score = score + 30
  end
  return score
end

local function sorted(list)
  table.sort(list, function(a, b)
    local ra, rb = rank(a), rank(b)
    if ra ~= rb then
      return ra < rb
    end
    return (a.updatedAt or "") > (b.updatedAt or "")
  end)
  return list
end

local function matches_filter(pr)
  local filter = state.filter
  if not filter or filter == "" then
    return true
  end
  local labels = {}
  for _, l in ipairs(pr.labels and pr.labels.nodes or {}) do
    labels[#labels + 1] = l.name:lower()
  end
  local author = (pr.author and pr.author.login or ""):lower()
  for token in filter:lower():gmatch("%S+") do
    local key, value = token:match("^(%a+):(.+)$")
    local ok
    if key == "author" then
      ok = author:find(value, 1, true) ~= nil
    elseif key == "label" then
      ok = false
      for _, l in ipairs(labels) do
        ok = ok or l:find(value, 1, true) ~= nil
      end
    elseif key == "checks" then
      local c = model.checks_state(pr)
      ok = (value:find("^fail") and c == "FAILURE")
        or (value:find("^ok") or value:find("^pass")) and c == "SUCCESS"
        or (value:find("^run") or value:find("^pend")) and c == "PENDING"
        or false
    elseif key == "draft" then
      ok = (value == "yes" or value == "true") == (pr.isDraft == true)
    elseif key == "review" then
      local r = model.review_state(pr)
      if value:find("^unapp") or value:find("^not") or value == "none" or value:find("^need") then
        ok = r ~= "approved"
      elseif value:find("^app") then
        ok = r == "approved"
      elseif value:find("^change") then
        ok = r == "changes"
      else
        ok = false
      end
    elseif key == "repo" then
      ok = pr.repository.nameWithOwner:lower():find(value, 1, true) ~= nil
    else
      local hay = (pr.title .. " " .. author .. " " .. pr.repository.nameWithOwner .. " #" .. pr.number):lower()
      ok = hay:find(token, 1, true) ~= nil
    end
    if not ok then
      return false
    end
  end
  return true
end

--- Turn the raw search results into titled sections for the current tab.
local function sections()
  local data = state.data or state.partial
  if not data then
    return {}
  end
  data = { direct = data.direct or {}, team = data.team or {}, reviewed = data.reviewed or {}, mine = data.mine or {} }
  local direct_ids = {}
  for _, pr in ipairs(data.direct) do
    direct_ids[pr.id] = true
  end
  local requested_ids = vim.deepcopy(direct_ids)
  local team = {}
  for _, pr in ipairs(data.team) do
    requested_ids[pr.id] = true
    if not direct_ids[pr.id] then
      team[#team + 1] = pr
    end
  end
  local rereview = {}
  for _, pr in ipairs(data.reviewed) do
    local mine = pr.viewerLatestReview
    if not requested_ids[pr.id] and mine and mine.state ~= "PENDING" and mine.commit
      and mine.commit.oid ~= pr.headRefOid then
      rereview[#rereview + 1] = pr
    end
  end
  local ready, changes, waiting, drafts = {}, {}, {}, {}
  for _, pr in ipairs(data.mine) do
    if pr.isDraft then
      drafts[#drafts + 1] = pr
    elseif pr.reviewDecision == "CHANGES_REQUESTED" then
      changes[#changes + 1] = pr
    elseif pr.reviewDecision == "APPROVED" and model.checks_state(pr) ~= "FAILURE" then
      ready[#ready + 1] = pr
    else
      waiting[#waiting + 1] = pr
    end
  end

  local review = {
    { id = "direct", title = "Needs your review", prs = vim.list_slice(data.direct) },
    { id = "rereview", title = "Re-review: new commits since your review", prs = rereview },
    { id = "team", title = "Team requests", prs = team },
  }
  local created = {
    { id = "ready", title = "Ready to merge", prs = ready, mine = true },
    { id = "changes", title = "Changes requested", prs = changes, mine = true },
    { id = "waiting", title = "Waiting for review", prs = waiting, mine = true },
    { id = "drafts", title = "Drafts", prs = drafts, mine = true },
  }
  local list
  if state.tab == 1 then
    list = review
  elseif state.tab == 2 then
    list = created
  else
    list = vim.list_extend(review, created)
  end

  local snoozed = {}
  for _, section in ipairs(list) do
    local kept = {}
    for _, pr in ipairs(section.prs) do
      if matches_filter(pr) then
        if is_snoozed(pr) then
          snoozed[#snoozed + 1] = pr
        else
          kept[#kept + 1] = pr
        end
      end
    end
    section.prs = sorted(kept)
  end
  list[#list + 1] = { id = "snoozed", title = "Snoozed", prs = sorted(snoozed), snoozed = true }
  return list
end

local function size_chunks(pr)
  local adds, dels, differs = pr.additions, pr.deletions, false
  local files = pr.files and pr.files.nodes
  if files and pr.changedFiles and #files >= pr.changedFiles then
    local a, d, diff = classify.implementation_size(files)
    -- A PR made only of tests or docs still shows its real size.
    if a + d > 0 or not diff then
      adds, dels, differs = a, d, diff
    end
  end
  local a, d = "+" .. adds, "−" .. dels
  return {
    { util.rpad(a, 6), "NvimReviewAdd" },
    { " " },
    { util.pad(d, 6), "NvimReviewDel" },
    { differs and "[*]" or "   ", "NvimReviewDim" },
  }
end

local function decision_chunk(pr)
  if pr.reviewDecision == "APPROVED" then
    return { "approved ", "NvimReviewOk" }
  elseif pr.reviewDecision == "CHANGES_REQUESTED" then
    return { "changes  ", "NvimReviewErr" }
  elseif pr.reviewDecision == "REVIEW_REQUIRED" then
    return { "review   ", "NvimReviewWarn" }
  end
  return { "         " }
end

local function render()
  local buf = state.buf
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  local win = vim.fn.bufwinid(buf)
  local width = win ~= -1 and vim.api.nvim_win_get_width(win) or vim.o.columns
  local doc = Doc.new()
  local cursor_pr = state.rows[win ~= -1 and view.row(win) or 0]

  if state.error then
    doc:blank()
    for _, line in ipairs(util.wrap(state.error, width - 4)) do
      doc:add({ { "  " .. line, "NvimReviewErr" } })
    end
    doc:blank()
    doc:add({ { "  Press R to try again.", "NvimReviewDim" } })
  elseif not state.data and not state.partial then
    doc:blank()
    doc:add({ { "  Loading pull requests…", "NvimReviewDim" } })
  else
    local show_repo = state.repo == nil
    local repo_w = show_repo and 22 or 0
    local fixed = 3 + repo_w + 7 + 1 + 14 + 1 + 16 + 3 + 5
    local title_w = math.max(20, width - fixed - 1)
    local any = false
    for _, section in ipairs(sections()) do
      local count = #section.prs
      if count > 0 or (section.id == "direct" and state.tab ~= 2) then
        any = true
        local hidden = section.snoozed and not state.show_snoozed or state.collapsed[section.id]
        local title = " " .. section.title .. (hidden and "  ▸" or "")
        doc:add({
          { util.pad(title, width - 6), "NvimReviewSection" },
          { util.rpad(tostring(count), 5), "NvimReviewDim" },
        }, { section = section.id })
        if count == 0 then
          doc:add({ { "    Nothing waiting on you.", "NvimReviewDim" } })
        end
        if not hidden then
          for _, pr in ipairs(section.prs) do
            local dim = pr.isDraft and "NvimReviewDraft" or nil
            local chunks = {
              { pr.isReadByViewer and "   " or " ● ", "NvimReviewUnread" },
            }
            if show_repo then
              local short = pr.repository.nameWithOwner:match("/(.+)$") or pr.repository.nameWithOwner
              chunks[#chunks + 1] = { util.pad(short, repo_w - 1) .. " ", "NvimReviewRepo" }
            end
            chunks[#chunks + 1] = { util.pad("#" .. pr.number, 7), "NvimReviewNumber" }
            chunks[#chunks + 1] = { " " }
            local title_text = (pr.isDraft and "[draft] " or "") .. pr.title
            chunks[#chunks + 1] = { util.pad(title_text, title_w), dim }
            chunks[#chunks + 1] = { " " }
            if section.mine then
              chunks[#chunks + 1] = decision_chunk(pr)
              chunks[#chunks + 1] = { "     " }
            else
              chunks[#chunks + 1] = { util.pad(pr.author and pr.author.login or "ghost", 14), "NvimReviewAuthor" }
            end
            vim.list_extend(chunks, size_chunks(pr))
            local icon, hl = model.checks_icon(model.checks_state(pr))
            chunks[#chunks + 1] = { " " .. icon .. " ", hl }
            chunks[#chunks + 1] = { util.rpad(util.ago(pr.updatedAt), 4), "NvimReviewDim" }
            doc:add(chunks, { pr = pr, section = section.id })
          end
        end
        doc:blank({ section = section.id })
      end
    end
    if not any then
      doc:blank()
      doc:add({ { "  No pull requests here.", "NvimReviewDim" } })
    end
    if state.filter and state.filter ~= "" then
      doc:add({ { "  filter: " .. state.filter .. "   (/ to change, empty to clear)", "NvimReviewDim" } })
    end
  end

  doc:render(buf, view.ns)
  state.rows = doc.data

  if win ~= -1 then
    local tabs = {}
    for i, name in ipairs(TABS) do
      local hl = i == state.tab and "%#NvimReviewTabActive#" or "%#NvimReviewTabInactive#"
      tabs[#tabs + 1] = ("%s %d %s %%*"):format(hl, i, name)
    end
    local scope
    if state.repo then
      scope = ("scope: %s/%s  (a: all repos)"):format(state.repo.owner, state.repo.name)
    elseif state.home then
      scope = ("scope: all repos  (a: %s/%s)"):format(state.home.owner, state.home.name)
    else
      scope = "scope: all repos"
    end
    vim.wo[win][0].winbar = ("%%#NvimReviewTitle# Reviews %%*  %s%%=%s%%#NvimReviewDim#%s %%*"):format(
      table.concat(tabs, " "),
      state.loading and "%#NvimReviewWarn#refreshing…  "
        or (state.as_of and os.time() - state.as_of >= 60)
          and ("%%#NvimReviewDim#as of %s ago (R)  "):format(util.ago(os.date("!%Y-%m-%dT%H:%M:%SZ", state.as_of)))
        or "",
      view.esc(scope)
    )
    -- Keep the cursor on the same pull request across redraws.
    local target
    if cursor_pr and cursor_pr.pr then
      for row, data in pairs(doc.data) do
        if data.pr and data.pr.id == cursor_pr.pr.id then
          target = row
          break
        end
      end
    end
    if not target then
      for row = 1, doc:count() do
        if doc.data[row] and doc.data[row].pr then
          target = row
          break
        end
      end
    end
    if target then
      pcall(vim.api.nvim_win_set_cursor, win, { target, 0 })
    end
  end
end
M.render = render

---@param repo? table|false  defaults to the scope on screen; false means all repositories
local function search_strings(repo)
  if repo == nil then
    repo = state.repo
  end
  local base = "is:pr is:open archived:false"
  if repo then
    base = base .. (" repo:%s/%s"):format(repo.owner, repo.name)
  end
  return {
    direct = base .. " user-review-requested:@me",
    team = base .. " review-requested:@me",
    reviewed = base .. " reviewed-by:@me -author:@me",
    mine = base .. " author:@me",
    n = config.options.inbox.limit,
  }
end

local SECTIONS = { "direct", "team", "reviewed", "mine" }
-- A row is read again in full this often even when nothing seems to have
-- changed: a few things (labels, who else was asked to review) can change
-- without GitHub moving the pull request's "updated" time.
local ROW_MAX_AGE = 30 * 60
-- A snapshot older than this is not worth checking against; start over.
local SNAPSHOT_MAX_AGE = 24 * 3600
local ROWS_PER_REQUEST = 40
-- After you review a pull request, GitHub's search needs a little while to
-- stop listing it as waiting on you.
local SETTLE = 90

---@class NvimReviewInboxSnapshot
---@field viewer string            whose inbox this is
---@field at integer               when it was last checked against GitHub
---@field order table<string, string[]>  pull request ids per list
---@field prs table<string, table>       rows by id, each with `fetched_at`

local function scope_key(repo, n)
  return table.concat({
    config.options.github_host or "github.com",
    repo and (repo.owner .. "/" .. repo.name) or "*",
    tostring(n),
  }, "\n")
end

--- Reviews submitted from here a moment ago, by pull request id.
local reviewed_at = {}

--- Take a pull request you just reviewed out of the "waiting on you" lists.
local function settle(order, prs)
  for id, at in pairs(reviewed_at) do
    if os.time() - at > SETTLE then
      reviewed_at[id] = nil
    else
      for _, key in ipairs({ "direct", "team" }) do
        for i = #(order[key] or {}), 1, -1 do
          if order[key][i] == id then
            table.remove(order[key], i)
          end
        end
      end
      if prs[id] and not prs[id].nvim_review_own and not vim.tbl_contains(order.reviewed or {}, id) then
        table.insert(order.reviewed, 1, id)
      end
    end
  end
end

local function show(snap)
  local data = {}
  for _, key in ipairs(SECTIONS) do
    data[key] = {}
    for _, id in ipairs(snap.order[key] or {}) do
      if snap.prs[id] then
        data[key][#data[key] + 1] = snap.prs[id]
      end
    end
  end
  state.data, state.as_of, state.error, state.partial = data, snap.at, nil, nil
end

--- What matters about each row for telling what is new, copied out before a
--- check: the check updates rows in place.
local function summarize(snap)
  local out = { viewer = snap.viewer, rows = {}, waiting = {}, mine = {}, reviewed = {} }
  for id, pr in pairs(snap.prs) do
    out.rows[id] = { head = pr.headRefOid, decision = model.review_state(pr), checks = model.checks_state(pr) }
  end
  for _, key in ipairs({ "direct", "team" }) do
    for _, id in ipairs(snap.order[key] or {}) do
      out.waiting[id] = true
    end
  end
  for _, id in ipairs(snap.order.mine or {}) do
    out.mine[id] = true
  end
  for _, id in ipairs(snap.order.reviewed or {}) do
    out.reviewed[id] = true
  end
  return out
end

--- What happened between two checks that you would want to be told about.
---@param before table  summarize() of the snapshot before the check
---@param snap NvimReviewInboxSnapshot
---@return NvimReviewEvent[]
function M.changes(before, snap)
  local events = {}
  if not before or before.viewer ~= snap.viewer then
    return events
  end
  local function add(kind, pr, detail)
    events[#events + 1] = { kind = kind, pr = pr, key = table.concat({ kind, pr.id, detail or "" }, ":") }
  end
  local waiting = {}
  for _, key in ipairs({ "direct", "team" }) do
    for _, id in ipairs(snap.order[key] or {}) do
      local pr = snap.prs[id]
      if pr and not waiting[id] then
        waiting[id] = true
        if not before.waiting[id] then
          -- Asked again after new commits counts as a new request.
          add("review_requested", pr, pr.headRefOid)
        end
      end
    end
  end
  for _, id in ipairs(snap.order.reviewed or {}) do
    local pr, was = snap.prs[id], before.rows[id]
    local mine = pr and pr.viewerLatestReview
    if pr and was and before.reviewed[id] and not waiting[id] and was.head ~= pr.headRefOid
      and mine and mine.commit and mine.commit.oid ~= pr.headRefOid then
      add("new_commits", pr, pr.headRefOid)
    end
  end
  for _, id in ipairs(snap.order.mine or {}) do
    local pr, was = snap.prs[id], before.rows[id]
    if pr and was and before.mine[id] then
      local decision, checks = model.review_state(pr), model.checks_state(pr)
      if decision ~= was.decision and decision == "approved" then
        add("approved", pr, pr.headRefOid)
      elseif decision ~= was.decision and decision == "changes" then
        add("changes_requested", pr, pr.headRefOid)
      end
      if checks == "FAILURE" and was.checks ~= "FAILURE" then
        add("checks_failed", pr, pr.headRefOid)
      end
    end
  end
  return events
end

--- Bring a snapshot up to date. One request says who is in each list and
--- gives a fingerprint of every row already held; rows that are new, or whose
--- fingerprint moved, are then read in full. With nothing held (first run,
--- R, another account) every row is read.
--- Call inside a coroutine. Returns the new snapshot and { checked, loaded }.
---@param repo table|false|nil
---@param old? NvimReviewInboxSnapshot
function M.sync(repo, old, force)
  local strings = search_strings(repo or false)
  local now = os.time()
  local known = {}
  if old and not force and now - old.at < SNAPSHOT_MAX_AGE then
    known = old.prs
  end
  local ids = vim.tbl_keys(known)
  table.sort(ids)
  local vars = {
    direct = strings.direct, team = strings.team, reviewed = strings.reviewed, mine = strings.mine,
    n = math.min(100, strings.n),
  }
  local chunks = math.ceil(#ids / 100)
  for i = 1, chunks do
    vars["k" .. i] = vim.list_slice(ids, (i - 1) * 100 + 1, i * 100)
  end
  local data = gh.graphql(queries.inbox_check(chunks), vars)
  local viewer = data.viewer and data.viewer.login
  if old and old.viewer ~= viewer then
    known = {} -- `gh` is logged in as someone else now
  end

  local order, wanted = {}, {}
  for _, key in ipairs(SECTIONS) do
    order[key] = {}
    local nodes = data[key] and data[key].nodes or {}
    for i = 1, table.maxn(nodes) do
      local node = nodes[i]
      if node and node.id and not vim.tbl_contains(order[key], node.id) then
        order[key][#order[key] + 1] = node.id
        wanted[node.id] = true
      end
    end
  end

  local prs = {}
  for i = 1, chunks do
    local nodes = data["k" .. i] or {}
    for j = 1, table.maxn(nodes) do
      local node = nodes[j]
      local pr = node and node.id and wanted[node.id] and known[node.id]
      if pr and pr.updatedAt == node.updatedAt and pr.headRefOid == node.headRefOid
        and now - (pr.fetched_at or 0) <= ROW_MAX_AGE then
        -- Same pull request as before: take the cheap fields as they are now.
        pr.title, pr.isDraft, pr.state, pr.isReadByViewer = node.title, node.isDraft, node.state, node.isReadByViewer
        pr.reviewDecision, pr.isInMergeQueue = node.reviewDecision, node.isInMergeQueue
        pr.additions, pr.deletions, pr.changedFiles = node.additions, node.deletions, node.changedFiles
        pr.totalCommentsCount, pr.commits = node.totalCommentsCount, node.commits
        prs[node.id] = pr
      end
    end
  end

  local need = {}
  for id in pairs(wanted) do
    if not prs[id] then
      need[#need + 1] = id
    end
  end
  table.sort(need)
  local jobs = {}
  for start = 1, #need, ROWS_PER_REQUEST do
    local chunk = vim.list_slice(need, start, start + ROWS_PER_REQUEST - 1)
    jobs[#jobs + 1] = function()
      return gh.graphql(queries.inbox_rows, { ids = chunk }).nodes or {}
    end
  end
  for _, result in ipairs(async.all(jobs)) do
    if not result[1] then
      error(result[2], 0)
    end
    local nodes = result[2]
    for i = 1, table.maxn(nodes) do
      local pr = nodes[i]
      if pr and pr.id and pr.number then
        -- Spread the periodic full re-reads out instead of doing them all at once.
        pr.fetched_at = now - math.random(0, 300)
        prs[pr.id] = pr
      end
    end
  end

  settle(order, prs)
  return { viewer = viewer, at = now, order = order, prs = prs }, { checked = #ids, loaded = #need }
end

--- Show the inbox, asking GitHub only when what is held is older than
--- `cache.inbox` seconds, and then only for what changed.
---@param opts? { force?: boolean, auto?: boolean, poll?: boolean }
---   force: read every row again (the R key)
---   auto: a background check; stays quiet when it fails
---   poll: the timer; check for changes now whatever the age
function M.refresh(opts)
  opts = opts or {}
  if state.loading then
    state.again = state.again or opts.force and "force" or nil
    return
  end
  local repo = state.repo
  local key = scope_key(repo, config.options.inbox.limit)
  if not opts.force and not opts.poll then
    local snap = cache.get("inbox", key)
    if snap then
      show(snap)
      render()
      return
    end
  end
  local old = cache.peek("inbox", key) or cache.load("inbox", key)
  if old and (not state.data or state.shown ~= key) then
    show(old)
  end
  state.shown = key
  state.loading = true
  render()
  local function finish()
    state.loading = false
    local again = state.again
    state.again = nil
    if again then
      M.refresh({ force = true })
    end
  end
  local before = old and summarize(old) or nil
  async.run(function()
    local snap = M.sync(repo, old, opts.force)
    cache.put("inbox", key, snap)
    cache.save("inbox", key, snap)
    local in_front = state.buf ~= nil and vim.api.nvim_buf_is_valid(state.buf)
      and vim.api.nvim_get_current_buf() == state.buf and M.focused()
    require("nvim-review.notify").deliver(M.changes(before, snap), { quiet = in_front })
    -- The scope may have been switched while this was running.
    if scope_key(state.repo, config.options.inbox.limit) == key then
      show(snap)
    end
    finish()
    render()
  end, function(err)
    if not state.data then
      state.error = err
    elseif not opts.auto then
      util.warn("Could not refresh the inbox: " .. err)
    end
    finish()
    render()
  end)
end

--- You just reviewed a pull request. Move it in the lists already held
--- instead of asking GitHub: it leaves the review requests and joins the
--- ones you have reviewed.
---@param pr table   the pull request as the session knows it
---@param event string  "APPROVE" | "REQUEST_CHANGES" | "COMMENT"
function M.note_review(pr, event, viewer)
  if not pr.id then
    return
  end
  local states = { APPROVE = "APPROVED", REQUEST_CHANGES = "CHANGES_REQUESTED", COMMENT = "COMMENTED" }
  local review = { state = states[event] or "COMMENTED", submittedAt = os.date("!%Y-%m-%dT%H:%M:%SZ"), commit = { oid = pr.headRefOid } }
  local own = pr.author and viewer and pr.author.login == viewer.login
  reviewed_at[pr.id] = os.time()
  for key, snap in pairs(cache.each("inbox")) do
    local row = snap.prs[pr.id]
    if row then
      row.viewerLatestReview = review
      row.isReadByViewer = true
      row.nvim_review_own = own or nil
      settle(snap.order, snap.prs)
      cache.save("inbox", key, snap)
    end
  end
  local shown = cache.peek("inbox", scope_key(state.repo, config.options.inbox.limit))
  if shown and state.data then
    show(shown)
  end
  render()
end

local function current()
  local data = state.rows[view.row()]
  return data and data.pr, data
end

local function open(which)
  local pr = current()
  if not pr then
    local _, data = current()
    if data and data.section then
      if data.section == "snoozed" then
        state.show_snoozed = not state.show_snoozed
      else
        state.collapsed[data.section] = not state.collapsed[data.section]
      end
      render()
    end
    return
  end
  local owner, name = pr.repository.nameWithOwner:match("^(.-)/(.+)$")
  require("nvim-review.session").open({ owner = owner, name = name }, pr.number, { view = which, seed = pr })
end

local function snooze()
  local pr = current()
  if not pr then
    return
  end
  if snoozes()[pr.url] then
    snoozes()[pr.url] = nil
    util.save_state()
    render()
    return
  end
  local choices = {
    { "For 1 hour", { until_time = os.time() + 3600 } },
    { "For 4 hours", { until_time = os.time() + 4 * 3600 } },
    { "Until tomorrow", { until_time = os.time() + 20 * 3600 } },
    { "For a week", { until_time = os.time() + 7 * 86400 } },
    { "Until new commits are pushed", { until_head = pr.headRefOid } },
  }
  vim.ui.select(choices, {
    prompt = ("Snooze #%d"):format(pr.number),
    format_item = function(item)
      return item[1]
    end,
  }, function(choice)
    if choice then
      snoozes()[pr.url] = choice[2]
      util.save_state()
      render()
    end
  end)
end

local function set_tab(n)
  return function()
    state.tab = n
    render()
  end
end

local function toggle_scope()
  if state.repo then
    state.repo = nil
  elseif state.home then
    state.repo = { owner = state.home.owner, name = state.home.name }
  else
    util.notify("Not inside a repository with a GitHub remote, so there is no repository to narrow to.")
    return
  end
  state.data = nil
  M.refresh()
end

-- Check for changes on a timer, but only while the inbox is on screen and
-- Neovim has focus: nobody is looking otherwise.
local timer
local focused = true
function M.focused()
  return focused
end
local function on_screen()
  return state.buf ~= nil and vim.api.nvim_buf_is_valid(state.buf) and vim.fn.bufwinid(state.buf) ~= -1
end
local function watch()
  local nopts = config.options.notify or {}
  if nopts.enabled ~= false and nopts.status ~= false and nopts.status ~= true then
    -- Find out now whether the terminal takes status reports, not at the
    -- moment there is news.
    require("nvim-review.notify").detect()
  end
  local group = vim.api.nvim_create_augroup("nvim-review-inbox-watch", { clear = true })
  vim.api.nvim_create_autocmd("FocusLost", { group = group, callback = function() focused = false end })
  vim.api.nvim_create_autocmd("FocusGained", {
    group = group,
    callback = function()
      focused = true
      if on_screen() then
        M.refresh({ auto = true })
      end
    end,
  })
  vim.api.nvim_create_autocmd("BufEnter", {
    group = group,
    buffer = state.buf,
    callback = function()
      require("nvim-review.notify").seen()
      M.refresh({ auto = true })
    end,
  })
  local every = cache.ttl("inbox")
  if timer or not every or every <= 0 then
    return
  end
  timer = vim.uv.new_timer()
  timer:start(every * 1000, every * 1000, vim.schedule_wrap(function()
    if not (state.buf and vim.api.nvim_buf_is_valid(state.buf)) then
      if timer then
        timer:stop()
        timer:close()
        timer = nil
      end
      return
    end
    -- With notifications on, keep checking wherever you are: that is the
    -- point of them. Otherwise only while the inbox is in front of you.
    local notify = config.options.notify or {}
    local background = notify.enabled ~= false and notify.background ~= false
    if background or (focused and on_screen()) then
      M.refresh({ auto = true, poll = true })
    end
  end))
end

local filter_values = {
  review = { "unapproved", "approved", "changes" },
  checks = { "failing", "passing", "running" },
  draft = { "no", "yes" },
}
local filter_keys = { "author:", "label:", "review:", "checks:", "draft:", "repo:" }

--- Authors, labels and repositories of the pull requests the inbox holds.
local function known(key)
  local seen, out = {}, {}
  local function add(value)
    if value and value ~= "" and not seen[value:lower()] then
      seen[value:lower()] = true
      out[#out + 1] = value
    end
  end
  local data = state.data or state.partial or {}
  for _, list in pairs(data) do
    for _, pr in ipairs(type(list) == "table" and list or {}) do
      if key == "author" then
        add(pr.author and pr.author.login)
      elseif key == "repo" then
        add(pr.repository and pr.repository.nameWithOwner)
      elseif key == "label" then
        for _, l in ipairs(pr.labels and pr.labels.nodes or {}) do
          -- A filter term ends at a space, so only the first word can be completed.
          add((l.name:match("^%S+")))
        end
      end
    end
  end
  table.sort(out, function(a, b)
    return a:lower() < b:lower()
  end)
  return out
end

--- Completions for the filter prompt: the term names, then each term's
--- values. Names that start with what was typed come first, then names that
--- merely contain it.
function M.complete_filter(arglead)
  local token = arglead:match("%S*$")
  local before = arglead:sub(1, #arglead - #token)
  local key, value = token:match("^(%a+):(.*)$")
  local pool, prefix, typed
  if key then
    pool = filter_values[key:lower()] or known(key:lower())
    prefix, typed = before .. key .. ":", value:lower()
  else
    pool, prefix, typed = filter_keys, before, token:lower()
  end
  local starts, contains = {}, {}
  for _, candidate in ipairs(pool) do
    local at = candidate:lower():find(typed, 1, true)
    if at == 1 then
      starts[#starts + 1] = prefix .. candidate
    elseif at then
      contains[#contains + 1] = prefix .. candidate
    end
  end
  return vim.list_extend(starts, contains)
end

local function filter()
  -- The built-in prompt, so that <Tab> completion works whatever input
  -- plugin is installed.
  local ok, input = pcall(vim.fn.input, {
    prompt = "Filter (<Tab> completes: author: label: review: checks: draft: repo:): ",
    default = state.filter or "",
    completion = "customlist,v:lua.require'nvim-review.ui.inbox'.complete_filter",
    cancelreturn = vim.NIL,
  })
  vim.cmd("redraw")
  if ok and input ~= vim.NIL and input ~= nil then
    state.filter = vim.trim(input)
    render()
  end
end

local function jump_section(dir)
  return function()
    view.jump(state.rows, #state.rows, dir, function(data, row)
      return data and data.section and not data.pr and vim.api.nvim_buf_get_lines(state.buf, row - 1, row, false)[1] ~= ""
    end)
  end
end

local function actions()
  return {
    { "open", "<CR>", function() open("overview") end, "Open the pull request", group = "Open" },
    { "diff", "d", function() open("diff") end, "Open straight to the diff", group = "Open" },
    { "overview", "o", function() open("overview") end, "Open the overview", group = "Open" },
    { "browser", "gx", function()
      local pr = current()
      if pr then util.open_url(pr.url) end
    end, "Open on GitHub", group = "Open" },
    { "yank", "y", function()
      local pr = current()
      if pr then
        vim.fn.setreg("+", pr.url)
        vim.fn.setreg('"', pr.url)
        util.notify("Copied " .. pr.url)
      end
    end, "Copy the URL", group = "Open" },
    { "tab_review", "1", set_tab(1), "To review", group = "Tabs" },
    { "tab_created", "2", set_tab(2), "Created by you", group = "Tabs" },
    { "tab_all", "3", set_tab(3), "All", group = "Tabs" },
    { "next_tab", "<Tab>", function() set_tab(state.tab % #TABS + 1)() end, "Next tab", group = "Tabs" },
    { "prev_tab", "<S-Tab>", function() set_tab((state.tab - 2) % #TABS + 1)() end, "Previous tab", group = "Tabs" },
    { "next_section", "]]", jump_section(1), "Next section", group = "Move" },
    { "prev_section", "[[", jump_section(-1), "Previous section", group = "Move" },
    { "filter", "/", filter, "Filter the list", group = "List" },
    { "snooze", "s", snooze, "Snooze or unsnooze", group = "List" },
    { "toggle_snoozed", "S", function()
      state.show_snoozed = not state.show_snoozed
      render()
    end, "Show or hide snoozed", group = "List" },
    { "scope", "a", toggle_scope, "Switch between this repository and all", group = "List" },
    { "refresh", "R", function() M.refresh({ force = true }) end, "Ask GitHub again", group = "List" },
    { "close", "q", function() M.close() end, "Close", group = "List" },
  }
end

--- Take the inbox off the screen without disturbing anything beside it.
function M.close()
  local others = 0
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if win ~= vim.api.nvim_get_current_win() and vim.api.nvim_win_get_config(win).relative == "" then
      others = others + 1
    end
  end
  if others > 0 then
    -- The tab holds other windows (a file tree, say): leave them be.
    vim.cmd("enew")
  elseif #vim.api.nvim_list_tabpages() > 1 then
    vim.cmd("tabclose")
  else
    vim.cmd("enew")
  end
end

local function initial_scope()
  local scope = config.options.inbox.scope
  state.home = git.current_repo()
  if scope == "all" then
    return nil
  end
  if state.home then
    return { owner = state.home.owner, name = state.home.name }
  end
  if scope == "repo" then
    return false
  end
  return nil
end

--- Open (or focus) the inbox.
function M.open()
  if state.buf and vim.api.nvim_buf_is_valid(state.buf) then
    local win = vim.fn.bufwinid(state.buf)
    if win ~= -1 then
      vim.api.nvim_set_current_win(win)
    else
      local wins = vim.fn.win_findbuf(state.buf)
      if #wins > 0 then
        vim.api.nvim_set_current_win(wins[1])
      else
        vim.cmd("tabnew")
        view.show(0, state.buf)
      end
    end
    M.refresh()
    return
  end

  local scope = initial_scope()
  if scope == false then
    util.warn('inbox.scope is "repo" but this directory is not a repository with a GitHub remote.')
    return
  end
  state.repo = scope

  state.buf = view.buffer("review://inbox", "nvim-review-inbox")
  local empty = vim.api.nvim_buf_get_name(0) == "" and not vim.bo.modified and vim.api.nvim_buf_line_count(0) <= 1
  if not empty then
    vim.cmd("tabnew")
  end
  local scratch = vim.api.nvim_get_current_buf()
  view.show(0, state.buf, {
    statusline = view.hints({
      { "<CR>", "open" }, { "d", "diff" }, { "/", "filter" }, { "s", "snooze" },
      { "a", "scope" }, { "R", "refresh" }, { "g?", "keys" },
    }),
  })
  if scratch ~= state.buf and vim.api.nvim_buf_get_name(scratch) == "" and not vim.bo[scratch].modified then
    pcall(vim.api.nvim_buf_delete, scratch, {})
  end
  view.map(state.buf, "inbox", actions())
  vim.api.nvim_create_autocmd("WinResized", {
    buffer = state.buf,
    callback = function()
      render()
    end,
  })
  vim.api.nvim_create_autocmd("BufWipeout", {
    buffer = state.buf,
    callback = function()
      state.buf = nil
    end,
  })
  watch()
  M.refresh()
end

return M
