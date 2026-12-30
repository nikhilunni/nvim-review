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

local function cache_key(query, n)
  return table.concat({ config.options.github_host or "github.com", query, tostring(n) }, "\n")
end

--- Load the inbox lists. Each list is one search; a list fetched within the
--- last `cache.inbox` seconds is reused. `opts.force` (the R key) asks GitHub
--- for all of them.
---@param opts? { force?: boolean }
function M.refresh(opts)
  if state.loading then
    return
  end
  local force = opts and opts.force
  local strings = search_strings()
  local fresh, oldest, missing = {}, 0, {}
  for _, key in ipairs(SECTIONS) do
    local id = cache_key(strings[key], strings.n)
    local value, age = nil, nil
    if not force then
      value, age = cache.get("inbox", id)
    end
    if value then
      fresh[key] = value
      oldest = math.max(oldest, age)
    else
      missing[#missing + 1] = key
    end
  end
  if #missing == 0 then
    state.data, state.error, state.partial = fresh, nil, nil
    state.as_of = os.time() - oldest
    render()
    return
  end

  -- Nothing on screen yet: show what the last session saw while this loads.
  if not state.data then
    local placeholder, age = {}, 0
    for _, key in ipairs(SECTIONS) do
      local value, at = cache.load("inbox", cache_key(strings[key], strings.n))
      placeholder[key] = fresh[key] or value
      age = math.max(age, at or 0)
    end
    if next(placeholder) then
      state.data, state.as_of = placeholder, os.time() - age
    end
  end

  state.loading = true
  render()
  local left, failed = #missing, nil
  for _, key in ipairs(missing) do
    local id = cache_key(strings[key], strings.n)
    local function done()
      left = left - 1
      if left > 0 then
        -- Show sections as they arrive on first load.
        if not state.data and not failed then
          state.partial = fresh
        end
      else
        state.loading = false
        state.partial = nil
        if failed then
          state.error = failed
        else
          state.data, state.error = fresh, nil
          state.as_of = os.time() - oldest
        end
      end
      render()
    end
    async.run(function()
      local data = gh.graphql(queries.inbox, { q = strings[key], n = strings.n })
      -- Search can return non-PR nodes as empty tables; drop them.
      fresh[key] = vim.tbl_filter(function(pr)
        return pr.number ~= nil
      end, data.search.nodes or {})
      cache.put("inbox", id, fresh[key])
      cache.save("inbox", id, fresh[key])
      done()
    end, function(err)
      failed = failed or err
      fresh[key] = {}
      done()
    end)
  end
end

--- You just reviewed a pull request. Move it in the lists already held
--- instead of asking GitHub for all of them again: it leaves the review
--- requests and joins the ones you have reviewed. (GitHub's search takes a few
--- seconds to notice, so asking straight away would often be wrong anyway.)
---@param pr table   the pull request as the session knows it
---@param event string  "APPROVE" | "REQUEST_CHANGES" | "COMMENT"
function M.note_review(pr, event, viewer)
  local states = { APPROVE = "APPROVED", REQUEST_CHANGES = "CHANGES_REQUESTED", COMMENT = "COMMENTED" }
  local review = { state = states[event] or "COMMENTED", submittedAt = os.date("!%Y-%m-%dT%H:%M:%SZ"), commit = { oid = pr.headRefOid } }
  local repo = pr.repository and pr.repository.nameWithOwner
  local function same(other)
    return other.number == pr.number and other.repository and other.repository.nameWithOwner == repo
  end
  local own = pr.author and viewer and pr.author.login == viewer.login
  local seen = {}
  local function patch(list, section)
    if seen[list] then
      return
    end
    seen[list] = true
    local found
    for i = #list, 1, -1 do
      if same(list[i]) then
        found = list[i]
        found.viewerLatestReview = review
        found.isReadByViewer = true
        if section == "direct" or section == "team" then
          table.remove(list, i)
        end
      end
    end
    return found
  end
  -- Every scope held in memory, not only the one on screen.
  for _, scope in ipairs({ state.repo or false, state.home or false, false }) do
    local strings = search_strings(scope)
    local moved
    for _, key in ipairs(SECTIONS) do
      local list = cache.peek("inbox", cache_key(strings[key], strings.n))
      if list then
        moved = patch(list, key) or moved
      end
    end
    local reviewed = cache.peek("inbox", cache_key(strings.reviewed, strings.n))
    if moved and reviewed and not own then
      local present = false
      for _, other in ipairs(reviewed) do
        present = present or same(other)
      end
      if not present then
        table.insert(reviewed, 1, moved)
      end
    end
  end
  if state.data then
    for _, key in ipairs(SECTIONS) do
      if state.data[key] then
        patch(state.data[key], key)
      end
    end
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

function M.close()
  if #vim.api.nvim_list_tabpages() > 1 then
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
  M.refresh()
end

return M
