if vim.g.loaded_nvim_review then
  return
end
vim.g.loaded_nvim_review = true

vim.api.nvim_create_user_command("Review", function(cmd)
  require("nvim-review").command(cmd.args)
end, {
  nargs = "?",
  complete = function(lead)
    return vim.tbl_filter(function(word)
      return word:find(lead, 1, true) == 1
    end, { "inbox", "clean", "restart", "log", "ping" })
  end,
  desc = "Review pull requests: no argument opens the inbox; a number, owner/name#number or URL opens one; `clean` removes unused worktrees; `restart` reloads the plugin; `log` shows its messages; `ping` tries out a notification",
})
