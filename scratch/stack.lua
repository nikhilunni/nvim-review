local M = {}

function M.new()
  return { items = {} }
end

function M.push(stack, value)
  table.insert(stack.items, value)
end

function M.pop(stack)
  return table.remove(stack.items)
end

function M.size(stack)
  return #stack.items
end

return M
