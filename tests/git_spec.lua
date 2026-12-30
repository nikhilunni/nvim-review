local async = require("nvim-review.async")
local config = require("nvim-review.config")
local git = require("nvim-review.git")

local function sh(dir, ...)
  local r = vim.system({ "git", "-C", dir, ... }, { text = true, env = {
    GIT_AUTHOR_NAME = "t", GIT_AUTHOR_EMAIL = "t@example.com", GIT_COMMITTER_NAME = "t", GIT_COMMITTER_EMAIL = "t@example.com",
    GIT_CONFIG_GLOBAL = "/dev/null", GIT_CONFIG_SYSTEM = "/dev/null",
  } }):wait()
  assert(r.code == 0, r.stderr)
  return vim.trim(r.stdout)
end

local function write(path, text)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  local f = assert(io.open(path, "w"))
  f:write(text)
  f:close()
end

--- Run async code to completion inside a spec.
local function wait(fn)
  local done, err = false, nil
  async.run(function()
    fn()
    done = true
  end, function(e)
    err, done = e, true
  end)
  vim.wait(20000, function()
    return done
  end)
  assert(done, "timed out")
  if err then
    error(err, 0)
  end
end

describe("git", function()
  it("reads owner and name from remote URLs", function()
    eq({ "acme", "web" }, { git.parse_remote("git@github.com:acme/web.git") })
    eq({ "acme", "web" }, { git.parse_remote("https://github.com/acme/web") })
    eq({ "acme", "web.js" }, { git.parse_remote("ssh://git@github.com/acme/web.js.git") })
    eq({}, { git.parse_remote("git@gitlab.com:acme/web.git") })
  end)

  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  dir = vim.uv.fs_realpath(dir)
  sh(dir, "init", "-q", "-b", "main")
  write(dir .. "/src/a.txt", "one\ntwo\nthree\n")
  write(dir .. "/src/old name.txt", "keep\nthis\ntext\nas\nit\nis\n")
  write(dir .. "/gone.txt", "bye\n")
  write(dir .. "/.gitattributes", "*.gen.txt linguist-generated\n")
  sh(dir, "add", "-A")
  sh(dir, "commit", "-q", "-m", "base")
  local base = sh(dir, "rev-parse", "HEAD")
  sh(dir, "checkout", "-q", "-b", "feature")
  write(dir .. "/src/a.txt", "one\n2\nthree\nfour\n")
  sh(dir, "mv", "src/old name.txt", "src/new name.txt")
  sh(dir, "rm", "-q", "gone.txt")
  write(dir .. "/out.gen.txt", "x\n")
  write(dir .. "/bin.dat", "a\0b\0c")
  sh(dir, "add", "-A")
  sh(dir, "commit", "-q", "-m", "change")
  local head = sh(dir, "rev-parse", "HEAD")
  sh(dir, "remote", "add", "origin", "https://github.com/acme/web.git")
  sh(dir, "remote", "add", "upstream", "git@github.com:upstream-org/web.git")

  it("prefers upstream over origin, unless told otherwise", function()
    local repo = git.github_repo(dir)
    eq({ "upstream-org", "web", "upstream" }, { repo.owner, repo.name, repo.remote })
    config.setup({ remote = "origin" })
    eq("acme", git.github_repo(dir).owner)
    config.setup({})
  end)

  it("lists changed files with status, counts and renames", function()
    wait(function()
      local files = git.changed_files(dir, base, head)
      local seen = {}
      for _, f in ipairs(files) do
        seen[f.path] = ("%s +%d -%d%s%s"):format(f.status, f.additions, f.deletions, f.binary and " binary" or "",
          f.old_path and (" from " .. f.old_path) or "")
      end
      eq({
        ["src/a.txt"] = "M +2 -1",
        ["src/new name.txt"] = "R +0 -0 from src/old name.txt",
        ["gone.txt"] = "D +0 -1",
        ["out.gen.txt"] = "A +1 -0",
        ["bin.dat"] = "A +0 -0 binary",
      }, seen)
    end)
  end)

  it("reads many blobs in one go and skips missing ones", function()
    wait(function()
      local specs = { base .. ":src/a.txt", head .. ":src/a.txt", head .. ":gone.txt", head .. ":src/new name.txt" }
      local contents = git.contents(dir, specs)
      eq("one\ntwo\nthree\n", contents[specs[1]])
      eq("one\n2\nthree\nfour\n", contents[specs[2]])
      eq(nil, contents[specs[3]])
      eq("keep\nthis\ntext\nas\nit\nis\n", contents[specs[4]])
    end)
  end)

  it("reads git attributes at a commit", function()
    wait(function()
      local attrs = git.attrs(dir, head, { "out.gen.txt", "src/a.txt" })
      eq("set", attrs["out.gen.txt"]["linguist-generated"])
      eq(nil, attrs["src/a.txt"])
    end)
  end)

  it("creates a worktree pinned to a commit and moves it on request", function()
    local trees = vim.fn.tempname()
    config.setup({ worktree_dir = trees })
    wait(function()
      local path = assert(git.worktree(dir, "acme-web-1", base))
      eq(base, sh(path, "rev-parse", "HEAD"))
      eq(1, vim.fn.filereadable(path .. "/gone.txt"))
      eq("feature", sh(dir, "rev-parse", "--abbrev-ref", "HEAD"), "the main checkout must not move")
      eq(path, git.worktree(dir, "acme-web-1", head))
      eq(head, sh(path, "rev-parse", "HEAD"))
      -- Dependencies installed in the main clone become visible in the worktree.
      vim.fn.mkdir(dir .. "/node_modules/pkg", "p")
      vim.fn.mkdir(dir .. "/src/node_modules", "p")
      eq(2, git.link_dependencies(dir, path, { "node_modules" }))
      eq(1, vim.fn.isdirectory(path .. "/node_modules/pkg"))
      eq("link", vim.uv.fs_lstat(path .. "/src/node_modules").type)
      eq(0, git.link_dependencies(dir, path, { "node_modules" }), "linking twice changes nothing")
      git.remove_worktree(dir, "acme-web-1")
      eq(0, vim.fn.isdirectory(path))
    end)
    config.setup({})
  end)
end)

describe("directory changes", function()
  it("are not announced when a tab switch lands outside any repository", function()
    local session = require("nvim-review.session")
    local start = vim.uv.cwd()
    local project, plain = vim.fn.tempname(), vim.fn.tempname()
    vim.fn.mkdir(project .. "/.git", "p")
    vim.fn.mkdir(plain, "p")
    local seen = {}
    local id = vim.api.nvim_create_autocmd("DirChanged", {
      callback = function() seen[#seen + 1] = vim.fs.basename(vim.uv.cwd()) end,
    })
    require("nvim-review.git").guard_directory_changes()
    vim.cmd.cd(plain)
    vim.cmd.tabnew()
    vim.cmd.tcd(project)
    seen = {}

    -- No pull request open: nothing is held back.
    vim.cmd.tabprevious()
    vim.cmd.tabnext()
    eq({ vim.fs.basename(plain), vim.fs.basename(project) }, seen)

    session.sessions.fake = {}
    seen = {}
    vim.cmd.tabprevious()
    eq(vim.uv.fs_realpath(plain), vim.uv.fs_realpath(vim.uv.cwd()), "the directory still changes")
    vim.wait(20)
    vim.cmd.tabnext()
    eq({ vim.fs.basename(project) }, seen, "into the repository is announced, out of it is not")
    vim.wait(20)
    eq("", vim.o.eventignore)

    session.sessions.fake = nil
    vim.api.nvim_del_autocmd(id)
    vim.cmd.tabclose()
    vim.cmd.cd(start)
  end)
end)
