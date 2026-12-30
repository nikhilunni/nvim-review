-- Language-server lookups from the diff, answered by the real file in the worktree.
local async = require("nvim-review.async")
local diffdata = require("nvim-review.diffdata")
local util = require("nvim-review.util")

local M = {}

local capability = {
  hover = "hoverProvider",
  definition = "definitionProvider",
  references = "referencesProvider",
}

--- Wait for a client that can answer `method` on `buf`.
local function wait_for_client(buf, method, timeout, quiet)
  local waited, told = 0, quiet == true
  while waited < timeout do
    for _, client in ipairs(vim.lsp.get_clients({ bufnr = buf })) do
      if client.server_capabilities and client.server_capabilities[capability[method]] and client.initialized then
        return client
      end
    end
    if waited >= 600 and not told then
      told = true
      util.notify("Waiting for the language server to start…")
    end
    async.sleep(150)
    waited = waited + 150
  end
  return nil
end

local function hover_client(buf)
  if not vim.api.nvim_buf_is_loaded(buf) then
    return nil
  end
  for _, client in ipairs(vim.lsp.get_clients({ bufnr = buf })) do
    if client.server_capabilities and client.server_capabilities.hoverProvider and client.initialized then
      return client
    end
  end
end

--- Is a hover-capable server for this kind of file already running?
local function server_running_for(path)
  local ft = vim.filetype.match({ filename = path })
  if not ft then
    return false
  end
  for _, client in ipairs(vim.lsp.get_clients()) do
    if client.server_capabilities and client.server_capabilities.hoverProvider then
      for buf in pairs(client.attached_buffers or {}) do
        if vim.api.nvim_buf_is_valid(buf) and vim.bo[buf].filetype == ft then
          return true
        end
      end
    end
  end
  return false
end

--- Show the real file in a floating window and hover once its server is up.
local function peek(path, line, col, label)
  local buf = vim.fn.bufadd(path)
  local width = math.min(110, vim.o.columns - 8)
  local height = math.min(22, vim.o.lines - 8)
  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    width = width,
    height = height,
    row = math.floor((vim.o.lines - height) / 2) - 1,
    col = math.floor((vim.o.columns - width) / 2),
    border = "rounded",
    title = (" %s:%d "):format(label, line),
    footer = " starting the language server… · q close ",
    footer_pos = "left",
  })
  vim.bo[buf].buflisted = false
  pcall(vim.api.nvim_win_set_cursor, win, { math.min(line, vim.api.nvim_buf_line_count(buf)), col })
  vim.cmd("normal! zz")
  local function close()
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_close(win, true)
    end
  end
  vim.keymap.set("n", "q", close, { buffer = buf, nowait = true })
  vim.api.nvim_create_autocmd("WinClosed", {
    pattern = tostring(win),
    once = true,
    callback = function()
      pcall(vim.keymap.del, "n", "q", { buffer = buf })
    end,
  })
  async.run(function()
    local client = wait_for_client(buf, "hover", 30000, true)
    if not vim.api.nvim_win_is_valid(win) or vim.api.nvim_get_current_win() ~= win then
      return
    end
    if not client then
      vim.api.nvim_win_set_config(win, { footer = " no language server with hover attached · q close ", footer_pos = "left" })
      return
    end
    vim.api.nvim_win_set_config(win, { footer = " q close · K hover again ", footer_pos = "left" })
    vim.lsp.buf.hover()
  end)
end

--- Run `method` ("hover" | "definition" | "references") for a position in a changed file.
function M.request(s, file, line, col, method)
  if file.status == "D" then
    util.notify("This file is deleted in the pull request.")
    return
  end
  if method ~= "hover" then
    require("nvim-review.ui.overlay").open(s, file, line, col, function(buf)
      async.run(function()
        local client = wait_for_client(buf, method, 20000)
        if not client then
          util.warn("No language server that supports this attached to " .. vim.fs.basename(file.path) .. ".")
          return
        end
        if vim.api.nvim_get_current_buf() ~= buf then
          return
        end
        if method == "definition" then
          vim.lsp.buf.definition()
        else
          vim.lsp.buf.references()
        end
      end)
    end)
    return
  end

  async.run(function()
    local ok, root = pcall(diffdata.worktree_async, s)
    if not ok then
      util.warn(root)
      return
    end
    local path = root .. "/" .. file.path
    local origin = vim.api.nvim_get_current_buf()
    local buf = vim.fn.bufadd(path)
    local client = hover_client(buf)

    -- A server of this kind is already running: attaching another buffer to
    -- it works without the buffer being on screen.
    if not client and server_running_for(path) then
      if not vim.api.nvim_buf_is_loaded(buf) then
        vim.fn.bufload(buf)
        vim.api.nvim_buf_call(buf, function()
          if vim.bo.filetype == "" then
            vim.cmd("silent! filetype detect")
          end
        end)
      end
      client = wait_for_client(buf, "hover", 3000, true)
    end

    if not client then
      -- First use of this language server. Many server plugins set
      -- themselves up from the current buffer, so show the real file in a
      -- window of its own while the server starts, then hover there.
      peek(path, line, col, file.path)
      return
    end

    local text = vim.api.nvim_buf_get_lines(buf, line - 1, line, false)[1] or ""
    local character = vim.str_utfindex(text, client.offset_encoding, math.min(col, #text), false)
    local params = {
      textDocument = { uri = vim.uri_from_fname(path) },
      position = { line = line - 1, character = character },
    }
    local err, result = async.await(function(cb)
      client:request("textDocument/hover", params, function(e, r)
        cb(e, r)
      end, buf)
    end)
    if vim.api.nvim_get_current_buf() ~= origin then
      return
    end
    if err or not result or not result.contents then
      util.notify("Nothing to show for this position.")
      return
    end
    local lines = vim.lsp.util.convert_input_to_markdown_lines(result.contents)
    if #lines == 0 then
      util.notify("Nothing to show for this position.")
      return
    end
    vim.lsp.util.open_floating_preview(lines, "markdown", { border = "rounded", focus_id = "nvim-review-hover" })
  end)
end

return M
