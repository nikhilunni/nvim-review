# nvim-review

Review GitHub pull requests without leaving Neovim.

- **Inbox** of pull requests waiting on you, and of your own.
- **Overview** of one pull request: description, reviewers, checks, merge state, activity.
- **Diff** of every changed file in one scrollable buffer, with comment threads inline.
- **Real files**: press `<CR>` on any line to open the actual file from the pull request, with
  the changes drawn over it and your language server, tree-sitter and keymaps all working.
- **Test files as test lists**: a changed test file is shown as the tests that were added,
  changed or removed. Run them through Neotest from the list.

## Requirements

- Neovim 0.11 or newer
- `git`
- The [GitHub CLI](https://cli.github.com) `gh`, logged in (`gh auth login`)

Nothing else is required. These are used when present:

| Optional | Adds |
|---|---|
| [Neotest](https://github.com/nvim-neotest/neotest) | Running changed tests from the diff |
| Tree-sitter parsers | Syntax colours in the diff, test lists, function names on folded code |
| Language servers | Hover, definition and references from the diff and in real files |
| kitty or Ghostty | Author pictures in comment boxes (initials elsewhere) |

Run `:checkhealth nvim-review` to see what was found and how to fix anything missing.

## Install

With [lazy.nvim](https://github.com/folke/lazy.nvim):

```lua
{ "nikhilunni/nvim-review", cmd = "Review" }
```

No `setup()` call is needed. Then:

```vim
:Review                 " the inbox
:Review 123             " pull request 123 of the current repository
:Review owner/name#123  " any pull request
:Review <url>           " a pull request URL
:Review clean           " remove worktrees that are no longer in use
:Review restart         " reload the plugin's code and reopen what was open
```

## How it works

**Scope.** Opened inside a repository with a GitHub remote, the inbox lists that repository's
pull requests; anywhere else it lists all of yours. `a` switches between the two.

**Your checkout is never touched.** Each pull request gets its own git worktree under
Neovim's cache directory, created from your local clone and pinned to the pull request's
head commit. Clones are found in the current directory and under `clone_roots`
(default `~/Projects`). Without a clone the diff is still readable, straight from GitHub;
opening real files and running tests need one.

**Comments** you add go into a pending review on GitHub, so they survive restarts and show
on github.com. `S` submits the review (approve, request changes or comment), then closes the
pull request and returns to the inbox; set `after_submit = "stay"` to keep it open.

**Stacked pull requests.** When a pull request's base branch is another open pull request's
branch, the overview lists the whole stack in merge order, with each layer's review and check
state. `]s` and `[s` step up and down the stack and keep you on the screen you were on, so a
stack can be reviewed diff by diff. The diff of a layer shows only that layer's changes.

Every screen lists its keys under `g?`.

## Keys

### Inbox

| Key | Action |
|---|---|
| `<CR>` / `o` | Open the pull request |
| `d` | Open straight to the diff |
| `1` `2` `3`, `<Tab>` | To review / Created / All |
| `]]` `[[` | Next / previous section |
| `/` | Filter: text, `author:x`, `label:x`, `review:unapproved` (or `approved`, `changes`), `checks:failing`, `draft:no`, `repo:x`. Terms combine. `<Tab>` completes term names and values, including authors, labels and repositories in the inbox. |
| `s` | Snooze or unsnooze |
| `S` | Show or hide snoozed |
| `a` | This repository / all repositories |
| `gx` `y` | Open on GitHub / copy the URL |
| `R` `q` | Refresh / close |

A `●` marks unread. `[*]` after the size means tests, docs and generated files were left out
of the count.

### Overview

| Key | Action |
|---|---|
| `d` / `<Tab>` | Diff |
| `A` | Approve |
| `S` | Submit review… |
| `C` | Comment on the pull request |
| `r` | Request or re-request a reviewer |
| `M` | Merge, auto-merge or merge queue… |
| `U` | Update the branch from its base |
| `c` | Checks (`<CR>` opens one, `r` reruns failed jobs) |
| `D` | Draft / ready for review |
| `X` | Close or reopen |
| `]s` `[s` | Next / previous pull request in the stack |
| `<CR>` | Open the pull request under the cursor (in the stack list) |
| `gi` | Go to the inbox, keeping this pull request open |
| `]]` `[[` `gx` `R` `q` | Sections, browser, refresh, close (back to the inbox) |

Anything that writes to GitHub asks first.

### Diff

| Group | Keys |
|---|---|
| Move | `}` `{` paragraph (blank line, fold or file) · `]c` `[c` change · `]f` `[f` file · `]t` `[t` thread · `]u` `[u` unreviewed file · `]p` `[p` your pending comments · `]s` `[s` stack · `gf` file… · `gs` changed function… |
| Fold | `<Tab>` file, test or thread under the cursor · `zM` `zR` all files · `+` `-` more / less context · `ge` whole file · `gS` test list / plain diff |
| Explore | `<CR>` open the real file · `gd` definition · `K` hover · `grr` references |
| Comment | `c` comment (line, or selection in visual mode; on a thread: reply) · `s` suggest a change · `gC` whole file · `r` reply · `x` resolve · `e` edit · `dd` delete · `ga` react |
| Review | `m` mark file reviewed · `S` submit · `A` approve |
| Tests | `t` run the test under the cursor · `T` run the file's changed tests · `gT` run all changed tests · `gO` test output |
| View | `o` overview · `gi` inbox · `gc` choose commits · `gh` hide reviewed files · `gx` browser · `R` refresh · `q` close |

### In a real file

Normal editing keys are left alone. Motions match the diff: `]c` `[c`, `]f` `[f`, `]t` `[t`.
`<BS>` returns to the diff at the line you were on. Actions sit under a prefix
(default `<leader>r`):

| Key | Action |
|---|---|
| `<leader>rc` | Comment on the line or selection |
| `<leader>rs` | Suggest a change |
| `<leader>rr` `rx` `re` | Reply to, resolve, edit the thread on this line |
| `<leader>rK` | Open the thread on this line in a window |
| `<leader>rz` | Fold or unfold the thread on this line |
| `<leader>rm` | Mark the file reviewed |
| `<leader>rt` | Run the nearest test |
| `<leader>ro` | Show or hide the changes |
| `<leader>rS` | Submit review… |
| `<leader>r?` | List these keys |

### Writing a comment

`<C-s>` (or `:w`) adds it to your pending review. `<M-s>` posts it right away. `<C-c>` closes
the editor and keeps the text as a draft for next time. `@` completes names of people on the
pull request.

## Options

All optional. Defaults:

```lua
require("nvim-review").setup({
  inbox = {
    scope = "auto",        -- "auto" | "repo" | "all"
    limit = 50,            -- rows per section
  },
  remote = "auto",         -- "auto" prefers `upstream` over `origin`
  clone_roots = { "~/Projects" },
  link_dependencies = { "node_modules" }, -- symlinked from your clone into worktrees
  cache = { inbox = 120, stack = 300 },  -- seconds to reuse an answer from GitHub; 0 = off
  after_submit = "inbox",  -- or "stay": keep the pull request open after submitting a review
  avatars = true,          -- false: always initials
  avatar_terminals = {},   -- extra $TERM_PROGRAM values that can draw inline images
  prefix = "<leader>r",    -- for actions in real files
  context = 3,             -- unchanged lines around each change
  thread_width = 84,
  tests = { preview = true, patterns = {} },  -- patterns: extra globs for test files
  generated = {},          -- extra globs for generated files
  merge_method = nil,      -- "squash" | "merge" | "rebase"; nil: repository default
  keymaps = {},            -- e.g. { diff = { reviewed = "v", next_hunk = "]h" } }
  github_host = "github.com",
})
```

`keymaps` has one table per screen (`inbox`, `overview`, `diff`, `file`). Map an action name
to a key, or to `false` to remove it. Action names are the first column of each screen's
table in the source (`lua/nvim-review/ui/*.lua`).

## Requests to GitHub

The plugin is careful with your API rate limit (5,000 points an hour). `:checkhealth nvim-review`
shows what is left.

| What | Remembered for | Why |
|---|---|---|
| Inbox lists | 2 minutes (`cache.inbox`) | They are four searches, the most expensive thing the plugin does. Switching scope or coming back to the inbox reuses them. The last lists are also kept on disk and shown at once on the next start while fresh ones load. |
| Stack membership | 5 minutes (`cache.stack`) | Which branch sits on which rarely changes. One lookup covers every pull request in the stack. |
| Commits behind base | For good | The answer for a pair of commits cannot change. |
| A pull request's description, checks and threads | Not at all | This is what you are reviewing. |

After you comment, reply, edit, resolve or react, only the threads are loaded again. After you
submit a review, the inbox moves the pull request itself and asks GitHub nothing. `R` on any
screen always asks GitHub again.

## Notes

- **Tests run in the pull request's worktree**, which has no installed dependencies or build
  output of its own. `link_dependencies` covers JavaScript projects; other toolchains may
  need a first build. If your own checkout is on the pull request's head commit, tests run
  there instead.
- **Test lists** are built for Kotlin, Java, Go, Python, Rust, Lua, Ruby, Zig, JavaScript and
  TypeScript when the tree-sitter parser is installed. Other test files show as plain diffs.
- **Comments can only be placed where GitHub accepts them**: on or within three lines of a
  change. Elsewhere the plugin offers a comment on the whole file.
- **Neotest in multi-project repositories.** Neotest only activates adapters for the
  directory it starts in. For test files it does not cover, the plugin asks the matching
  adapter directly; if that ever stops working after a Neotest update, register the plugin
  as a consumer:
  `require("neotest").setup({ consumers = { review = require("nvim-review.tests.neotest").consumer } })`

## Development

```sh
nvim --headless -u NONE -l tests/run.lua
```
