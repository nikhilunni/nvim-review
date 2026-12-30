-- Reduces a test file's diff to the test cases that were added, removed or changed.
local discover = require("nvim-review.tests.discover")

local M = {}

local function overlap(a1, a2, b1, b2)
  return math.max(0, math.min(a2, b2) - math.max(a1, b1) + 1)
end

--- Lines added inside new-file range `r` and removed inside old-file range `o`.
local function counts(hunks, head_range, base_range)
  local adds, dels = 0, 0
  for _, h in ipairs(hunks) do
    local sa, ca, sb, cb = h[1], h[2], h[3], h[4]
    if head_range and cb > 0 then
      adds = adds + overlap(sb, sb + cb - 1, head_range[1], head_range[2])
    end
    if base_range and ca > 0 then
      dels = dels + overlap(sa, sa + ca - 1, base_range[1], base_range[2])
    end
  end
  return adds, dels
end

--- Summarise a file.
---@param hunks integer[][]
---@return { cases: table[] }
function M.summarise(base_text, head_text, hunks, lang)
  local head = discover.cases(head_text, lang)
  local base = discover.cases(base_text, lang)
  -- The blank lines after a test travel with it, so that adding a test does
  -- not leave a stray "other changes" line behind.
  local function absorb_blank(cases, text)
    local lines = vim.split(text or "", "\n", { plain = true })
    for i, case in ipairs(cases) do
      local limit = cases[i + 1] and (cases[i + 1].range[1] - 1) or #lines
      local last = case.range[2]
      while last < limit and vim.trim(lines[last + 1] or "x") == "" do
        last = last + 1
      end
      case.range[2] = last
    end
  end
  absorb_blank(head, head_text)
  absorb_blank(base, base_text)

  -- Pair tests by name; repeated names pair up in order.
  local base_by_name = {}
  for _, case in ipairs(base) do
    base_by_name[case.name] = base_by_name[case.name] or {}
    table.insert(base_by_name[case.name], case)
  end

  local cases = {}
  local total_adds, total_dels = 0, 0
  for _, h in ipairs(hunks) do
    total_dels, total_adds = total_dels + h[2], total_adds + h[4]
  end
  local used_adds, used_dels = 0, 0
  local seen = {}

  for _, case in ipairs(head) do
    local partner = base_by_name[case.name] and table.remove(base_by_name[case.name], 1)
    local adds, dels = counts(hunks, case.range, partner and partner.range)
    seen[case.name] = (seen[case.name] or 0) + 1
    if not partner or adds + dels > 0 then
      cases[#cases + 1] = {
        id = case.name .. "#" .. seen[case.name],
        name = case.name,
        status = partner and "modified" or "added",
        additions = adds,
        deletions = dels,
        head_range = case.range,
        base_range = partner and partner.range,
      }
      used_adds, used_dels = used_adds + adds, used_dels + dels
    end
  end
  for _, case in ipairs(base) do
    local left = base_by_name[case.name]
    if left and left[1] == case then
      table.remove(left, 1)
      local _, dels = counts(hunks, nil, case.range)
      cases[#cases + 1] = {
        id = case.name .. "#removed" .. case.range[1],
        name = case.name,
        status = "removed",
        additions = 0,
        deletions = dels,
        base_range = case.range,
      }
      used_dels = used_dels + dels
    end
  end

  if #cases > 0 and (total_adds - used_adds > 0 or total_dels - used_dels > 0) then
    cases[#cases + 1] = {
      id = "other",
      other = true,
      name = "other changes (imports, helpers, setup)",
      additions = math.max(0, total_adds - used_adds),
      deletions = math.max(0, total_dels - used_dels),
    }
  end
  return { cases = cases }
end

--- Attach a summary to a changed test file (called while loading the diff).
function M.attach(_, file)
  if not discover.supports(file.lang) then
    file.tests = nil
    return
  end
  file.tests = M.summarise(file.base_text, file.head_text, file.hunks, file.lang)
end

return M
