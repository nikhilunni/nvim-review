local M = {}

function M.new()
  return { items = {} }
end

function M.push(stack, value)
  table.insert(stack.items, value)
end

function M.pop(stack)
  if #stack.items == 0 then
    return nil, "empty"
  end
  return table.remove(stack.items)
end

function M.peek(stack)
  return stack.items[#stack.items]
end

function M.size(stack)
  return #stack.items
end

return M

-- layer 1: Add clear to the stack

-- layer 2: Add is_empty to the stack

-- layer 3: Document the stack module
