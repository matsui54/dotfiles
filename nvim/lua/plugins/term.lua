require('my.term').setup()

vim.keymap.set({ 'n', 't' }, [[<C-\><C-\>]], function()
  require('my.term').toggle('vertical')
end, { silent = true, desc = 'Term: toggle vertical' })

vim.keymap.set({ 'n', 't' }, [[<C-\>j]], function()
  require('my.term').open_horizontal()
end, { silent = true, desc = 'Term: open/split horizontal' })

vim.keymap.set({ 'n', 't' }, [[<C-\>f]], function()
  require('my.term').toggle('float')
end, { silent = true, desc = 'Term: toggle float' })

vim.keymap.set({ 'n', 't' }, [[<C-\>n]], function()
  require('my.term').new()
end, { silent = true, desc = 'Term: new terminal' })

vim.keymap.set({ 'n', 't' }, [[<C-\>l]], function()
  require('my.term').list()
end, { silent = true, desc = 'Term: list terminals' })

vim.keymap.set({ 'n', 't' }, [[<C-\>z]], function()
  require('my.term').zoom()
end, { silent = true, desc = 'Term: toggle zoom' })

vim.keymap.set({ 'n', 't' }, [[<C-\>r]], function()
  require('my.term').rotate()
end, { silent = true, desc = 'Term: rotate layout' })

vim.keymap.set('n', [[<C-\>s]], function()
  require('my.term').send_current_line()
end, { silent = true, desc = 'Term: send current line' })

vim.keymap.set('x', [[<C-\>s]], function()
  require('my.term').send_visual()
end, { silent = true, desc = 'Term: send visual selection' })

vim.keymap.set({ 'n', 't', 'i' }, [[<C-\>p]], function()
  require('my.term').prompt()
end, { silent = true, desc = 'Term: toggle/focus prompt buffer' })

return {}
