local classify = require("nvim-review.classify")

describe("classify", function()
  it("recognises tests, generated files and docs by path", function()
    local cases = {
      ["web/src/main/kotlin/App.kt"] = "code",
      ["web/src/integrationTest/kotlin/JiraIssueIngestorTest.kt"] = "test",
      ["pkg/queue/queue_test.go"] = "test",
      ["src/components/Button.test.tsx"] = "test",
      ["tests/fixtures/data.json"] = "test",
      ["package-lock.json"] = "generated",
      ["api/v1/service.pb.go"] = "generated",
      ["vendor/lib/x.go"] = "generated",
      ["README.md"] = "docs",
      ["docs/setup.txt"] = "docs",
      ["src/latest.ts"] = "code",
      ["src/contest.go"] = "code",
    }
    for path, want in pairs(cases) do
      eq(want, classify.category(path), path)
    end
  end)

  it("lets git attributes override the path", function()
    eq("generated", classify.category("src/schema.ts", { ["linguist-generated"] = "set" }))
    eq("code", classify.category("src/app.gen.ts", { ["linguist-generated"] = "unset" }))
    eq("docs", classify.category("src/notes.ts", { ["linguist-documentation"] = "true" }))
  end)

  it("counts only code towards a pull request's size", function()
    local adds, dels, differs = classify.implementation_size({
      { path = "src/a.go", additions = 10, deletions = 2 },
      { path = "src/a_test.go", additions = 50, deletions = 0 },
      { path = "go.sum", additions = 300, deletions = 280 },
    })
    eq({ 10, 2, true }, { adds, dels, differs })
  end)
end)
