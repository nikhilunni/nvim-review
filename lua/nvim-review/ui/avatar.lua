-- Author marks in comment boxes: an inline image when the terminal can draw
-- one, otherwise a coloured initials badge.
local highlight = require("nvim-review.ui.highlight")

local M = {}

-- Filled in by ui/avatar_image.lua once the terminal has been probed.
M.image = nil

local function initials(login)
  local letters = login:gsub("%[bot%]$", ""):gsub("[^%w]", "")
  if letters == "" then
    letters = "??"
  end
  return (letters:sub(1, 2):upper() .. " "):sub(1, 2)
end

--- Chunks that draw `actor` ({ login, avatarUrl }). Always the same width for
--- a given mode, so columns line up.
function M.chunks(actor)
  local login = actor and actor.login or "ghost"
  if M.image then
    local chunk = M.image(login, actor and actor.avatarUrl)
    if chunk then
      return { chunk, { "  " } }
    end
  end
  local i = highlight.badge_index(login)
  return {
    { "▐", "NvimReviewBadgeEdge" .. i },
    { initials(login), "NvimReviewBadge" .. i },
    { "▌", "NvimReviewBadgeEdge" .. i },
  }
end

--- Display width of what chunks() returns.
function M.width()
  return 4
end

return M
