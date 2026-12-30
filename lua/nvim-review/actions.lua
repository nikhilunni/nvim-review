-- Things a reviewer does to a pull request. Each one says what it will do
-- before it writes anything to GitHub.
local async = require("nvim-review.async")
local config = require("nvim-review.config")
local gh = require("nvim-review.gh.client")
local model = require("nvim-review.model")
local mutations = require("nvim-review.gh.mutations")
local queries = require("nvim-review.gh.queries")
local util = require("nvim-review.util")
local view = require("nvim-review.ui.view")
local Doc = require("nvim-review.ui.doc")

local M = {}

local function compose()
  return require("nvim-review.ui.compose")
end

local function write(s, what, fn, scope)
  compose().write(s, what, fn, scope)
end

local function loaded(s)
  if not s.loaded then
    util.notify("Still loading the pull request; try again in a moment.")
    return false
  end
  return true
end

-- ────────────────────────────────────────────────────────────── threads ──

function M.reply(s, thread)
  if thread.viewerCanReply == false then
    util.warn("You cannot reply to this thread.")
    return
  end
  compose().reply(s, thread)
end

function M.toggle_resolved(s, thread)
  local want = not thread.isResolved
  if want and thread.viewerCanResolve == false or not want and thread.viewerCanUnresolve == false then
    util.warn("You do not have permission to " .. (want and "resolve" or "unresolve") .. " this thread.")
    return
  end
  -- Show the result immediately; the reload confirms it.
  thread.isResolved = want
  s.thread_open[thread.id] = nil
  s:redraw()
  write(s, want and "resolve the thread" or "unresolve the thread", function()
    mutations.set_resolved(thread, want)
  end, "threads")
end

local function own_comment(s, thread, comment)
  if comment and comment.viewerDidAuthor then
    return comment
  end
  local nodes = thread.comments.nodes
  for i = #nodes, 1, -1 do
    if nodes[i].viewerDidAuthor then
      return nodes[i]
    end
  end
end

function M.edit_comment(s, thread, comment)
  local mine = own_comment(s, thread, comment)
  if not mine then
    util.notify("None of the comments in this thread are yours to edit.")
    return
  end
  compose().edit(s, mine)
end

function M.delete_comment(s, thread, comment)
  local mine = own_comment(s, thread, comment)
  if not mine then
    util.notify("None of the comments in this thread are yours to delete.")
    return
  end
  local preview = util.trunc((mine.body or ""):gsub("%s+", " "), 60)
  util.confirm(('Delete your comment "%s"?'):format(preview), function()
    write(s, "delete the comment", function()
      mutations.delete_comment(mine)
      util.notify("Comment deleted.")
    end, "threads")
  end)
end

function M.react(s, thread, comment)
  comment = comment or thread.comments.nodes[#thread.comments.nodes]
  local choices = {
    { "THUMBS_UP", "👍" }, { "THUMBS_DOWN", "👎" }, { "HEART", "❤️" }, { "HOORAY", "🎉" },
    { "ROCKET", "🚀" }, { "EYES", "👀" }, { "LAUGH", "😄" }, { "CONFUSED", "😕" },
  }
  local mine = {}
  for _, group in ipairs(comment.reactionGroups or {}) do
    mine[group.content] = group.viewerHasReacted
  end
  vim.ui.select(choices, {
    prompt = "React to " .. (comment.author and comment.author.login or "ghost") .. "'s comment",
    format_item = function(item)
      return item[2] .. (mine[item[1]] and "  (remove)" or "")
    end,
  }, function(choice)
    if choice then
      write(s, "update the reaction", function()
        mutations.set_reaction(comment.id, choice[1], not mine[choice[1]])
      end, "threads")
    end
  end)
end

--- Show a thread in its own window, for reading long threads from a real file.
function M.show_thread(s, thread)
  local thread_ui = require("nvim-review.ui.thread")
  local lines = thread_ui.lines(thread, {
    width = math.min(config.options.thread_width, vim.o.columns - 8),
    viewer = s.viewer and s.viewer.login,
    open = true,
    hints = "r reply · x resolve · e edit · q close",
  })
  local doc = Doc.new()
  for _, line in ipairs(lines) do
    doc:add(line)
  end
  local buf, _, close = view.float(doc, { title = " " .. thread.path .. (thread.line and (":" .. thread.line) or "") .. " " })
  local function then_close(fn)
    return function()
      close()
      fn(s, thread)
    end
  end
  vim.keymap.set("n", "r", then_close(M.reply), { buffer = buf, nowait = true })
  vim.keymap.set("n", "x", then_close(M.toggle_resolved), { buffer = buf, nowait = true })
  vim.keymap.set("n", "e", then_close(M.edit_comment), { buffer = buf, nowait = true })
end

-- ─────────────────────────────────────────────────────────────── review ──

function M.toggle_viewed(s, file)
  if not s.diff or s.diff.range then
    util.notify("Files can be marked reviewed only while all commits are shown.")
    return
  end
  local want = not file.viewed
  file.viewed = want
  file.changed_since_viewed = false
  file.collapsed = want
  s:redraw()
  async.run(function()
    mutations.set_viewed(s, file.path, want)
  end, function(err)
    file.viewed = not want
    file.collapsed = false
    s:redraw()
    util.err("Could not update the reviewed mark: " .. err)
  end)
end

local event_names = {
  APPROVE = "Approve",
  REQUEST_CHANGES = "Request changes",
  COMMENT = "Comment",
}

local function do_submit(s, event, body)
  local pending = select(2, s:thread_counts())
  local function done()
    util.notify(("Review submitted on #%d: %s%s."):format(s.number, event_names[event]:lower(),
      pending > 0 and (" with " .. pending .. " comment" .. (pending == 1 and "" or "s")) or ""))
  end
  if config.options.after_submit ~= "inbox" then
    write(s, "submit the review", function()
      mutations.submit_review(s, event, body)
      s.pending_review = nil
      done()
      require("nvim-review.ui.inbox").note_review(s.pr, event, s.viewer)
    end)
    return
  end
  async.run(function()
    mutations.submit_review(s, event, body)
    s.pending_review = nil
    done()
    -- The review is on GitHub. Whatever happens from here on is tidying up,
    -- and must not be reported as a failure to submit.
    local ok, err = xpcall(function()
      local inbox = require("nvim-review.ui.inbox")
      -- The inbox moves the pull request itself; no need to ask GitHub again.
      inbox.note_review(s.pr, event, s.viewer)
      -- Show the inbox first, then close: if anything goes wrong you are
      -- still somewhere sensible.
      inbox.open()
      s:close()
      inbox.open()
    end, debug.traceback)
    if not ok then
      util.log("ERROR", err)
      util.warn("Your review was submitted, but going back to the inbox failed. :Review opens it; :Review log has the details.")
    end
  end, function(err)
    util.err(("Could not submit the review: %s"):format(err))
    s:refresh()
  end)
end

function M.approve(s)
  if not loaded(s) then
    return
  end
  local pending = select(2, s:thread_counts())
  local extra = pending > 0 and (" and send your %d pending comment%s"):format(pending, pending == 1 and "" or "s") or ""
  util.confirm(("Approve #%d%s?"):format(s.number, extra), function()
    do_submit(s, "APPROVE", "")
  end)
end

--- The submit dialog: an optional summary, then one key to choose the verdict.
function M.submit(s)
  if not loaded(s) then
    return
  end
  local pending = select(2, s:thread_counts())
  local reviewed, total = 0, #(s.files or {})
  for _, f in ipairs(s.files or {}) do
    reviewed = reviewed + (f.viewed and 1 or 0)
  end
  local drafts = compose().draft_count(s)
  local own = s.pr.author and s.viewer and s.pr.author.login == s.viewer.login

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].filetype = "markdown"
  local width = math.min(76, vim.o.columns - 6)
  local info = ("%d pending comment%s"):format(pending, pending == 1 and "" or "s")
  if total > 0 then
    info = info .. (" · %d/%d files reviewed"):format(reviewed, total)
  end
  if drafts > 0 then
    info = info .. (" · %d unsent draft%s"):format(drafts, drafts == 1 and "" or "s")
  end
  local keys = own and " c comment · p preview pending · x discard · i write a summary · q cancel "
    or " a approve · r request changes · c comment · p preview · x discard · i summary · q cancel "
  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    width = width,
    height = 6,
    row = math.floor((vim.o.lines - 8) / 2),
    col = math.floor((vim.o.columns - width) / 2),
    style = "minimal",
    border = "rounded",
    title = (" Submit review · #%d · %s "):format(s.number, info),
    footer = util.trunc(keys, width),
    footer_pos = "left",
  })
  vim.wo[win].wrap = true
  vim.wo[win].winhighlight = "FloatBorder:NvimReviewBorder"

  local function close()
    vim.cmd("stopinsert")
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_close(win, true)
    end
  end
  local function body()
    return vim.trim(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n"))
  end
  local function send(event)
    return function()
      local text = body()
      if event == "REQUEST_CHANGES" and text == "" and pending == 0 then
        util.notify("Requesting changes needs a summary or at least one comment. Press i to write one.")
        return
      end
      if event == "COMMENT" and text == "" and pending == 0 then
        util.notify("There is nothing to send: no summary and no pending comments.")
        return
      end
      local function go()
        close()
        do_submit(s, event, text)
      end
      if drafts > 0 then
        util.confirm(("You have %d unsent draft%s that will not be included. Submit anyway?"):format(
          drafts, drafts == 1 and "" or "s"), go)
      else
        go()
      end
    end
  end
  local function map(lhs, fn)
    vim.keymap.set("n", lhs, fn, { buffer = buf, nowait = true, silent = true })
  end
  if not own then
    map("a", send("APPROVE"))
    map("r", send("REQUEST_CHANGES"))
  end
  map("c", send("COMMENT"))
  map("p", function()
    local doc = Doc.new()
    local thread_ui = require("nvim-review.ui.thread")
    for _, t in ipairs(s.threads) do
      for _, c in ipairs(t.comments.nodes) do
        if c.state == "PENDING" then
          doc:add({ { " " .. t.path .. (t.line and (":" .. t.line) or ""), "NvimReviewPath" } })
          for _, line in ipairs(thread_ui.lines(t, { width = 78, viewer = s.viewer.login, open = true })) do
            doc:add(line)
          end
          doc:blank()
          break
        end
      end
    end
    if doc:count() == 0 then
      doc:add({ { " No pending comments.", "NvimReviewDim" } })
    end
    view.float(doc, { title = " Pending comments " })
  end)
  map("x", function()
    if not s.pending_review then
      util.notify("There is no pending review to discard.")
      return
    end
    util.confirm(("Discard your pending review and its %d comment%s? This cannot be undone."):format(
      pending, pending == 1 and "" or "s"), function()
      close()
      write(s, "discard the review", function()
        mutations.discard_review(s)
        s.pending_review = nil
        util.notify("Pending review discarded.")
      end)
    end)
  end)
  map("q", close)
  map("<Esc>", close)
  vim.keymap.set({ "n", "i" }, "<C-c>", close, { buffer = buf, nowait = true })
end

function M.comment(s)
  if loaded(s) then
    compose().pr_comment(s)
  end
end

-- ───────────────────────────────────────────────────────── pull request ──

local method_names = { SQUASH = "Squash and merge", MERGE = "Create a merge commit", REBASE = "Rebase and merge" }

function M.merge(s)
  if not loaded(s) then
    return
  end
  local pr, repo = s.pr, s.repo
  if pr.state ~= "OPEN" then
    util.notify("This pull request is " .. pr.state:lower() .. ".")
    return
  end
  async.run(function()
    local queue = gh.graphql(queries.merge_queue, { owner = s.owner, name = s.name, branch = pr.baseRefName })
    local has_queue = queue.repository and queue.repository.mergeQueue ~= nil
    local options = {}
    local function add(text, what, fn)
      options[#options + 1] = { text = text, what = what, fn = fn }
    end
    if pr.isInMergeQueue then
      add("Remove from the merge queue", "remove the pull request from the merge queue", function()
        mutations.set_queued(s, false)
      end)
    elseif has_queue then
      add("Add to the merge queue", "add the pull request to the merge queue", function()
        mutations.set_queued(s, true)
      end)
    else
      local methods = {}
      if repo.squashMergeAllowed then
        methods[#methods + 1] = "SQUASH"
      end
      if repo.mergeCommitAllowed then
        methods[#methods + 1] = "MERGE"
      end
      if repo.rebaseMergeAllowed then
        methods[#methods + 1] = "REBASE"
      end
      local preferred = config.options.merge_method and config.options.merge_method:upper() or repo.viewerDefaultMergeMethod
      table.sort(methods, function(a, b)
        return (a == preferred and 0 or 1) < (b == preferred and 0 or 1)
      end)
      for _, method in ipairs(methods) do
        add(method_names[method] .. " now", method_names[method]:lower(), function()
          mutations.merge(s, method)
        end)
      end
      if pr.autoMergeRequest then
        add("Turn off auto-merge", "turn off auto-merge", function()
          mutations.set_auto_merge(s, nil)
        end)
      elseif repo.autoMergeAllowed and pr.viewerCanEnableAutoMerge then
        for _, method in ipairs(methods) do
          add("Auto-merge when ready (" .. method_names[method]:lower() .. ")",
            "turn on auto-merge (" .. method_names[method]:lower() .. ")", function()
              mutations.set_auto_merge(s, method)
            end)
        end
      end
    end
    if #options == 0 then
      util.warn("This repository does not allow you to merge this pull request.")
      return
    end
    local state = model.merge_summary(pr, s.checks or model.checks(pr))
    vim.ui.select(options, {
      prompt = ("#%d · %s"):format(s.number, state),
      format_item = function(o)
        return o.text
      end,
    }, function(choice)
      if not choice then
        return
      end
      util.confirm(("%s for #%d into %s?"):format(choice.text, s.number, pr.baseRefName), function()
        write(s, choice.what, function()
          choice.fn()
          util.notify("Done: " .. choice.what .. ".")
        end)
      end)
    end)
  end)
end

--- Go one step along the stack: dir -1 toward the base, +1 away from it.
--- Opens on the screen you are on, so a stack can be reviewed diff by diff.
function M.stack_move(s, dir)
  if not s.stack_loaded then
    util.notify("Still looking for stacked pull requests. Try again in a moment.")
    return
  end
  local stack = require("nvim-review.stack")
  local targets = stack.neighbours(s.stack, dir)
  local view = s.view or "overview"
  local function go(pr)
    require("nvim-review.session").open({ owner = s.owner, name = s.name }, pr.number, { view = view })
  end
  if #targets == 0 then
    if not s.stack then
      util.notify(("#%d is not part of a stack."):format(s.number))
    elseif dir < 0 then
      util.notify(("#%d is the bottom of the stack; it merges into %s."):format(s.number, s.stack.base or "the base branch"))
    else
      util.notify(("#%d is the top of the stack."):format(s.number))
    end
  elseif #targets == 1 then
    go(targets[1])
  else
    vim.ui.select(targets, {
      prompt = ("The stack branches after #%d"):format(s.number),
      format_item = function(pr)
        return ("#%d  %s"):format(pr.number, pr.title or "")
      end,
    }, function(choice)
      if choice then
        go(choice)
      end
    end)
  end
end

function M.update_branch(s)
  if not loaded(s) then
    return
  end
  if s.behind == 0 then
    util.notify(("%s already has everything from %s."):format(s.pr.headRefName, s.pr.baseRefName))
    return
  end
  if s.behind == nil and s.pr.viewerCanUpdateBranch == false then
    util.notify("The branch is already up to date, or you cannot update it.")
    return
  end
  util.confirm(("Update %s with the latest %s? This adds a merge commit to the pull request."):format(
    s.pr.headRefName, s.pr.baseRefName), function()
    write(s, "update the branch", function()
      mutations.update_branch(s)
      util.notify("Branch update requested.")
    end)
  end)
end

function M.reviewers(s)
  if not loaded(s) then
    return
  end
  local current = model.reviewers(s.pr)
  vim.ui.input({ prompt = "Request a review from (login, part of a name, or empty to re-request): " }, function(input)
    if input == nil then
      return
    end
    async.run(function()
      local items = {}
      if vim.trim(input) == "" then
        for _, r in ipairs(current) do
          if r.login and r.state ~= "requested" and r.login ~= s.viewer.login then
            items[#items + 1] = { login = r.login, text = r.login .. "  (re-request; last: " .. r.state .. ")" }
          end
        end
      else
        local data = gh.graphql(queries.assignable, { owner = s.owner, name = s.name, q = vim.trim(input) })
        for _, u in ipairs(data.repository.assignableUsers.nodes or {}) do
          if u.login ~= (s.pr.author and s.pr.author.login) then
            items[#items + 1] = { login = u.login, text = u.login .. (u.name and ("  " .. u.name) or "") }
          end
        end
      end
      if #items == 0 then
        util.notify("Nobody matched.")
        return
      end
      vim.ui.select(items, {
        prompt = "Request a review from",
        format_item = function(i)
          return i.text
        end,
      }, function(choice)
        if choice then
          write(s, "request the review", function()
            mutations.request_reviewers(s, { choice.login })
            util.notify("Review requested from " .. choice.login .. ".")
          end)
        end
      end)
    end)
  end)
end

function M.checks(s)
  if not loaded(s) then
    return
  end
  local checks = model.checks(s.pr)
  if #checks == 0 then
    util.notify("This pull request has no checks.")
    return
  end
  local doc = Doc.new()
  local failed_runs = {}
  for _, c in ipairs(checks) do
    local icon, hl = model.check_icon(c.state)
    doc:add({
      { " " .. icon .. " ", hl },
      { util.pad(c.name, 48), c.state == "skip" and "NvimReviewDim" or nil },
      { util.pad(c.workflow or "", 30), "NvimReviewDim" },
      { c.required and "required" or "", "NvimReviewDim" },
    }, c)
    if c.state == "fail" and c.run_id then
      failed_runs[c.run_id] = true
    end
  end
  local buf, win, close = view.float(doc, {
    title = (" Checks · #%d "):format(s.number),
    footer = " <CR> open in browser · r rerun failed jobs · q close ",
    cursorline = true,
  })
  vim.keymap.set("n", "<CR>", function()
    local c = doc.data[vim.api.nvim_win_get_cursor(win)[1]]
    if c and c.url then
      util.open_url(c.url)
    end
  end, { buffer = buf, nowait = true })
  vim.keymap.set("n", "r", function()
    local runs = vim.tbl_keys(failed_runs)
    if #runs == 0 then
      util.notify("No failed workflow runs to rerun.")
      return
    end
    close()
    util.confirm(("Rerun the failed jobs of %d workflow run%s?"):format(#runs, #runs == 1 and "" or "s"), function()
      write(s, "rerun the checks", function()
        for _, run in ipairs(runs) do
          mutations.rerun_failed(s, run)
        end
        util.notify("Rerun requested.")
      end)
    end)
  end, { buffer = buf, nowait = true })
end

function M.toggle_draft(s)
  if not loaded(s) then
    return
  end
  local to_draft = not s.pr.isDraft
  util.confirm(to_draft and ("Convert #%d back to a draft?"):format(s.number)
    or ("Mark #%d as ready for review?"):format(s.number), function()
    write(s, "change the draft state", function()
      mutations.set_draft(s, to_draft)
    end)
  end)
end

function M.close_pr(s)
  if not loaded(s) then
    return
  end
  if s.pr.state == "MERGED" then
    util.notify("This pull request is merged.")
    return
  end
  local reopen = s.pr.state == "CLOSED"
  util.confirm(reopen and ("Reopen #%d?"):format(s.number) or ("Close #%d without merging?"):format(s.number), function()
    write(s, reopen and "reopen the pull request" or "close the pull request", function()
      mutations.set_open(s, reopen)
    end)
  end)
end

--- Narrow the diff to a run of commits.
function M.pick_commits(s)
  if not loaded(s) then
    return
  end
  local diffdata = require("nvim-review.diffdata")
  async.run(function()
    local commits = gh.paginate(queries.commits, s:vars(), function(d)
      return d.repository.pullRequest.commits
    end)
    local items = { { all = true } }
    for i = #commits, 1, -1 do
      items[#items + 1] = { index = i, commit = commits[i].commit }
    end
    if s.pr.viewerLatestReview and s.pr.viewerLatestReview.commit then
      local reviewed = s.pr.viewerLatestReview.commit.oid
      if reviewed ~= s.pr.headRefOid then
        table.insert(items, 2, { since = reviewed })
      end
    end
    vim.ui.select(items, {
      prompt = "Show",
      format_item = function(item)
        if item.all then
          return ("All %d commits"):format(#commits)
        elseif item.since then
          return "Changes since your last review"
        end
        local c = item.commit
        return ("%s  %s  (%s)"):format(c.abbreviatedOid, util.trunc(c.messageHeadline or "", 60), util.ago(c.committedDate))
      end,
    }, function(choice)
      if not choice then
        return
      end
      if choice.all then
        diffdata.load(s)
      elseif choice.since then
        diffdata.load(s, { base = choice.since, head = s.pr.headRefOid, label = "since your last review" })
      else
        local c = choice.commit
        diffdata.load(s, { base = c.oid .. "^", head = c.oid, label = c.abbreviatedOid .. " " .. util.trunc(c.messageHeadline or "", 40) })
      end
    end)
  end)
end

return M
