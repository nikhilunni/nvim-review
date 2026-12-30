local thread_ui = require("nvim-review.ui.thread")
require("nvim-review.ui.highlight").setup()

local function thread(over)
  return vim.tbl_deep_extend("force", {
    id = "T1", path = "src/a.kt", line = 12, diffSide = "RIGHT", subjectType = "LINE",
    isResolved = false, isOutdated = false,
    comments = { nodes = {
      { id = "C1", body = "Could this be a sequence?", createdAt = os.date("!%Y-%m-%dT%H:%M:%SZ", os.time() - 7200),
        author = { login = "jdoe" }, state = "SUBMITTED" },
      { id = "C2", body = "Pages are capped at 50.", createdAt = os.date("!%Y-%m-%dT%H:%M:%SZ", os.time() - 3600),
        author = { login = "me" }, state = "PENDING" },
    } },
  }, over or {})
end

local function plain(lines)
  local out = {}
  for _, line in ipairs(lines) do
    local parts = {}
    for _, chunk in ipairs(line) do
      parts[#parts + 1] = chunk[1]
    end
    out[#out + 1] = table.concat(parts)
  end
  return out
end

describe("thread boxes", function()
  it("draws every line at the same width", function()
    local lines = plain(thread_ui.lines(thread(), { width = 60, viewer = "me", hints = "r reply" }))
    for _, line in ipairs(lines) do
      eq(60, vim.fn.strdisplaywidth(line), line)
    end
    ok(lines[1]:find("2 comments · unresolved", 1, true))
    ok(lines[2]:find("JD", 1, true) and lines[2]:find("jdoe · 2h ago", 1, true))
    ok(lines[5]:find("you · 1h ago · pending", 1, true))
    ok(lines[#lines]:find("r reply", 1, true))
  end)

  it("uses the pending border while a comment is unsent", function()
    eq("NvimReviewBorderPending", thread_ui.border_hl(thread()))
  end)

  it("folds resolved threads to one line", function()
    local t = thread({ isResolved = true })
    t.comments.nodes[2].state = "SUBMITTED"
    local lines = plain(thread_ui.lines(t, { width = 60 }))
    eq({ "╶─ ✓ resolved · jdoe + 1 ─╴" }, lines)
    eq(7, #thread_ui.lines(t, { width = 60, open = true }))
  end)

  it("wraps long comments inside the box", function()
    local t = thread()
    t.comments.nodes[1].body = string.rep("word ", 40)
    for _, line in ipairs(plain(thread_ui.lines(t, { width = 50 }))) do
      eq(50, vim.fn.strdisplaywidth(line))
    end
  end)

  it("groups threads by file, side and line", function()
    local index = thread_ui.index({
      thread(), thread({ id = "T2", diffSide = "LEFT", line = 4 }),
      thread({ id = "T3", subjectType = "FILE", line = vim.NIL }), thread({ id = "T4", path = "b.kt", line = false }),
    })
    eq("T1", index["src/a.kt"].R[12][1].id)
    eq("T2", index["src/a.kt"].L[4][1].id)
    eq("T3", index["src/a.kt"].file[1].id)
    eq("T4", index["b.kt"].outdated[1].id)
  end)
end)
