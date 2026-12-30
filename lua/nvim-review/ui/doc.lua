-- Builds a buffer's text, highlights and per-line data in one pass.
local Doc = {}
Doc.__index = Doc

function Doc.new()
  return setmetatable({ lines = {}, marks = {}, data = {}, line_opts = {} }, Doc)
end

--- Append a line. `chunks` is a string or a list of { text, hl_group }.
--- `data` is whatever the screen wants to find again from the cursor line.
--- `opts.line_hl` highlights the whole line; `opts.marks` adds raw extmarks
--- ({ col, end_col, hl, priority }) relative to the line.
function Doc:add(chunks, data, opts)
  local row = #self.lines
  local text, col = {}, 0
  if type(chunks) == "string" then
    chunks = { { chunks } }
  end
  for _, chunk in ipairs(chunks) do
    local s, hl = chunk[1] or "", chunk[2]
    -- A buffer line cannot hold a line break.
    if s:find("\n", 1, true) then
      s = s:gsub("\n", " ")
    end
    text[#text + 1] = s
    if hl and #s > 0 then
      self.marks[#self.marks + 1] = { row, col, col + #s, hl, chunk[3] }
    end
    col = col + #s
  end
  self.lines[row + 1] = table.concat(text)
  self.data[row + 1] = data
  if opts then
    self.line_opts[row + 1] = opts
    for _, m in ipairs(opts.marks or {}) do
      self.marks[#self.marks + 1] = { row, m[1], m[2], m[3], m[4] }
    end
  end
  return row + 1
end

function Doc:blank(data)
  return self:add("", data)
end

function Doc:count()
  return #self.lines
end

--- Write the document into `buf`, replacing everything in namespace `ns`.
function Doc:render(buf, ns)
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, self.lines)
  vim.bo[buf].modifiable = false
  vim.bo[buf].modified = false
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  for _, m in ipairs(self.marks) do
    local row, col, end_col, hl, priority = m[1], m[2], m[3], m[4], m[5]
    local len = #self.lines[row + 1]
    if end_col == -1 or end_col > len then
      end_col = len
    end
    if col < end_col then
      pcall(vim.api.nvim_buf_set_extmark, buf, ns, row, col, {
        end_col = end_col,
        hl_group = hl,
        priority = priority,
      })
    end
  end
  for row, opts in pairs(self.line_opts) do
    if opts.line_hl then
      pcall(vim.api.nvim_buf_set_extmark, buf, ns, row - 1, 0, { line_hl_group = opts.line_hl })
    end
  end
end

return Doc
