-- Small derivations over the raw GitHub data that several screens share.
local M = {}

--- "SUCCESS" | "FAILURE" | "PENDING" | nil for a PR's latest commit.
function M.checks_state(pr)
  local node = pr.commits and pr.commits.nodes and pr.commits.nodes[1]
  local rollup = node and node.commit and node.commit.statusCheckRollup
  local state = rollup and rollup.state
  if state == "ERROR" then
    return "FAILURE"
  elseif state == "EXPECTED" then
    return "PENDING"
  end
  return state
end

--- Icon and highlight for a checks state.
function M.checks_icon(state)
  if state == "SUCCESS" then
    return "✓", "NvimReviewOk"
  elseif state == "FAILURE" then
    return "✗", "NvimReviewErr"
  elseif state == "PENDING" then
    return "⟳", "NvimReviewWarn"
  end
  return "·", "NvimReviewDim"
end

--- One entry per check on the head commit:
--- { name, state = "ok"|"fail"|"run"|"skip", required, url, run_id, job_id }
function M.checks(pr)
  local out = {}
  local node = pr.checks and pr.checks.nodes and pr.checks.nodes[1]
  local rollup = node and node.commit and node.commit.statusCheckRollup
  for _, c in ipairs(rollup and rollup.contexts and rollup.contexts.nodes or {}) do
    local entry
    if c.__typename == "CheckRun" then
      local state = "run"
      if c.status == "COMPLETED" then
        local conclusion = c.conclusion
        if conclusion == "SUCCESS" then
          state = "ok"
        elseif conclusion == "SKIPPED" or conclusion == "NEUTRAL" then
          state = "skip"
        else
          state = "fail"
        end
      end
      local run = c.checkSuite and c.checkSuite.workflowRun
      entry = {
        name = c.name,
        workflow = run and run.workflow and run.workflow.name,
        state = state,
        required = c.isRequired,
        url = c.detailsUrl,
        run_id = run and run.databaseId,
        job_id = c.databaseId,
      }
    elseif c.__typename == "StatusContext" then
      local map = { SUCCESS = "ok", FAILURE = "fail", ERROR = "fail", PENDING = "run", EXPECTED = "run" }
      entry = { name = c.context, state = map[c.state] or "run", required = c.isRequired, url = c.targetUrl }
    end
    if entry then
      out[#out + 1] = entry
    end
  end
  local rank = { fail = 1, run = 2, ok = 3, skip = 4 }
  table.sort(out, function(a, b)
    if rank[a.state] ~= rank[b.state] then
      return rank[a.state] < rank[b.state]
    end
    return a.name < b.name
  end)
  return out
end

function M.check_icon(state)
  if state == "ok" then
    return "✓", "NvimReviewOk"
  elseif state == "fail" then
    return "✗", "NvimReviewErr"
  elseif state == "run" then
    return "⟳", "NvimReviewWarn"
  end
  return "–", "NvimReviewDim"
end

--- Everyone asked to review or who has reviewed:
--- { name, login?, team?, avatar?, state = "requested"|"approved"|"changes"|"commented"|"dismissed" }
function M.reviewers(pr)
  local out, seen = {}, {}
  local states = {
    APPROVED = "approved",
    CHANGES_REQUESTED = "changes",
    COMMENTED = "commented",
    DISMISSED = "dismissed",
  }
  for _, r in ipairs(pr.latestOpinionatedReviews and pr.latestOpinionatedReviews.nodes or {}) do
    if r.author and not seen[r.author.login] then
      seen[r.author.login] = true
      out[#out + 1] = {
        name = r.author.login,
        login = r.author.login,
        avatar = r.author.avatarUrl,
        state = states[r.state] or "commented",
      }
    end
  end
  for _, req in ipairs(pr.reviewRequests and pr.reviewRequests.nodes or {}) do
    local who = req.requestedReviewer
    if who then
      if who.__typename == "Team" then
        out[#out + 1] = { name = "@" .. who.slug, team = who.slug, state = "requested" }
      elseif who.login then
        -- A fresh request supersedes an older review by the same person.
        local replaced = false
        for _, existing in ipairs(out) do
          if existing.login == who.login then
            existing.state, replaced = "requested", true
          end
        end
        if not replaced then
          out[#out + 1] = { name = who.login, login = who.login, avatar = who.avatarUrl, state = "requested" }
        end
      end
    end
  end
  return out
end

function M.reviewer_icon(state)
  if state == "approved" then
    return "✓", "NvimReviewOk"
  elseif state == "changes" then
    return "✗", "NvimReviewErr"
  elseif state == "commented" then
    return "●", "NvimReviewInfo"
  elseif state == "dismissed" then
    return "–", "NvimReviewDim"
  end
  return "○", "NvimReviewWarn"
end

local decisions = {
  APPROVED = { "Approved", "NvimReviewOk" },
  CHANGES_REQUESTED = { "Changes requested", "NvimReviewErr" },
  REVIEW_REQUIRED = { "Review required", "NvimReviewWarn" },
}

--- Text and highlight for the PR's state and its review decision.
function M.status(pr)
  local state, hl
  if pr.state == "MERGED" then
    state, hl = "Merged", "NvimReviewInfo"
  elseif pr.state == "CLOSED" then
    state, hl = "Closed", "NvimReviewErr"
  elseif pr.isDraft then
    state, hl = "Draft", "NvimReviewDim"
  else
    state, hl = "Open", "NvimReviewOk"
  end
  local decision = pr.state == "OPEN" and decisions[pr.reviewDecision] or nil
  return state, hl, decision and decision[1], decision and decision[2]
end

--- "approved" | "changes" | "none": where a pull request's reviews stand.
--- GitHub only reports a decision in repositories that require reviews, so
--- elsewhere this goes by each reviewer's latest review.
function M.review_state(pr)
  if pr.reviewDecision == "APPROVED" then
    return "approved"
  elseif pr.reviewDecision == "CHANGES_REQUESTED" then
    return "changes"
  elseif pr.reviewDecision == "REVIEW_REQUIRED" then
    return "none"
  end
  local approved = false
  for _, review in ipairs(pr.latestOpinionatedReviews and pr.latestOpinionatedReviews.nodes or {}) do
    if review.state == "CHANGES_REQUESTED" then
      return "changes"
    elseif review.state == "APPROVED" then
      approved = true
    end
  end
  return approved and "approved" or "none"
end

--- Short review state for a row in a list of pull requests.
function M.review_mark(pr)
  if pr.isDraft then
    return "draft", "NvimReviewDim"
  elseif pr.reviewDecision == "APPROVED" then
    return "✓ approved", "NvimReviewOk"
  elseif pr.reviewDecision == "CHANGES_REQUESTED" then
    return "✗ changes requested", "NvimReviewErr"
  elseif pr.reviewDecision == "REVIEW_REQUIRED" then
    return "○ review required", "NvimReviewWarn"
  end
  return "", "NvimReviewDim"
end

--- Is a review from `login` still requested on this pull request?
function M.review_requested_from(pr, login)
  for _, node in ipairs(pr.reviewRequests and pr.reviewRequests.nodes or {}) do
    local who = node.requestedReviewer
    if who and who.login and who.login == login then
      return true
    end
  end
  return false
end

--- A sentence on what stands between the PR and merging.
---@param below? table  the pull request this one is stacked on, if any
function M.merge_summary(pr, checks, below)
  if pr.state == "MERGED" then
    return "Merged", "NvimReviewInfo"
  elseif pr.state == "CLOSED" then
    return "Closed without merging", "NvimReviewDim"
  end
  if pr.isInMergeQueue then
    local entry = pr.mergeQueueEntry
    return "In the merge queue" .. (entry and entry.position and (", position " .. entry.position) or ""), "NvimReviewInfo"
  end
  local reasons = {}
  if below then
    reasons[#reasons + 1] = ("#%d below it has to merge first"):format(below.number)
  end
  if pr.isDraft then
    reasons[#reasons + 1] = "still a draft"
  end
  if pr.mergeable == "CONFLICTING" then
    reasons[#reasons + 1] = "has conflicts"
  end
  if pr.reviewDecision == "REVIEW_REQUIRED" then
    reasons[#reasons + 1] = "approval required"
  elseif pr.reviewDecision == "CHANGES_REQUESTED" then
    reasons[#reasons + 1] = "changes requested"
  end
  local failing, running = 0, 0
  for _, c in ipairs(checks or {}) do
    if c.required and c.state == "fail" then
      failing = failing + 1
    elseif c.required and c.state == "run" then
      running = running + 1
    end
  end
  if failing > 0 then
    reasons[#reasons + 1] = failing .. " required check" .. (failing == 1 and "" or "s") .. " failing"
  end
  if running > 0 then
    reasons[#reasons + 1] = running .. " required check" .. (running == 1 and "" or "s") .. " running"
  end
  if pr.mergeStateStatus == "BEHIND" then
    reasons[#reasons + 1] = "branch is behind " .. (pr.baseRefName or "base")
  end
  local auto = pr.autoMergeRequest and "  (auto-merge on)" or ""
  if #reasons == 0 then
    if pr.mergeStateStatus == "CLEAN" or pr.mergeStateStatus == "UNSTABLE" or pr.mergeStateStatus == "HAS_HOOKS" then
      return "Ready to merge" .. auto, "NvimReviewOk"
    elseif pr.mergeStateStatus == "BLOCKED" then
      return "Blocked by branch rules" .. auto, "NvimReviewWarn"
    end
    return "Merge state not known yet" .. auto, "NvimReviewDim"
  end
  return "Blocked: " .. table.concat(reasons, ", ") .. auto, "NvimReviewWarn"
end

function M.branch_summary(pr)
  if pr.state ~= "OPEN" then
    return nil
  end
  local base = pr.baseRefName or "base"
  if pr.mergeable == "CONFLICTING" then
    return "Conflicts with " .. base, "NvimReviewErr"
  elseif pr.mergeStateStatus == "BEHIND" then
    return "Behind " .. base .. " · no conflicts", "NvimReviewWarn"
  elseif pr.mergeable == "MERGEABLE" then
    return "No conflicts with " .. base, "NvimReviewOk"
  end
  return "Checking for conflicts…", "NvimReviewDim"
end

function M.key(owner, name, number)
  return ("%s/%s#%d"):format(owner, name, number)
end

return M
