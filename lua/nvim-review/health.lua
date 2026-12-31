local M = {}

function M.check()
  local health = vim.health
  health.start("nvim-review")

  if vim.fn.has("nvim-0.11") == 1 then
    health.ok("Neovim " .. tostring(vim.version()))
  else
    health.error("Neovim 0.11 or newer is required", { "Upgrade Neovim: https://neovim.io" })
  end

  if vim.fn.executable("git") == 1 then
    health.ok("git found")
  else
    health.error("git not found", { "Install git and make sure it is on your PATH." })
  end

  if vim.fn.executable("gh") ~= 1 then
    health.error("GitHub CLI `gh` not found", {
      "Install it from https://cli.github.com (macOS: `brew install gh`).",
      "Then run `gh auth login`.",
    })
  else
    local host = require("nvim-review.config").options.github_host
    local r = vim.system({ "gh", "auth", "status", "--hostname", host }, { text = true }):wait()
    if r.code == 0 then
      local login = ((r.stdout or "") .. (r.stderr or "")):match("account (%S+)")
      health.ok("gh is logged in to " .. host .. (login and (" as " .. login) or ""))
    else
      health.error("gh is not logged in to " .. host, { "Run `gh auth login` in a terminal." })
    end
  end

  local repo = require("nvim-review.git").current_repo()
  if repo then
    health.ok(("This directory is %s/%s (remote `%s`); the inbox opens scoped to it."):format(repo.owner, repo.name, repo.remote))
  else
    health.info("This directory is not a GitHub repository; the inbox shows all repositories.")
  end

  if pcall(require, "neotest") then
    health.ok("Neotest found: changed tests can be run from the diff")
  else
    health.info("Neotest not found: test lists still work, but tests cannot be run from the diff")
  end

  -- Asking for the rate limit is free.
  local limit = vim.system({ "gh", "api", "rate_limit", "--jq",
    '[.resources.graphql.remaining, .resources.graphql.limit, .resources.core.remaining, .resources.core.limit, .resources.graphql.reset] | @tsv' },
    { text = true }):wait()
  if limit.code == 0 then
    local g, gl, c, cl, reset = limit.stdout:match("(%d+)\t(%d+)\t(%d+)\t(%d+)\t(%d+)")
    if g then
      local msg = ("GitHub rate limit: %s of %s GraphQL points and %s of %s REST requests left this hour (resets in %d min)"):format(
        g, gl, c, cl, math.max(0, math.ceil((tonumber(reset) - os.time()) / 60)))
      if tonumber(g) < tonumber(gl) / 10 then
        health.warn(msg)
      else
        health.ok(msg)
      end
    end
  end

  local notify = require("nvim-review.notify")
  local nopts = require("nvim-review.config").options.notify or {}
  if nopts.enabled == false then
    health.info("Notifications: off")
  else
    local sound = notify.sound_command()
    health.ok("Notifications: on. :Review ping sends a sample.")
    health.info("Sound: " .. (sound and table.concat(sound, " ") or (nopts.sound and "not available here" or "off")))
    if nopts.status == "auto" or nopts.status == nil then
      notify.detect()
      vim.wait(1500, function()
        return notify.status_supported() ~= nil
      end, 20)
    end
    local status = notify.status_supported()
    health.info("Terminal status (OSC 7501): " .. (nopts.status == false and "off"
      or nopts.status == true and "always sent (notify.status = true)"
      or status and "supported; the terminal answered the query"
      or "not supported; the terminal did not answer the query"))
    local route = notify.banner_route()
    health.info("Desktop notification: " .. (route == "terminal" and "left to the terminal, which raises its own from the status report (check its settings if none appears)"
      or route == "command" and ("through " .. notify.banner_command("", "")[1])
      or nopts.desktop == false and "off"
      or "no command for it here"))
  end

  local on, why = require("nvim-review.ui.avatar_image").describe()
  if on then
    health.ok("Author pictures: on")
  else
    health.info("Author pictures: " .. why .. ". Initials are shown instead.")
  end

  local langs = {}
  local discover = require("nvim-review.tests.discover")
  for _, lang in ipairs({ "kotlin", "java", "go", "python", "rust", "lua", "ruby", "zig", "javascript", "typescript", "tsx" }) do
    if pcall(vim.treesitter.language.add, lang) and discover.supports(lang) then
      langs[#langs + 1] = lang
    end
  end
  if #langs > 0 then
    health.ok("Test lists available for: " .. table.concat(langs, ", "))
  else
    health.info("No tree-sitter parsers found for the languages test lists support; test files show as plain diffs.")
  end
end

return M
