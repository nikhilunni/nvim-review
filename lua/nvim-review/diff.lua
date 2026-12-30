-- Line diffs and the rows a reader sees: changes plus surrounding context.
local M = {}

local diff = vim.text and vim.text.diff or vim.diff

---@alias NvimReviewHunk { [1]: integer, [2]: integer, [3]: integer, [4]: integer }  old start, old count, new start, new count

--- Changed regions between two texts.
---@return NvimReviewHunk[]
function M.hunks(old, new, algorithm)
  if old == new then
    return {}
  end
  local hunks = diff(old, new, {
    result_type = "indices",
    algorithm = algorithm or "histogram",
    indent_heuristic = true,
    ctxlen = 0,
  }) --[[@as NvimReviewHunk[] ]]
  return M.slide(hunks, M.lines(old), M.lines(new))
end

--- A pure insertion (or deletion) of a block that repeats its surroundings
--- can be placed at several positions. Move each as far down as it goes, so
--- that a new function is shown as one whole block ending in its own closing
--- line, the way git presents it.
--- The same applies to the tail of a change that adds more lines than it
--- removes (or the reverse): when that tail can move down, it is split off as
--- its own insertion (or deletion).
---@param hunks NvimReviewHunk[]
function M.slide(hunks, old_lines, new_lines)
  local out = {}
  for i, h in ipairs(hunks) do
    local sa, ca, sb, cb = h[1], h[2], h[3], h[4]
    local nxt = hunks[i + 1]
    -- Normalise to "first line" positions; a zero count means "after line s".
    local old_first = ca > 0 and sa or sa + 1
    local new_first = cb > 0 and sb or sb + 1
    local new_limit = nxt and ((nxt[4] > 0 and nxt[3] or nxt[3] + 1) - 1) or #new_lines
    local old_limit = nxt and ((nxt[2] > 0 and nxt[1] or nxt[1] + 1) - 1) or #old_lines
    local shared = math.min(ca, cb)
    local shift = 0
    if cb > ca then
      -- Tail insertion: new lines new_first+shared .. new_first+cb-1.
      local first, count = new_first + shared, cb - ca
      while first + shift + count <= new_limit and new_lines[first + shift] == new_lines[first + shift + count] do
        shift = shift + 1
      end
      if shift > 0 then
        if shared > 0 then
          out[#out + 1] = { old_first, shared, new_first, shared }
        end
        out[#out + 1] = { old_first + shared + shift - 1, 0, first + shift, count }
      end
    elseif ca > cb then
      local first, count = old_first + shared, ca - cb
      while first + shift + count <= old_limit and old_lines[first + shift] == old_lines[first + shift + count] do
        shift = shift + 1
      end
      if shift > 0 then
        if shared > 0 then
          out[#out + 1] = { old_first, shared, new_first, shared }
        end
        out[#out + 1] = { first + shift, count, new_first + shared + shift - 1, 0 }
      end
    end
    if shift == 0 then
      out[#out + 1] = h
    end
  end
  return out
end

---@class NvimReviewRow
---@field kind "ctx"|"add"|"del"|"gap"
---@field old? integer      line in the old file (ctx, del)
---@field new? integer      line in the new file (ctx, add)
---@field old_at integer    old-file position this row sits at (for rows without `old`)
---@field new_at integer    new-file position this row sits at (for rows without `new`)
---@field hunk? integer     index of the change this row belongs to
---@field first? boolean    first row of its change
---@field pair? integer     for add/del rows of an equal-sized change: the partner's line number
---@field count? integer    gap: hidden lines
---@field gap_id? integer   gap: stable index of the unchanged region

--- Rows for a file.
---@param hunks NvimReviewHunk[]
---@param old_n integer  number of lines in the old file
---@param new_n integer  number of lines in the new file
---@param opts { context: integer, keep_new?: table<integer, boolean>, keep_old?: table<integer, boolean>, open_gaps?: table<integer, boolean> }
---@return NvimReviewRow[]
function M.rows(hunks, old_n, new_n, opts)
  local ctx = opts.context
  local rows = {}
  local a, b = 1, 1 -- next unread line on each side

  local function unchanged(count, region, before, after)
    -- `before`/`after`: whether a change borders this region on that side.
    if count <= 0 then
      return
    end
    local show = {}
    if opts.open_gaps and opts.open_gaps[region] or ctx == math.huge then
      for i = 1, count do
        show[i] = true
      end
    else
      if before then
        for i = 1, math.min(ctx, count) do
          show[i] = true
        end
      end
      if after then
        for i = math.max(1, count - ctx + 1), count do
          show[i] = true
        end
      end
      for i = 1, count do
        if (opts.keep_new and opts.keep_new[b + i - 1]) or (opts.keep_old and opts.keep_old[a + i - 1]) then
          show[i] = true
          if i > 1 then
            show[i - 1] = true
          end
        end
      end
    end
    local i = 1
    while i <= count do
      if show[i] then
        rows[#rows + 1] = { kind = "ctx", old = a + i - 1, new = b + i - 1, old_at = a + i - 1, new_at = b + i - 1 }
        i = i + 1
      else
        local j = i
        while j <= count and not show[j] do
          j = j + 1
        end
        if j - i == 1 then
          -- Hiding a single line saves nothing; show it instead.
          show[i] = true
          j = i
        end
        if j > i then
          rows[#rows + 1] = {
            kind = "gap", count = j - i, gap_id = region,
            old_at = a + i - 1, new_at = b + i - 1,
          }
        end
        i = j
      end
    end
    a, b = a + count, b + count
  end

  for index, h in ipairs(hunks) do
    local sa, ca, sb, cb = h[1], h[2], h[3], h[4]
    local old_first = ca > 0 and sa or sa + 1
    local new_first = cb > 0 and sb or sb + 1
    unchanged(old_first - a, index, index > 1, true)
    local first = true
    for i = 0, ca - 1 do
      rows[#rows + 1] = {
        kind = "del", old = old_first + i, old_at = old_first + i, new_at = new_first,
        hunk = index, first = first, pair = ca == cb and (new_first + i) or nil,
      }
      first = false
    end
    for i = 0, cb - 1 do
      rows[#rows + 1] = {
        kind = "add", new = new_first + i, new_at = new_first + i, old_at = old_first + ca,
        hunk = index, first = first, pair = ca == cb and (old_first + i) or nil,
      }
      first = false
    end
    a, b = old_first + ca, new_first + cb
  end
  unchanged(old_n - a + 1, #hunks + 1, #hunks > 0, false)
  return rows
end

--- The part of two similar lines that differs, as byte ranges, or nil when the
--- lines have too little in common for the emphasis to help.
---@return integer|nil old_start, integer|nil old_end, integer|nil new_start, integer|nil new_end  (0-based, end exclusive)
function M.inline(old, new)
  if old == new then
    return nil
  end
  local lo, ln = #old, #new
  local prefix = 0
  local max = math.min(lo, ln)
  while prefix < max and old:byte(prefix + 1) == new:byte(prefix + 1) do
    prefix = prefix + 1
  end
  local suffix = 0
  while suffix < max - prefix and old:byte(lo - suffix) == new:byte(ln - suffix) do
    suffix = suffix + 1
  end
  -- Do not split a multi-byte character.
  while prefix > 0 and (old:byte(prefix + 1) or 0) >= 0x80 and (old:byte(prefix + 1) or 0) < 0xC0 do
    prefix = prefix - 1
  end
  while suffix > 0 and (old:byte(lo - suffix + 1) or 0) >= 0x80 and (old:byte(lo - suffix + 1) or 0) < 0xC0 do
    suffix = suffix - 1
  end
  local common = prefix + suffix
  local significant = #vim.trim(old:sub(1, prefix)) + #vim.trim(old:sub(lo - suffix + 1))
  if significant < 3 or common * 3 < math.max(lo, ln) then
    return nil
  end
  return prefix, lo - suffix, prefix, ln - suffix
end

--- Lines GitHub accepts comments on: everything inside a change or within
--- three lines of one, computed the way `git diff` does by default.
---@return table<integer, boolean> old_lines, table<integer, boolean> new_lines
function M.commentable(old, new, old_n, new_n)
  local left, right = {}, {}
  local hunks = M.hunks(old, new, "myers")
  for _, h in ipairs(hunks) do
    local sa, ca, sb, cb = h[1], h[2], h[3], h[4]
    local old_first = ca > 0 and sa or sa + 1
    local new_first = cb > 0 and sb or sb + 1
    for i = math.max(1, old_first - 3), math.min(old_n, old_first + ca - 1 + 3) do
      left[i] = true
    end
    for i = math.max(1, new_first - 3), math.min(new_n, new_first + cb - 1 + 3) do
      right[i] = true
    end
  end
  return left, right
end

--- Split text into lines the way git counts them.
function M.lines(text)
  if text == nil or text == "" then
    return {}
  end
  local lines = vim.split(text, "\n", { plain = true })
  if lines[#lines] == "" then
    lines[#lines] = nil
  end
  return lines
end

return M
