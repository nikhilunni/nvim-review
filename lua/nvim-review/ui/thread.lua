-- Draws a review thread as a box of chunk lines. The same lines are used as
-- real buffer lines in the diff and as virtual lines over a real file.
local avatar = require("nvim-review.ui.avatar")
local util = require("nvim-review.util")

local M = {}

local reaction_icons = {
  THUMBS_UP = "👍", THUMBS_DOWN = "👎", LAUGH = "😄", HOORAY = "🎉",
  CONFUSED = "😕", HEART = "❤️", ROCKET = "🚀", EYES = "👀",
}

local function has_pending(thread)
  for _, c in ipairs(thread.comments.nodes) do
    if c.state == "PENDING" then
      return true
    end
  end
  return false
end

function M.border_hl(thread)
  if has_pending(thread) then
    return "NvimReviewBorderPending"
  elseif thread.isResolved then
    return "NvimReviewBorderResolved"
  end
  return "NvimReviewBorder"
end

local function authors(thread)
  local seen, list = {}, {}
  for _, c in ipairs(thread.comments.nodes) do
    local login = c.author and c.author.login or "ghost"
    if not seen[login] then
      seen[login] = true
      list[#list + 1] = login
    end
  end
  return list[1] .. (#list > 1 and (" + " .. (#list - 1)) or "")
end

--- Whether a thread is drawn open by default.
function M.default_open(thread)
  return not thread.isResolved and not thread.isOutdated
end

--- One-line form of a thread.
function M.summary(thread)
  local hl = M.border_hl(thread)
  local n = #thread.comments.nodes
  local what
  if thread.isResolved then
    what = "✓ resolved"
  elseif thread.isOutdated then
    what = "outdated"
  else
    what = ("● %d comment%s"):format(n, n == 1 and "" or "s")
  end
  if thread.isOutdated and thread.isResolved then
    what = what .. " · outdated"
  end
  return { { "╶─ ", hl }, { what .. " · " .. authors(thread), hl }, { " ─╴", hl } }
end

--- Lines of a thread box.
---@param thread table
---@param opts { width: integer, viewer?: string, open?: boolean, hints?: string }
---@return table[] lines   each a list of { text, hl } chunks
---@return table[] meta    per line: { comment = <comment>|nil, part = "top"|"head"|"body"|"gap"|"bottom"|"summary" }
function M.lines(thread, opts)
  local open = opts.open
  if open == nil then
    open = M.default_open(thread)
  end
  if not open then
    return { M.summary(thread) }, { { part = "summary" } }
  end
  local width = math.max(30, opts.width)
  local inner = width - 4
  local hl = M.border_hl(thread)
  local lines, meta = {}, {}

  local function row(chunks, info)
    local used = 0
    for _, chunk in ipairs(chunks) do
      used = used + util.width(chunk[1])
    end
    local line = { { "│ ", hl } }
    vim.list_extend(line, chunks)
    line[#line + 1] = { string.rep(" ", math.max(0, inner - used)) .. " " }
    line[#line + 1] = { "│", hl }
    lines[#lines + 1] = line
    meta[#meta + 1] = info
  end

  local function edge(left, title, right)
    title = util.trunc(title, width - 5)
    local fill = math.max(0, width - 5 - util.width(title))
    lines[#lines + 1] = {
      { left .. "─ ", hl },
      { title, hl },
      { " " .. string.rep("─", fill) .. right, hl },
    }
  end

  local n = #thread.comments.nodes
  local title = ("%s %d comment%s"):format(thread.isResolved and "✓" or "●", n, n == 1 and "" or "s")
  if thread.isResolved then
    title = title .. " · resolved" .. (thread.resolvedBy and (" by " .. thread.resolvedBy.login) or "")
  else
    title = title .. " · unresolved"
  end
  if thread.subjectType == "FILE" then
    title = title .. " · on the file"
  elseif thread.startLine and thread.line and thread.startLine ~= thread.line then
    title = title .. (" · lines %d–%d"):format(thread.startLine, thread.line)
  end
  if thread.isOutdated then
    title = title .. " · outdated"
  end
  edge("╭", title, "╮")
  meta[#meta + 1] = { part = "top" }

  for i, c in ipairs(thread.comments.nodes) do
    if i > 1 then
      row({}, { part = "gap", comment = c })
    end
    local login = c.author and c.author.login or "ghost"
    local head = {}
    vim.list_extend(head, avatar.chunks(c.author))
    head[#head + 1] = { " " .. (login == opts.viewer and "you" or login), "NvimReviewAuthor" }
    head[#head + 1] = { " · " .. util.ago(c.createdAt) .. (util.ago(c.createdAt) == "now" and "" or " ago"), "NvimReviewDim" }
    if c.lastEditedAt then
      head[#head + 1] = { " · edited", "NvimReviewDim" }
    end
    if c.state == "PENDING" then
      head[#head + 1] = { " · pending", "NvimReviewPending" }
    end
    row(head, { part = "head", comment = c })

    local fence = nil
    for _, text in ipairs(util.wrap((c.body or ""):gsub("\r", ""), inner)) do
      local body_hl
      local marker = text:match("^%s*```(%S*)")
      if marker then
        if fence then
          fence = nil
        else
          fence = marker == "suggestion" and "NvimReviewAdd" or "@markup.raw"
        end
        body_hl = "NvimReviewDim"
      elseif fence then
        body_hl = fence
      end
      row({ { text, body_hl } }, { part = "body", comment = c })
    end

    local reactions = {}
    for _, group in ipairs(c.reactionGroups or {}) do
      local count = group.reactors and group.reactors.totalCount or 0
      if count > 0 then
        reactions[#reactions + 1] = (reaction_icons[group.content] or group.content) .. " " .. count
      end
    end
    if #reactions > 0 then
      row({ { table.concat(reactions, "  "), "NvimReviewDim" } }, { part = "body", comment = c })
    end
  end

  if opts.hints then
    edge("╰", opts.hints, "╯")
  else
    lines[#lines + 1] = { { "╰" .. string.rep("─", width - 2) .. "╯", hl } }
  end
  meta[#meta + 1] = { part = "bottom" }
  return lines, meta
end

--- Group threads by file and anchor.
---@return table<string, { R: table<integer, table[]>, L: table<integer, table[]>, file: table[], outdated: table[] }>
function M.index(threads)
  local out = {}
  for _, t in ipairs(threads or {}) do
    local entry = out[t.path]
    if not entry then
      entry = { R = {}, L = {}, file = {}, outdated = {} }
      out[t.path] = entry
    end
    if t.subjectType == "FILE" then
      entry.file[#entry.file + 1] = t
    elseif not t.line then
      entry.outdated[#entry.outdated + 1] = t
    else
      local side = t.diffSide == "LEFT" and "L" or "R"
      entry[side][t.line] = entry[side][t.line] or {}
      table.insert(entry[side][t.line], t)
    end
  end
  return out
end

return M
