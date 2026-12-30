local M = {}

local links = {
  Title = "Title",
  Dim = "Comment",
  Text = "Normal",
  Section = "Label",
  Number = "Number",
  Author = "Identifier",
  Repo = "Directory",
  Path = "Comment",
  File = "Directory",
  FileHeader = "CursorLine",
  Add = "Added",
  Del = "Removed",
  Change = "Changed",
  AddLine = "DiffAdd",
  DelLine = "DiffDelete",
  AddWord = "DiffText",
  DelWord = "DiffText",
  Gutter = "LineNr",
  Gap = "Comment",
  Ok = "DiagnosticOk",
  Err = "DiagnosticError",
  Warn = "DiagnosticWarn",
  Info = "DiagnosticInfo",
  Unread = "DiagnosticInfo",
  Border = "FloatBorder",
  BorderPending = "DiagnosticWarn",
  BorderResolved = "Comment",
  Pending = "DiagnosticWarn",
  Key = "Special",
  TabActive = "TabLineSel",
  TabInactive = "TabLine",
  Label = "Constant",
  Draft = "Comment",
  Reviewed = "DiagnosticOk",
  Link = "Underlined",
}

local badge_colors = {
  "#7aa2f7", "#9ece6a", "#e0af68", "#f7768e", "#bb9af7", "#7dcfff", "#ff9e64", "#73daca",
}

function M.setup()
  for name, target in pairs(links) do
    vim.api.nvim_set_hl(0, "NvimReview" .. name, { link = target, default = true })
  end
  for i, color in ipairs(badge_colors) do
    vim.api.nvim_set_hl(0, "NvimReviewBadge" .. i, { fg = "#1a1b26", bg = color, bold = true, default = true })
    vim.api.nvim_set_hl(0, "NvimReviewBadgeEdge" .. i, { fg = color, default = true })
  end
end

--- A stable badge colour index for a login.
function M.badge_index(login)
  local sum = 0
  for i = 1, #login do
    sum = (sum * 31 + login:byte(i)) % 100003
  end
  return sum % #badge_colors + 1
end

local lang_cache = {}
--- Tree-sitter language for a file path, or nil when no parser is installed.
function M.lang_for(path, text)
  local ft = vim.filetype.match({ filename = path })
  if not ft and text then
    -- Some extensions (.ts, for one) are only settled by the file's contents.
    local head = vim.split(text:sub(1, 4000), "\n", { plain = true })
    ft = vim.filetype.match({ filename = path, contents = head })
  end
  if not ft then
    -- Extensions Neovim will not decide without a real buffer.
    ft = ({ ts = "typescript", mts = "typescript", cts = "typescript" })[path:match("%.(%w+)$") or ""]
  end
  if not ft then
    return nil
  end
  if lang_cache[ft] == nil then
    local lang = vim.treesitter.language.get_lang(ft) or ft
    local ok = pcall(vim.treesitter.language.add, lang)
    local has = ok and pcall(vim.treesitter.language.inspect, lang)
    lang_cache[ft] = has and lang or false
  end
  return lang_cache[ft] or nil
end

local scope_words = {
  "function", "method", "class", "interface", "object", "impl", "struct", "enum", "module",
  "namespace", "trait", "constructor", "lambda_literal",
}

--- Parse `text` and return a function that names the scope enclosing a row:
--- the first line of the nearest function or type that starts above it.
function M.scopes(text, lang, lines)
  local ok, parser = pcall(vim.treesitter.get_string_parser, text, lang)
  if not ok or not parser then
    return function() end
  end
  local trees = parser:parse()
  local root = trees and trees[1] and trees[1]:root()
  if not root then
    return function() end
  end
  return function(row) -- 0-based
    local line = lines[row + 1] or ""
    local col = #(line:match("^%s*") or "")
    local node = root:named_descendant_for_range(row, col, row, col)
    while node do
      local sr = node:range()
      if sr < row then
        local kind = node:type()
        for _, word in ipairs(scope_words) do
          if kind:find(word, 1, true) then
            return vim.trim(lines[sr + 1] or ""), sr
          end
        end
      end
      node = node:parent()
    end
  end
end

local skip = { spell = true, nospell = true, conceal = true, none = true }

--- Syntax highlights for a piece of text, by row.
--- @param text string
--- @param lang string
--- @return table<integer, { [1]: integer, [2]: integer, [3]: string }[]>  row (0-based) -> { start_col, end_col (-1 = end of line), hl }
function M.captures(text, lang)
  local rows = {}
  local ok, parser = pcall(vim.treesitter.get_string_parser, text, lang)
  if not ok or not parser then
    return rows
  end
  if not pcall(function()
    parser:parse(true)
  end) then
    return rows
  end
  local function put(row, sc, ec, hl)
    local list = rows[row]
    if not list then
      list = {}
      rows[row] = list
    end
    list[#list + 1] = { sc, ec, hl }
  end
  parser:for_each_tree(function(tstree, ltree)
    local tree_lang = ltree:lang()
    local query = vim.treesitter.query.get(tree_lang, "highlights")
    if not query then
      return
    end
    for id, node in query:iter_captures(tstree:root(), text) do
      local name = query.captures[id]
      if name:sub(1, 1) ~= "_" and not skip[name] then
        local hl = "@" .. name .. "." .. tree_lang
        local sr, sc, er, ec = node:range()
        if sr == er then
          put(sr, sc, ec, hl)
        else
          put(sr, sc, -1, hl)
          for r = sr + 1, er - 1 do
            put(r, 0, -1, hl)
          end
          if ec > 0 then
            put(er, 0, ec, hl)
          end
        end
      end
    end
  end)
  return rows
end

return M
