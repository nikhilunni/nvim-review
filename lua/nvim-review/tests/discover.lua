-- Finds test cases in source text with tree-sitter, so the same lookup works
-- on a file's old and new contents alike.
local M = {}

local function set(list)
  local out = {}
  for _, v in ipairs(list) do
    out[v] = true
  end
  return out
end

local js_tests = set({ "it", "test", "specify" })
local js_groups = set({ "describe", "context", "suite" })

local js_query = [[
(call_expression
  function: [
    (identifier) @fn
    (member_expression object: (identifier) @fn)
  ]
  arguments: (arguments . [
    (string (string_fragment) @name)
    (template_string) @name
  ])) @def
]]

local function js_kind(c)
  if js_tests[c.fn] then
    return "test"
  elseif js_groups[c.fn] then
    return "group"
  end
end

local kotest_tests = set({ "test", "it", "should", "then", "scenario", "expect", "xtest", "xit" })
local kotest_groups = set({ "describe", "context", "given", "when", "feature", "and" })

---@type table<string, { query: string, kind: fun(captures: table<string, string>): "test"|"group"|nil }[]>
local specs = {
  kotlin = {
    {
      query = [[
        (function_declaration
          (modifiers (annotation) @ann)
          (simple_identifier) @name) @def
      ]],
      kind = function(c)
        return c.ann:find("Test") and "test" or nil
      end,
    },
    {
      query = [[
        (call_expression
          (simple_identifier) @fn
          (call_suffix
            (value_arguments . (value_argument (string_literal) @name))
            (annotated_lambda))) @def
      ]],
      kind = function(c)
        if kotest_tests[c.fn] then
          return "test"
        elseif kotest_groups[c.fn] then
          return "group"
        end
      end,
    },
  },
  java = {
    {
      query = [[
        (method_declaration
          (modifiers [
            (marker_annotation name: (identifier) @ann)
            (annotation name: (identifier) @ann)
          ])
          name: (identifier) @name) @def
      ]],
      kind = function(c)
        return c.ann:find("Test") and "test" or nil
      end,
    },
  },
  go = {
    {
      query = [[ (function_declaration name: (identifier) @name) @def ]],
      kind = function(c)
        return (c.name:find("^Test") or c.name:find("^Benchmark") or c.name:find("^Fuzz") or c.name:find("^Example"))
          and "test" or nil
      end,
    },
  },
  python = {
    {
      query = [[ (function_definition name: (identifier) @name) @def ]],
      kind = function(c)
        return c.name:find("^test") and "test" or nil
      end,
    },
    {
      query = [[ (class_definition name: (identifier) @name) @def ]],
      kind = function(c)
        return c.name:find("^Test") and "group" or nil
      end,
    },
  },
  rust = {
    {
      query = [[ ((attribute_item) @ann . (function_item name: (identifier) @name) @def) ]],
      kind = function(c)
        return c.ann:find("test") and "test" or nil
      end,
    },
  },
  lua = {
    {
      query = [[
        (function_call
          name: (identifier) @fn
          arguments: (arguments . (string content: (string_content) @name))) @def
      ]],
      kind = function(c)
        if c.fn == "it" or c.fn == "test" then
          return "test"
        elseif c.fn == "describe" or c.fn == "context" then
          return "group"
        end
      end,
    },
  },
  ruby = {
    {
      query = [[
        (call
          method: (identifier) @fn
          arguments: (argument_list . (string (string_content) @name))) @def
      ]],
      kind = function(c)
        if c.fn == "it" or c.fn == "specify" or c.fn == "test" then
          return "test"
        elseif c.fn == "describe" or c.fn == "context" then
          return "group"
        end
      end,
    },
  },
  zig = {
    {
      query = [[ (test_declaration [(string) (identifier)] @name) @def ]],
      kind = function()
        return "test"
      end,
    },
  },
  javascript = { { query = js_query, kind = js_kind } },
  typescript = { { query = js_query, kind = js_kind } },
  tsx = { { query = js_query, kind = js_kind } },
}

local compiled = {}
local function queries_for(lang)
  if compiled[lang] == nil then
    local list = {}
    for _, spec in ipairs(specs[lang] or {}) do
      local ok, query = pcall(vim.treesitter.query.parse, lang, spec.query)
      if ok then
        list[#list + 1] = { query = query, kind = spec.kind }
      end
    end
    compiled[lang] = list
  end
  return compiled[lang]
end

--- Whether test discovery knows this language.
function M.supports(lang)
  return lang ~= nil and specs[lang] ~= nil and #queries_for(lang) > 0
end

local function clean(name)
  name = name:gsub("^[`\"']", ""):gsub("[`\"']$", "")
  return (name:gsub("%s+", " "))
end

---@class NvimReviewTestCase
---@field name string        full name, including enclosing groups
---@field range integer[]    { first_line, last_line } (1-based, inclusive)

--- Test cases in `text`.
---@return NvimReviewTestCase[]
function M.cases(text, lang)
  if not text or text == "" or not M.supports(lang) then
    return {}
  end
  local ok, parser = pcall(vim.treesitter.get_string_parser, text, lang)
  if not ok then
    return {}
  end
  local trees = parser:parse()
  local root = trees and trees[1] and trees[1]:root()
  if not root then
    return {}
  end
  local found, seen = {}, {}
  for _, q in ipairs(queries_for(lang)) do
    for _, match in q.query:iter_matches(root, text, 0, -1, { all = true }) do
      local captures, def = {}, nil
      for id, nodes in pairs(match) do
        local name = q.query.captures[id]
        local node = nodes[#nodes]
        if name == "def" then
          def = node
        else
          captures[name] = vim.treesitter.get_node_text(node, text)
        end
      end
      local kind = def and captures.name and q.kind(captures)
      if kind then
        local sr, _, er, ec = def:range()
        if ec == 0 and er > sr then
          er = er - 1
        end
        -- An attribute sitting above the definition belongs to the test.
        local key = sr .. ":" .. er .. ":" .. kind
        if not seen[key] then
          seen[key] = true
          found[#found + 1] = { kind = kind, name = clean(captures.name), first = sr + 1, last = er + 1 }
        end
      end
    end
  end
  table.sort(found, function(a, b)
    if a.first ~= b.first then
      return a.first < b.first
    end
    return a.last > b.last
  end)
  local cases, stack = {}, {}
  for _, item in ipairs(found) do
    while #stack > 0 and stack[#stack].last < item.first do
      stack[#stack] = nil
    end
    if item.kind == "group" then
      stack[#stack + 1] = item
    else
      local parts = {}
      for _, group in ipairs(stack) do
        parts[#parts + 1] = group.name
      end
      parts[#parts + 1] = item.name
      cases[#cases + 1] = { name = table.concat(parts, " › "), range = { item.first, item.last } }
    end
  end
  return cases
end

return M
