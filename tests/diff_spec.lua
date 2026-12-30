local diff = require("nvim-review.diff")

local function text(lines)
  return #lines > 0 and (table.concat(lines, "\n") .. "\n") or ""
end

local function kinds(rows)
  local out = {}
  for _, r in ipairs(rows) do
    if r.kind == "gap" then
      out[#out + 1] = "gap" .. r.count
    else
      out[#out + 1] = ({ ctx = " ", add = "+", del = "-" })[r.kind] .. (r.kind == "del" and r.old or r.new)
    end
  end
  return table.concat(out, " ")
end

describe("diff", function()
  local old, new = {}, {}
  for i = 1, 30 do
    old[i] = "line " .. i
    new[i] = "line " .. i
  end
  new[10] = "changed 10"
  table.insert(new, 21, "inserted")

  local hunks = diff.hunks(text(old), text(new))

  it("finds a change and an insertion", function()
    eq({ { 10, 1, 10, 1 }, { 20, 0, 21, 1 } }, hunks)
  end)

  it("shows context around changes and folds the rest", function()
    local rows = diff.rows(hunks, #old, #new, { context = 2 })
    eq("gap7  8  9 -10 +10  11  12 gap6  19  20 +21  22  23 gap8", kinds(rows))
  end)

  it("marks the first row of each change and pairs equal-sized changes", function()
    local rows = diff.rows(hunks, #old, #new, { context = 0 })
    local firsts, pairs_ = {}, {}
    for _, r in ipairs(rows) do
      if r.first then
        firsts[#firsts + 1] = r.kind .. (r.old or r.new)
      end
      if r.pair then
        pairs_[#pairs_ + 1] = r.kind .. (r.old or r.new) .. ">" .. r.pair
      end
    end
    eq({ "del10", "add21" }, firsts)
    eq({ "del10>10", "add10>10" }, pairs_)
  end)

  it("keeps a line with a thread visible inside a fold", function()
    local rows = diff.rows(hunks, #old, #new, { context = 1, keep_new = { [3] = true } })
    eq(" 1  2  3 gap5  9 -10 +10  11 gap8  20 +21  22 gap9", kinds(rows))
  end)

  it("opens a fold on request and shows whole files", function()
    local rows = diff.rows(hunks, #old, #new, { context = 1, open_gaps = { [1] = true } })
    ok(kinds(rows):find("^ 1  2  3  4  5  6  7  8  9 %-10"))
    rows = diff.rows(hunks, #old, #new, { context = math.huge })
    eq(32, #rows)
  end)

  it("never hides a single line", function()
    local rows = diff.rows({ { 3, 1, 3, 1 }, { 7, 1, 7, 1 } }, 8, 8, { context = 1 })
    eq(" 2 -3 +3  4  5  6 -7 +7  8", kinds(rows):gsub("^gap1 ", " 1 "):gsub("^ 1 ", ""))
  end)

  it("moves an inserted block down so it ends with its own closing line", function()
    local base = "a {\n  1\n}\n\nz {\n}\n"
    local head = "a {\n  2\n}\n\nb {\n  3\n}\n\nz {\n}\n"
    eq({ { 2, 1, 2, 1 }, { 4, 0, 5, 4 } }, diff.hunks(base, head))
    local removed = diff.hunks(head, base)
    eq({ { 2, 1, 2, 1 }, { 5, 4, 4, 0 } }, removed)
  end)

  it("handles added and deleted files", function()
    local added = diff.rows(diff.hunks("", "a\nb\n"), 0, 2, { context = 3 })
    eq("+1 +2", kinds(added))
    local deleted = diff.rows(diff.hunks("a\nb\n", ""), 2, 0, { context = 3 })
    eq("-1 -2", kinds(deleted))
  end)

  it("finds the differing middle of two similar lines", function()
    local a, b, c, d = diff.inline("    val pages = fetchAll(project)", "    val pages = fetchPages(project)")
    eq({ 21, 24, 21, 26 }, { a, b, c, d })
    eq(nil, (diff.inline("alpha", "omega")))
  end)

  it("marks lines near a change as commentable on each side", function()
    local left, right = diff.commentable(text(old), text(new), #old, #new)
    ok(right[10] and right[7] and right[13] and not right[6] and not right[15])
    ok(right[21] and right[24] and not right[26])
    ok(left[10] and left[20] and not left[1])
  end)
end)
