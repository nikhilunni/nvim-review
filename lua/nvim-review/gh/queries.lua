local M = {}

local ACTOR = "__typename login avatarUrl(size:64)"

M.pr_fragment = ([[
fragment pr on PullRequest {
  id number title url isDraft state updatedAt createdAt isReadByViewer
  repository { nameWithOwner }
  author { ACTOR }
  headRefOid additions deletions changedFiles
  reviewDecision isInMergeQueue
  viewerLatestReview { state submittedAt commit { oid } }
  viewerLatestReviewRequest { asCodeOwner requestedReviewer { __typename } }
  reviewRequests(first: 20) { nodes { requestedReviewer {
    __typename ... on User { ACTOR } ... on Team { slug name } ... on Bot { login } ... on Mannequin { login } } } }
  latestOpinionatedReviews(first: 20) { nodes { author { ACTOR } state submittedAt } }
  commits(last: 1) { totalCount nodes { commit { oid statusCheckRollup { state } } } }
  labels(first: 10) { nodes { name color } }
  totalCommentsCount
}
]]):gsub("ACTOR", ACTOR)

-- One section of the inbox. Mergeability is left out on purpose: asking for
-- it makes GitHub compute it for every row, which takes several seconds.
M.inbox = [[
query($q: String!, $n: Int!) {
  search(query: $q, type: ISSUE, first: $n) {
    issueCount
    nodes { ... on PullRequest { ...pr files(first: 100) { nodes { path additions deletions } } } }
  }
}
]] .. M.pr_fragment

-- The inbox check. Who is in each list comes from four searches that return
-- only ids, and what changed comes from a few plain fields of the pull
-- requests already held. No nested lists per row, so the whole thing costs
-- one point however long the inbox is.
local INBOX_FINGERPRINT = [[
  id updatedAt headRefOid title isDraft state isReadByViewer reviewDecision
  additions deletions changedFiles totalCommentsCount isInMergeQueue
  commits(last: 1) { totalCount nodes { commit { oid statusCheckRollup { state } } } }
]]

--- `chunks` is how many lists of known ids ($k1, $k2, …; at most 100 ids each).
function M.inbox_check(chunks)
  local vars, known = {}, {}
  for i = 1, chunks do
    vars[#vars + 1] = ("$k%d: [ID!]!"):format(i)
    known[#known + 1] = ("  k%d: nodes(ids: $k%d) { ... on PullRequest { %s } }"):format(i, i, INBOX_FINGERPRINT)
  end
  return ([[
query($direct: String!, $team: String!, $reviewed: String!, $mine: String!, $n: Int!%s) {
  viewer { login }
  direct: search(query: $direct, type: ISSUE, first: $n) { nodes { ... on PullRequest { id } } }
  team: search(query: $team, type: ISSUE, first: $n) { nodes { ... on PullRequest { id } } }
  reviewed: search(query: $reviewed, type: ISSUE, first: $n) { nodes { ... on PullRequest { id } } }
  mine: search(query: $mine, type: ISSUE, first: $n) { nodes { ... on PullRequest { id } } }
%s
}
]]):format(#vars > 0 and (", " .. table.concat(vars, ", ")) or "", table.concat(known, "\n"))
end

-- Full rows for the pull requests that are new to the inbox or have changed.
M.inbox_rows = [[
query($ids: [ID!]!) {
  nodes(ids: $ids) { ... on PullRequest { ...pr files(first: 100) { nodes { path additions deletions } } } }
}
]] .. M.pr_fragment

M.overview = ([[
query($owner: String!, $name: String!, $number: Int!) {
  repository(owner: $owner, name: $name) {
    id nameWithOwner
    mergeCommitAllowed squashMergeAllowed rebaseMergeAllowed autoMergeAllowed
    viewerDefaultMergeMethod viewerPermission deleteBranchOnMerge
    pullRequest(number: $number) {
      ...pr
      mergeable mergeStateStatus
      body baseRefName baseRefOid headRefName isCrossRepository
      headRepository { nameWithOwner }
      mergedAt closedAt
      viewerCanUpdateBranch viewerCanEnableAutoMerge viewerCanDisableAutoMerge viewerCanMergeAsAdmin
      autoMergeRequest { enabledAt mergeMethod enabledBy { login } }
      mergeQueueEntry { position state }
      baseRef { name target { oid } }
      closingIssuesReferences(first: 10) { nodes { number title url } }
      pendingReviews: reviews(first: 5, states: [PENDING]) { nodes { id author { login } body comments { totalCount } } }
      checks: commits(last: 1) { nodes { commit { oid statusCheckRollup { state contexts(first: 100) { nodes {
        __typename
        ... on CheckRun { name status conclusion detailsUrl databaseId isRequired(pullRequestNumber: $number)
          checkSuite { databaseId workflowRun { databaseId workflow { name } } } }
        ... on StatusContext { context state targetUrl description isRequired(pullRequestNumber: $number) }
      } } } } } }
      participants(first: 50) { nodes { login } }
      timelineItems(last: 80, itemTypes: [PULL_REQUEST_COMMIT, PULL_REQUEST_REVIEW, ISSUE_COMMENT,
        REVIEW_REQUESTED_EVENT, REVIEW_DISMISSED_EVENT, HEAD_REF_FORCE_PUSHED_EVENT, READY_FOR_REVIEW_EVENT,
        CONVERT_TO_DRAFT_EVENT, MERGED_EVENT, CLOSED_EVENT, REOPENED_EVENT, AUTO_MERGE_ENABLED_EVENT,
        ADDED_TO_MERGE_QUEUE_EVENT, REMOVED_FROM_MERGE_QUEUE_EVENT]) { nodes {
        __typename
        ... on PullRequestCommit { commit { oid abbreviatedOid messageHeadline committedDate author { name user { ACTOR } } } }
        ... on PullRequestReview { id state body submittedAt author { ACTOR } comments { totalCount } }
        ... on IssueComment { id body createdAt author { ACTOR } url }
        ... on ReviewRequestedEvent { createdAt actor { ACTOR } requestedReviewer {
          __typename ... on User { login } ... on Team { slug } ... on Bot { login } } }
        ... on ReviewDismissedEvent { createdAt actor { ACTOR } }
        ... on HeadRefForcePushedEvent { createdAt actor { ACTOR } beforeCommit { abbreviatedOid } afterCommit { abbreviatedOid } }
        ... on ReadyForReviewEvent { createdAt actor { ACTOR } }
        ... on ConvertToDraftEvent { createdAt actor { ACTOR } }
        ... on MergedEvent { createdAt actor { ACTOR } }
        ... on ClosedEvent { createdAt actor { ACTOR } }
        ... on ReopenedEvent { createdAt actor { ACTOR } }
        ... on AutoMergeEnabledEvent { createdAt actor { ACTOR } }
        ... on AddedToMergeQueueEvent { createdAt actor { ACTOR } }
        ... on RemovedFromMergeQueueEvent { createdAt actor { ACTOR } reason }
      } }
    }
  }
  rateLimit { cost remaining resetAt }
}
]]):gsub("ACTOR", ACTOR) .. M.pr_fragment

-- One step of a stack: who sits under a branch and who sits on top of it.
M.stack = [[
query($owner: String!, $name: String!, $base: String!, $head: String!, $with_parents: Boolean!, $with_children: Boolean!) {
  repository(owner: $owner, name: $name) {
    defaultBranchRef { name }
    parents: pullRequests(headRefName: $base, states: OPEN, first: 10) @include(if: $with_parents) { nodes { ...stacked } }
    children: pullRequests(baseRefName: $head, states: OPEN, first: 20) @include(if: $with_children) { nodes { ...stacked } }
  }
}
fragment stacked on PullRequest {
  number title url isDraft state reviewDecision baseRefName headRefName isCrossRepository
  author { login }
  reviewRequests(first: 20) { nodes { requestedReviewer { __typename ... on User { login } } } }
  commits(last: 1) { nodes { commit { statusCheckRollup { state } } } }
}
]]

M.merge_queue = [[
query($owner: String!, $name: String!, $branch: String!) {
  repository(owner: $owner, name: $name) { mergeQueue(branch: $branch) { id } }
}
]]

M.threads = ([[
query($owner: String!, $name: String!, $number: Int!, $after: String) {
  repository(owner: $owner, name: $name) { pullRequest(number: $number) {
    reviewThreads(first: 100, after: $after) {
      pageInfo { hasNextPage endCursor }
      nodes {
        id path line startLine originalLine originalStartLine diffSide startDiffSide subjectType
        isResolved isOutdated resolvedBy { login } viewerCanReply viewerCanResolve viewerCanUnresolve
        comments(first: 50) { nodes {
          id databaseId body createdAt lastEditedAt state url diffHunk
          author { ACTOR }
          pullRequestReview { id state }
          reactionGroups { content viewerHasReacted reactors { totalCount } }
          viewerCanUpdate viewerCanDelete viewerDidAuthor
        } }
      }
    }
  } }
}
]]):gsub("ACTOR", ACTOR)

M.files = [[
query($owner: String!, $name: String!, $number: Int!, $after: String) {
  repository(owner: $owner, name: $name) { pullRequest(number: $number) {
    files(first: 100, after: $after) {
      pageInfo { hasNextPage endCursor }
      nodes { path additions deletions changeType viewerViewedState }
    }
  } }
}
]]

M.commits = ([[
query($owner: String!, $name: String!, $number: Int!, $after: String) {
  repository(owner: $owner, name: $name) { pullRequest(number: $number) {
    commits(first: 100, after: $after) {
      pageInfo { hasNextPage endCursor }
      nodes { commit { oid abbreviatedOid messageHeadline committedDate author { name user { ACTOR } } } }
    }
  } }
}
]]):gsub("ACTOR", ACTOR)

M.assignable = ([[
query($owner: String!, $name: String!, $q: String!) {
  repository(owner: $owner, name: $name) {
    assignableUsers(first: 30, query: $q) { nodes { id ACTOR name } }
  }
}
]]):gsub("ACTOR", ACTOR)

return M
