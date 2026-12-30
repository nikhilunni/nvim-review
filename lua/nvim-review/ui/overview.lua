-- The pull request overview: status, reviewers, checks, description, activity.
local avatar = require("nvim-review.ui.avatar")
local highlight = require("nvim-review.ui.highlight")
local model = require("nvim-review.model")
local util = require("nvim-review.util")
local view = require("nvim-review.ui.view")
local Doc = require("nvim-review.ui.doc")

local M = {}

local LABEL_W = 14

--- Winbar shared by the overview and the diff.
function M.winbar(s, active)
  local pr = s.pr
  local function tab(name, label)
    local hl = name == active and "%#NvimReviewTabActive#" or "%#NvimReviewTabInactive#"
    return ("%s %s %%*"):format(hl, view.esc(label))
  end
  local files = pr.changedFiles and (" (" .. pr.changedFiles .. " files)") or ""
  local busy = (s.loading or s.diff_loading) and "%#NvimReviewWarn#loading…  %*" or ""
  return ("%%#NvimReviewNumber# #%d %%#NvimReviewTitle# %s%%*%%=%s%s %s "):format(
    s.number,
    view.esc(pr.title or ""),
    busy,
    tab("overview", "Overview"),
    tab("diff", "Diff" .. files)
  )
end

local function rule(doc, width)
  doc:add({ { string.rep("─", width), "NvimReviewBorder" } })
end

local function label(text)
  return { " " .. util.pad(text, LABEL_W), "NvimReviewDim" }
end

--- Lay `items` (each a list of chunks) out in rows no wider than `width`.
local function flow(doc, first_label, items, width, data)
  local line, used = { label(first_label) }, LABEL_W + 1
  local any = false
  for _, item in ipairs(items) do
    local w = 0
    for _, chunk in ipairs(item) do
      w = w + util.width(chunk[1])
    end
    if any and used + w + 3 > width then
      doc:add(line, data)
      line, used = { label("") }, LABEL_W + 1
    end
    vim.list_extend(line, item)
    line[#line + 1] = { "   " }
    used = used + w + 3
    any = true
  end
  doc:add(line, data)
end

local function add_markdown(doc, text, width, indent)
  local lines = util.wrap(text, width - #indent - 1)
  local captures = highlight.captures(table.concat(lines, "\n"), "markdown")
  for i, line in ipairs(lines) do
    local marks = {}
    for _, c in ipairs(captures[i - 1] or {}) do
      marks[#marks + 1] = { c[1] + #indent, c[2] == -1 and -1 or c[2] + #indent, c[3] }
    end
    doc:add({ { indent .. line } }, nil, { marks = marks })
  end
end

local event_text = {
  ReadyForReviewEvent = "marked this ready for review",
  ConvertToDraftEvent = "converted this to a draft",
  MergedEvent = "merged this",
  ClosedEvent = "closed this",
  ReopenedEvent = "reopened this",
  AutoMergeEnabledEvent = "enabled auto-merge",
  AddedToMergeQueueEvent = "added this to the merge queue",
  RemovedFromMergeQueueEvent = "removed this from the merge queue",
  ReviewDismissedEvent = "dismissed a review",
}

local review_text = {
  APPROVED = { "approved", "NvimReviewOk" },
  CHANGES_REQUESTED = { "requested changes", "NvimReviewErr" },
  COMMENTED = { "reviewed", "NvimReviewInfo" },
  DISMISSED = { "review dismissed", "NvimReviewDim" },
}

local function activity(doc, s, width)
  local items = s.pr.timelineItems and s.pr.timelineItems.nodes or {}
  local function head(actor, chunks, when)
    local line = { { " " } }
    vim.list_extend(line, avatar.chunks(actor))
    line[#line + 1] = { " " .. (actor and actor.login or "ghost"), "NvimReviewAuthor" }
    local used = 2 + avatar.width() + util.width(actor and actor.login or "ghost")
    for _, chunk in ipairs(chunks) do
      local room = width - used - 6
      local text = util.trunc(chunk[1], math.max(room, 1))
      line[#line + 1] = { text, chunk[2] }
      used = used + util.width(text)
    end
    local age = util.ago(when)
    line[#line + 1] = { string.rep(" ", math.max(1, width - used - util.width(age) - 1)) }
    line[#line + 1] = { age, "NvimReviewDim" }
    return line
  end
  -- The first line of an entry is marked, so that } and { can step by entry.
  local function add_head(line, data)
    doc:add(line, vim.tbl_extend("force", data or {}, { entry = true }))
  end

  local function body(text, data, limit)
    if not text or vim.trim(text) == "" then
      return
    end
    text = text:gsub("<!%-%-.-%-%->", ""):gsub("\r", "")
    if vim.trim(text) == "" then
      return
    end
    local lines = util.wrap(vim.trim(text), width - avatar.width() - 6)
    local shown = math.min(#lines, limit or 12)
    for i = 1, shown do
      doc:add({ { string.rep(" ", avatar.width() + 2) .. lines[i] } }, data)
    end
    if #lines > shown then
      doc:add({ { string.rep(" ", avatar.width() + 2) .. "… " .. (#lines - shown) .. " more lines", "NvimReviewDim" } }, data)
    end
  end

  local i = 1
  local shown = 0
  while i <= #items do
    local item = items[i]
    local kind = item.__typename
    if kind == "PullRequestCommit" then
      local j, first = i, item.commit
      while items[j + 1] and items[j + 1].__typename == "PullRequestCommit" do
        j = j + 1
      end
      local count = j - i + 1
      local author = first.author and (first.author.user or { login = first.author.name }) or nil
      add_head(head(author, {
        { count == 1 and " pushed 1 commit" or (" pushed " .. count .. " commits") },
      }, items[j].commit.committedDate))
      for k = i, j do
        if count <= 4 or k > j - 3 then
          local c = items[k].commit
          doc:add({
            { string.rep(" ", avatar.width() + 2) .. c.abbreviatedOid .. " ", "NvimReviewNumber" },
            { util.trunc(c.messageHeadline or "", width - avatar.width() - 12), "NvimReviewDim" },
          })
        elseif k == i then
          doc:add({ { string.rep(" ", avatar.width() + 2) .. "… " .. (count - 3) .. " earlier", "NvimReviewDim" } })
        end
      end
      i = j
      shown = shown + 1
    elseif kind == "PullRequestReview" then
      local text = review_text[item.state]
      if text then
        local n = item.comments and item.comments.totalCount or 0
        add_head(head(item.author, {
          { " " .. text[1], text[2] },
          { n > 0 and (" · " .. n .. " inline comment" .. (n == 1 and "" or "s")) or "", "NvimReviewDim" },
        }, item.submittedAt))
        body(item.body)
        shown = shown + 1
      end
    elseif kind == "IssueComment" then
      add_head(head(item.author, { { " commented", "NvimReviewDim" } }, item.createdAt), { url = item.url })
      local bot = item.author and (item.author.__typename == "Bot" or item.author.login:find("%[bot%]$"))
      body(item.body, { url = item.url }, bot and 3 or 12)
      shown = shown + 1
    elseif kind == "HeadRefForcePushedEvent" then
      local before = item.beforeCommit and item.beforeCommit.abbreviatedOid or "?"
      local after = item.afterCommit and item.afterCommit.abbreviatedOid or "?"
      add_head(head(item.actor, { { " force-pushed " .. before .. " → " .. after } }, item.createdAt))
      shown = shown + 1
    elseif kind == "ReviewRequestedEvent" then
      local who = item.requestedReviewer
      local name = who and (who.login or (who.slug and "@" .. who.slug)) or "someone"
      add_head(head(item.actor, { { " requested a review from " .. name } }, item.createdAt))
      shown = shown + 1
    elseif event_text[kind] then
      add_head(head(item.actor, { { " " .. event_text[kind] } }, item.createdAt))
      shown = shown + 1
    end
    i = i + 1
  end
  if shown == 0 then
    doc:add({ { " Nothing yet.", "NvimReviewDim" } })
  end
end

--- The stack this pull request belongs to: base branch first, then each pull
--- request in the order they have to merge. Nothing is drawn for a pull
--- request that stands alone.
local function stack_section(doc, s, width)
  local stack = s.stack
  if not stack then
    return
  end
  local viewer = s.viewer and s.viewer.login
  -- Columns are only as wide as this stack needs.
  local number_w, review_w, owed_w = 0, 0, 0
  local everyone = vim.list_extend(vim.list_extend({}, stack.items), stack.forks)
  for i, pr in ipairs(everyone) do
    number_w = math.max(number_w, #tostring(pr.number) + 1)
    review_w = math.max(review_w, util.width((model.review_mark(pr))))
    if i ~= stack.index and viewer and model.review_requested_from(pr, viewer) then
      owed_w = 15
    end
  end
  local fixed = LABEL_W + 1 + 3 + number_w + 2 + (review_w > 0 and review_w + 2 or 0) + 3 + owed_w
  local title_w = math.max(16, math.min(60, width - fixed - 1))
  local first = true
  local function head(text)
    local chunk = label(first and text or "")
    first = false
    return chunk
  end
  doc:add({
    head(("Stack %d/%d"):format(stack.index, #stack.items)),
    { stack.base or "base", "NvimReviewLabel" },
  }, { section = "stack" })
  local function row(pr, marker, marker_hl, current)
    local review, review_hl = model.review_mark(pr)
    local icon, icon_hl = model.checks_icon(model.checks_state(pr))
    local owed = not current and viewer and model.review_requested_from(pr, viewer)
    doc:add({
      head(""),
      { marker .. "  ", marker_hl },
      { util.pad("#" .. pr.number, number_w), "NvimReviewNumber" },
      { "  " .. util.pad(util.trunc(pr.title or "", title_w), title_w), current and "NvimReviewSection" or nil },
      { review_w > 0 and ("  " .. util.pad(review, review_w)) or "", review_hl },
      { "  " .. icon, icon_hl },
      { owed and "  ● your review" or "", "NvimReviewInfo" },
    }, { stack_pr = pr.number, url = pr.url })
  end
  for i, pr in ipairs(stack.items) do
    if i == stack.index then
      row(pr, "▶", "NvimReviewOk", true)
    else
      row(pr, "│", "NvimReviewBorder", false)
    end
  end
  for _, pr in ipairs(stack.forks) do
    row(pr, "├", "NvimReviewBorder", false)
  end
end

function M.render(s)
  local screen = s.screens.overview
  if not screen or not vim.api.nvim_buf_is_valid(screen.buf) then
    return
  end
  local buf = screen.buf
  local win = vim.fn.bufwinid(buf)
  local width = win ~= -1 and vim.api.nvim_win_get_width(win) or vim.o.columns
  local pr = s.pr
  local doc = Doc.new()
  local keep = win ~= -1 and vim.api.nvim_win_get_cursor(win) or nil

  -- Who wants to merge what, and where it stands.
  local state, state_hl, decision, decision_hl = model.status(pr)
  local line = { { " " } }
  if pr.author then
    line[#line + 1] = { pr.author.login, "NvimReviewAuthor" }
    if pr.baseRefName then
      local commits = pr.commits and pr.commits.totalCount
      local verb = pr.state == "MERGED" and " merged %s into " or " wants to merge %s into "
      line[#line + 1] = { verb:format(commits and (commits .. " commit" .. (commits == 1 and "" or "s")) or "changes") }
      line[#line + 1] = { pr.baseRefName, "NvimReviewLabel" }
      line[#line + 1] = { " from " }
      line[#line + 1] = { pr.headRefName or "?", "NvimReviewLabel" }
    end
  end
  local used = 0
  for _, chunk in ipairs(line) do
    used = used + util.width(chunk[1])
  end
  local right = state .. (decision and (" · " .. decision) or "")
  line[#line + 1] = { string.rep(" ", math.max(2, width - used - util.width(right) - 1)) }
  line[#line + 1] = { state, state_hl }
  if decision then
    line[#line + 1] = { " · ", "NvimReviewDim" }
    line[#line + 1] = { decision, decision_hl }
  end
  doc:add(line)
  doc:add({
    { " " .. (pr.repository and pr.repository.nameWithOwner or (s.owner .. "/" .. s.name)), "NvimReviewRepo" },
    { pr.additions and ("   +" .. pr.additions) or "", "NvimReviewAdd" },
    { pr.deletions and (" −" .. pr.deletions) or "", "NvimReviewDel" },
    { pr.createdAt and ("   opened " .. util.ago(pr.createdAt) .. " ago") or "", "NvimReviewDim" },
  })
  rule(doc, width)

  if s.preview and not s.loaded and not s.error then
    doc:add({ { (" As of %s ago. Checking for changes…"):format(util.ago(os.date("!%Y-%m-%dT%H:%M:%SZ", s.preview))), "NvimReviewDim" } })
  end
  if s.error and not s.loaded then
    for _, l in ipairs(util.wrap(s.error, width - 4)) do
      doc:add({ { " " .. l, "NvimReviewErr" } })
    end
    doc:add({ { " Press R to try again.", "NvimReviewDim" } })
  elseif not s.loaded and not s.preview then
    doc:add({ { " Loading…", "NvimReviewDim" } })
  else
    stack_section(doc, s, width)

    -- Reviewers
    local reviewers = {}
    for _, r in ipairs(model.reviewers(pr)) do
      local icon, hl = model.reviewer_icon(r.state)
      local item = {}
      if r.login then
        vim.list_extend(item, avatar.chunks({ login = r.login, avatarUrl = r.avatar }))
        item[#item + 1] = { " " }
      end
      local name = r.login == s.viewer.login and "you" or r.name
      item[#item + 1] = { name, "NvimReviewAuthor" }
      item[#item + 1] = { " " .. icon .. " " .. (r.state == "changes" and "changes requested" or r.state), hl }
      reviewers[#reviewers + 1] = item
    end
    if #reviewers == 0 then
      reviewers = { { { "none", "NvimReviewDim" } } }
    end
    flow(doc, "Reviewers", reviewers, width, { section = "reviewers" })

    -- Checks
    local checks = model.checks(pr)
    s.checks = checks
    if #checks > 0 then
      local passed, total, items = 0, 0, {}
      for _, c in ipairs(checks) do
        if c.state ~= "skip" then
          total = total + 1
          if c.state == "ok" then
            passed = passed + 1
          end
        end
      end
      local limit = 0
      for _, c in ipairs(checks) do
        if c.state ~= "skip" and (c.state ~= "ok" or limit < 12) then
          local icon, hl = model.check_icon(c.state)
          items[#items + 1] = { { icon .. " ", hl }, { util.trunc(c.name, 32), c.state == "ok" and "NvimReviewDim" or hl } }
          limit = limit + 1
        end
      end
      if total > #items then
        items[#items + 1] = { { ("+ %d more passing"):format(total - #items), "NvimReviewDim" } }
      end
      if #items == 0 then
        items = { { { "all skipped", "NvimReviewDim" } } }
      end
      flow(doc, ("Checks %d/%d"):format(passed, total), items, width, { section = "checks" })
    else
      doc:add({ label("Checks"), { "none", "NvimReviewDim" } }, { section = "checks" })
    end

    local branch, branch_hl = model.branch_summary(pr)
    if branch then
      local behind = s.behind or (s.diff and s.diff.behind)
      if behind and behind > 0 then
        branch = ("%d commit%s behind %s"):format(behind, behind == 1 and "" or "s", pr.baseRefName)
          .. (pr.mergeable == "CONFLICTING" and " · conflicts" or " · no conflicts")
      end
      doc:add({ label("Branch"), { branch, branch_hl } })
    end
    local merge, merge_hl = model.merge_summary(pr, checks, require("nvim-review.stack").below(s.stack))
    doc:add({ label("Merge"), { merge, merge_hl } })

    local labels = {}
    for _, l in ipairs(pr.labels and pr.labels.nodes or {}) do
      labels[#labels + 1] = { { l.name, "NvimReviewLabel" } }
    end
    if #labels > 0 then
      flow(doc, "Labels", labels, width)
    end
    local issues = {}
    for _, issue in ipairs(pr.closingIssuesReferences and pr.closingIssuesReferences.nodes or {}) do
      issues[#issues + 1] = { { "#" .. issue.number .. " ", "NvimReviewNumber" }, { util.trunc(issue.title, 50) } }
    end
    if #issues > 0 then
      flow(doc, "Issues", issues, width)
    end
    local open, pending = s:thread_counts()
    if open + pending > 0 then
      local parts = {}
      if open > 0 then
        parts[#parts + 1] = { { open .. " open thread" .. (open == 1 and "" or "s"), "NvimReviewInfo" } }
      end
      if pending > 0 then
        parts[#parts + 1] = { { pending .. " pending comment" .. (pending == 1 and "" or "s") .. " (S to submit)", "NvimReviewPending" } }
      end
      flow(doc, "Review", parts, width)
    end
    rule(doc, width)

    -- Description
    doc:add({ { " Description", "NvimReviewSection" } }, { section = "description" })
    if pr.body and vim.trim(pr.body) ~= "" then
      add_markdown(doc, (pr.body:gsub("\r", "")), math.min(width, 110), " ")
    else
      doc:add({ { " No description.", "NvimReviewDim" } })
    end
    rule(doc, width)

    doc:add({ { " Activity", "NvimReviewSection" } }, { section = "activity" })
    activity(doc, s, width)
  end

  doc:render(buf, view.ns)
  screen.rows = doc.data
  if win ~= -1 then
    vim.wo[win][0].winbar = M.winbar(s, "overview")
    if keep then
      pcall(vim.api.nvim_win_set_cursor, win, { math.min(keep[1], doc:count()), keep[2] })
    end
  end
end

--- A line with nothing on it: blank, a separator, or an empty line of a quote.
local function is_blank(text)
  return text == nil or not text:gsub("─", ""):gsub("^%s*[>%s]*$", ""):find("%S")
end

--- `}` and `{` over the overview: from block to block of the description,
--- from entry to entry of the activity, and from section to section. With
--- counts, in normal, visual and operator-pending mode.
local function paragraph(s, dir)
  return function()
    local lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
    local rows = s.screens.overview.rows or {}
    local last, line = #lines, view.row()
    for _ = 1, vim.v.count1 do
      local i = line + dir
      -- Leave the blank lines the cursor is on or next to, then run to the
      -- next one, or to the first line of an activity entry.
      while i >= 1 and i <= last and is_blank(lines[i]) do
        i = i + dir
      end
      while i >= 1 and i <= last and not is_blank(lines[i]) and not (rows[i] and rows[i].entry) do
        i = i + dir
      end
      line = math.max(1, math.min(last, i))
    end
    if line ~= view.row() then
      if vim.fn.mode() == "n" then
        vim.cmd("normal! m'")
      end
      vim.api.nvim_win_set_cursor(0, { line, 0 })
    end
  end
end

local function actions(s)
  local act = function(name)
    return function()
      require("nvim-review.actions")[name](s)
    end
  end
  return {
    { "diff", { "d", "<Tab>" }, function() s:show("diff") end, "Open the diff", group = "View" },
    { "inbox", "gi", function() require("nvim-review").inbox() end, "Go to the inbox (this pull request stays open)", group = "View" },
    { "browser", "gx", function()
      local data = s.screens.overview.rows[view.row()]
      util.open_url(data and data.url or s.pr.url)
    end, "Open on GitHub", group = "View" },
    { "open_row", "<CR>", function()
      local data = s.screens.overview.rows[view.row()]
      if data and data.stack_pr and data.stack_pr ~= s.number then
        require("nvim-review.session").open({ owner = s.owner, name = s.name }, data.stack_pr, { view = "overview" })
      end
    end, "Open the pull request under the cursor (in the stack list)", group = "View" },
    { "stack_next", "]s", function() require("nvim-review.actions").stack_move(s, 1) end,
      "Stack: the pull request on top of this one", group = "View" },
    { "stack_prev", "[s", function() require("nvim-review.actions").stack_move(s, -1) end,
      "Stack: the pull request this one sits on", group = "View" },
    { "next_paragraph", "}", paragraph(s, 1), "Next block, activity entry or section", mode = { "n", "x", "o" }, group = "View" },
    { "prev_paragraph", "{", paragraph(s, -1), "Previous block, activity entry or section", mode = { "n", "x", "o" }, group = "View" },
    { "next_section", "]]", function()
      local rows = s.screens.overview.rows
      view.jump(rows, vim.api.nvim_buf_line_count(0), 1, function(d) return d and d.section end)
    end, "Next section", group = "View" },
    { "prev_section", "[[", function()
      local rows = s.screens.overview.rows
      view.jump(rows, vim.api.nvim_buf_line_count(0), -1, function(d) return d and d.section end)
    end, "Previous section", group = "View" },
    { "refresh", "R", function() s:refresh({ diff = true, force = true }) end, "Ask GitHub again", group = "View" },
    { "close", "q", function() s:close() end, "Close this pull request", group = "View" },
    { "approve", "A", act("approve"), "Approve", group = "Review" },
    { "submit", "S", act("submit"), "Submit your review…", group = "Review" },
    { "comment", "C", act("comment"), "Comment on the pull request", group = "Review" },
    { "reviewers", "r", act("reviewers"), "Request or re-request reviewers", group = "Review" },
    { "merge", "M", act("merge"), "Merge, auto-merge or merge queue…", group = "Pull request" },
    { "update_branch", "U", act("update_branch"), "Update the branch from its base", group = "Pull request" },
    { "checks", "c", act("checks"), "List checks (rerun failed ones)", group = "Pull request" },
    { "draft", "D", act("toggle_draft"), "Switch between draft and ready", group = "Pull request" },
    { "close_pr", "X", act("close_pr"), "Close or reopen the pull request", group = "Pull request" },
  }
end

function M.attach(s)
  local screen = s.screens.overview
  if not screen or not vim.api.nvim_buf_is_valid(screen.buf) then
    screen = {
      buf = view.buffer(("review://%s/overview"):format(s.key), "nvim-review-overview"),
      render = M.render,
      rows = {},
    }
    s.screens.overview = screen
    view.map(screen.buf, "overview", actions(s))
    vim.api.nvim_create_autocmd("WinResized", {
      buffer = screen.buf,
      callback = function()
        M.render(s)
      end,
    })
  end
  view.show(s.win, screen.buf, {
    statusline = view.hints({
      { "d", "diff" }, { "A", "approve" }, { "S", "submit review" }, { "C", "comment" },
      { "M", "merge…" }, { "c", "checks" }, { "q", "close" }, { "g?", "keys" },
    }),
  })
  M.render(s)
end

return M
