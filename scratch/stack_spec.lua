local stack = require("scratch.stack")

describe("stack", function()
  it("pushes a value", function()
    local s = stack.new()
    stack.push(s, 1)
    assert(stack.size(s) == 1)
  end)

  it("pops the last value", function()
    local s = stack.new()
    stack.push(s, 1)
    assert(stack.pop(s) == 1)
    assert(stack.size(s) == 0)
  end)

  it("peeks without removing", function()
    local s = stack.new()
    stack.push(s, 7)
    assert(stack.peek(s) == 7)
    assert(stack.size(s) == 1)
  end)
end)
-- scratch
