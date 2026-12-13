if vim.env.NVIM and vim.env.NVIM ~= "" and vim.env.MY_TERM_NO_REMOTE ~= "1" then
  local ok, nested = pcall(require, "my.term.nested")
  if ok then
    nested.try_open_in_parent()
  end
end

require("config.options")
require("config.tabline")
require("config.statusline")
require("config.lazy")
require("config.keymaps")
require("config.dir")

