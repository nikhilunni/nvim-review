-- Writes to GitHub. Every function here must be called inside async.run.
local gh = require("nvim-review.gh.client")

local M = {}

--- Run `mutation name(input: NameInput!) { selection }`.
local function mutate(name, input, selection)
  local type_name = name:sub(1, 1):upper() .. name:sub(2) .. "Input"
  local query = ("mutation($input: %s!) { %s(input: $input) { %s } }"):format(type_name, name, selection or "clientMutationId")
  return gh.graphql(query, { input = input })[name]
end
M.mutate = mutate

local function repo_path(s, rest)
  return ("repos/%s/%s/%s"):format(s.owner, s.name, rest)
end

--- The viewer's pending review id, creating an empty pending review if needed.
function M.ensure_pending(s)
  if s.pending_review then
    return s.pending_review.id
  end
  local result = mutate("addPullRequestReview", {
    pullRequestId = s.pr.id,
    commitOID = s.pr.headRefOid,
  }, "pullRequestReview { id }")
  s.pending_review = { id = result.pullRequestReview.id }
  return s.pending_review.id
end

---@param target { path: string, line?: integer, side?: "L"|"R", start_line?: integer, start_side?: "L"|"R", whole_file?: boolean }
local function thread_input(s, target, body)
  local sides = { L = "LEFT", R = "RIGHT" }
  local input = { pullRequestId = s.pr.id, path = target.path, body = body }
  if target.whole_file then
    input.subjectType = "FILE"
  else
    input.line = target.line
    input.side = sides[target.side or "R"]
    if target.start_line and target.start_line ~= target.line then
      input.startLine = target.start_line
      input.startSide = sides[target.start_side or target.side or "R"]
    end
  end
  return input
end

--- Add a comment thread to the viewer's pending review.
function M.add_thread_to_review(s, target, body)
  local input = thread_input(s, target, body)
  input.pullRequestReviewId = M.ensure_pending(s)
  return mutate("addPullRequestReviewThread", input, "thread { id }")
end

--- Post a comment thread right away. Returns false when a pending review
--- exists, because GitHub then only accepts comments into that review.
function M.add_thread_now(s, target, body)
  if s.pending_review then
    return false
  end
  local review = mutate("addPullRequestReview", {
    pullRequestId = s.pr.id,
    commitOID = s.pr.headRefOid,
    event = "COMMENT",
    threads = { (function()
      local input = thread_input(s, target, body)
      input.pullRequestId = nil
      input.subjectType = nil
      return input
    end)() },
  }, "pullRequestReview { id }")
  return review ~= nil
end

function M.add_file_thread_now(s, target, body)
  return gh.rest("POST", repo_path(s, ("pulls/%d/comments"):format(s.number)), {
    body = body,
    commit_id = s.pr.headRefOid,
    path = target.path,
    subject_type = "file",
  })
end

--- Reply inside the pending review.
function M.reply_in_review(s, thread, body)
  return mutate("addPullRequestReviewThreadReply", {
    pullRequestReviewThreadId = thread.id,
    pullRequestReviewId = M.ensure_pending(s),
    body = body,
  }, "comment { id }")
end

--- Reply right away.
function M.reply_now(s, thread, body)
  local first = thread.comments.nodes[1]
  return gh.rest("POST", repo_path(s, ("pulls/%d/comments/%d/replies"):format(s.number, first.databaseId)), { body = body })
end

function M.edit_comment(comment, body)
  return mutate("updatePullRequestReviewComment", { pullRequestReviewCommentId = comment.id, body = body }, "pullRequestReviewComment { id }")
end

function M.delete_comment(comment)
  return mutate("deletePullRequestReviewComment", { id = comment.id })
end

function M.set_resolved(thread, resolved)
  return mutate(resolved and "resolveReviewThread" or "unresolveReviewThread", { threadId = thread.id }, "thread { id isResolved }")
end

function M.set_reaction(subject_id, content, on)
  return mutate(on and "addReaction" or "removeReaction", { subjectId = subject_id, content = content })
end

function M.set_viewed(s, path, viewed)
  return mutate(viewed and "markFileAsViewed" or "unmarkFileAsViewed", { pullRequestId = s.pr.id, path = path })
end

--- Submit a review. `event`: "APPROVE" | "REQUEST_CHANGES" | "COMMENT".
function M.submit_review(s, event, body)
  if s.pending_review then
    return mutate("submitPullRequestReview", {
      pullRequestReviewId = s.pending_review.id,
      event = event,
      body = body ~= "" and body or nil,
    }, "pullRequestReview { id state }")
  end
  return mutate("addPullRequestReview", {
    pullRequestId = s.pr.id,
    commitOID = s.pr.headRefOid,
    event = event,
    body = body ~= "" and body or nil,
  }, "pullRequestReview { id state }")
end

function M.discard_review(s)
  return mutate("deletePullRequestReview", { pullRequestReviewId = s.pending_review.id })
end

function M.comment_on_pr(s, body)
  return mutate("addComment", { subjectId = s.pr.id, body = body })
end

function M.merge(s, method)
  return mutate("mergePullRequest", {
    pullRequestId = s.pr.id,
    mergeMethod = method,
    expectedHeadOid = s.pr.headRefOid,
  }, "pullRequest { state }")
end

function M.set_auto_merge(s, method)
  if method then
    return mutate("enablePullRequestAutoMerge", { pullRequestId = s.pr.id, mergeMethod = method })
  end
  return mutate("disablePullRequestAutoMerge", { pullRequestId = s.pr.id })
end

function M.set_queued(s, queued)
  if queued then
    return mutate("enqueuePullRequest", { pullRequestId = s.pr.id }, "mergeQueueEntry { position }")
  end
  return mutate("dequeuePullRequest", { id = s.pr.id })
end

function M.update_branch(s)
  return mutate("updatePullRequestBranch", { pullRequestId = s.pr.id, expectedHeadOid = s.pr.headRefOid }, "pullRequest { headRefOid }")
end

function M.request_reviewers(s, logins, teams)
  return gh.rest("POST", repo_path(s, ("pulls/%d/requested_reviewers"):format(s.number)), {
    reviewers = logins or {},
    team_reviewers = teams or {},
  })
end

function M.set_draft(s, draft)
  return mutate(draft and "convertPullRequestToDraft" or "markPullRequestReadyForReview", { pullRequestId = s.pr.id })
end

function M.set_open(s, open)
  return mutate(open and "reopenPullRequest" or "closePullRequest", { pullRequestId = s.pr.id })
end

function M.rerun_failed(s, run_id)
  return gh.rest("POST", repo_path(s, ("actions/runs/%d/rerun-failed-jobs"):format(run_id)))
end

return M
