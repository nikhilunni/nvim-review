local diff = require("nvim-review.diff")
local discover = require("nvim-review.tests.discover")
local summary = require("nvim-review.tests.summary")

local function need(lang)
  if not pcall(vim.treesitter.language.add, lang) or not discover.supports(lang) then
    skip("no tree-sitter parser for " .. lang)
  end
end

local function summarise(base, head, lang)
  local hunks = diff.hunks(base, head)
  local out = {}
  for _, c in ipairs(summary.summarise(base, head, hunks, lang).cases) do
    out[#out + 1] = ("%s %s +%d -%d"):format(c.other and "other" or c.status, c.other and "" or c.name, c.additions, c.deletions)
  end
  return out
end

describe("test summaries", function()
  it("lists added, changed and removed Kotlin tests", function()
    need("kotlin")
    local base = [[
package x

import org.junit.jupiter.api.Test

class IngestorTest {
    @Test
    fun `backfill still collects all issues`() {
        assertEquals(1, run())
    }

    @Test
    fun `keeps order`() {
        assertEquals(listOf(1, 2), order())
    }

    @Test
    fun `untouched`() {
        assertTrue(true)
    }
}
]]
    local head = [[
package x

import org.junit.jupiter.api.Test
import kotlin.test.assertFalse

class IngestorTest {
    @Test
    fun `backfill combines every page into one result`() {
        val result = run()
        assertEquals(3, result.pages)
    }

    @Test
    fun `keeps order`() {
        assertEquals(listOf(1, 2, 3), order())
    }

    @Test
    fun `untouched`() {
        assertTrue(true)
    }
}
]]
    eq({
      -- The annotation and closing brace are shared with the removed test,
      -- so only the lines that really differ are counted.
      "added backfill combines every page into one result +3 -0",
      "modified keeps order +1 -1",
      "removed backfill still collects all issues +0 -2",
      "other  +1 -0",
    }, summarise(base, head, "kotlin"))
  end)

  it("lists Go tests", function()
    need("go")
    local base = "package q\n\nfunc TestPush(t *testing.T) {\n\tpush(1)\n}\n\nfunc helper() {}\n"
    local head = "package q\n\nfunc TestPush(t *testing.T) {\n\tpush(2)\n}\n\nfunc TestPop(t *testing.T) {\n\tpop()\n}\n\nfunc helper() {}\n"
    eq({ "modified TestPush +1 -1", "added TestPop +4 -0" }, summarise(base, head, "go"))
  end)

  it("names nested JavaScript tests by their groups", function()
    need("javascript")
    local head = [[
describe("queue", () => {
  it("pushes", () => {
    expect(push(1)).toBe(1)
  })
  describe("when empty", () => {
    test("pops nothing", () => {})
  })
})
]]
    local names = {}
    for _, c in ipairs(discover.cases(head, "javascript")) do
      names[#names + 1] = c.name .. " " .. c.range[1] .. "-" .. c.range[2]
    end
    eq({ "queue › pushes 2-4", "queue › when empty › pops nothing 6-6" }, names)
  end)

  it("works out the language of files whose extension is ambiguous", function()
    local highlight = require("nvim-review.ui.highlight")
    need("typescript")
    eq("typescript", highlight.lang_for("src/a.test.ts", "import { it } from 'vitest'\n\nit('works', () => {})\n"))
    eq("kotlin", highlight.lang_for("src/A.kt", ""))
  end)

  it("returns nothing for a language it does not know", function()
    eq({}, discover.cases("whatever", "cobol"))
  end)
end)
