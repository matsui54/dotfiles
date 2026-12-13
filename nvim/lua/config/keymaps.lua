-- Insert mode escape
vim.keymap.set('i', 'jj', '<Esc>')

-- Terminal mode window navigation
vim.keymap.set('t', '<A-h>', [[<C-\><C-n><C-w>h]])
vim.keymap.set('t', '<A-j>', [[<C-\><C-n><C-w>j]])
vim.keymap.set('t', '<A-k>', [[<C-\><C-n><C-w>k]])
vim.keymap.set('t', '<A-l>', [[<C-\><C-n><C-w>l]])

-- Normal mode window navigation
vim.keymap.set('n', '<A-h>', '<C-w>h')
vim.keymap.set('n', '<A-j>', '<C-w>j')
vim.keymap.set('n', '<A-k>', '<C-w>k')
vim.keymap.set('n', '<A-l>', '<C-w>l')

-- Window resizing with Arrow keys (based on screen position)
vim.keymap.set('n', '<Up>', function()
  local pos = vim.fn.win_screenpos(0)
  if pos[1] < 3 then
    vim.cmd('wincmd -')
  else
    vim.cmd('wincmd +')
  end
end, { silent = true, desc = 'Resize window up' })

vim.keymap.set('n', '<Down>', function()
  local pos = vim.fn.win_screenpos(0)
  if pos[1] < 3 then
    vim.cmd('wincmd +')
  else
    vim.cmd('wincmd -')
  end
end, { silent = true, desc = 'Resize window down' })

vim.keymap.set('n', '<Right>', function()
  local pos = vim.fn.win_screenpos(0)
  if pos[2] < 3 then
    vim.cmd('wincmd >')
  else
    vim.cmd('wincmd <')
  end
end, { silent = true, desc = 'Resize window right' })

vim.keymap.set('n', '<Left>', function()
  local pos = vim.fn.win_screenpos(0)
  if pos[2] < 3 then
    vim.cmd('wincmd <')
  else
    vim.cmd('wincmd >')
  end
end, { silent = true, desc = 'Resize window left' })

-- Shift + Arrow keys (5 or 10 lines step)
vim.keymap.set('n', '<S-Up>', function()
  local pos = vim.fn.win_screenpos(0)
  if pos[1] < 3 then
    vim.cmd('5wincmd -')
  else
    vim.cmd('5wincmd +')
  end
end, { silent = true, desc = 'Resize window up (step 5)' })

vim.keymap.set('n', '<S-Down>', function()
  local pos = vim.fn.win_screenpos(0)
  if pos[1] < 3 then
    vim.cmd('5wincmd +')
  else
    vim.cmd('5wincmd -')
  end
end, { silent = true, desc = 'Resize window down (step 5)' })

vim.keymap.set('n', '<S-Right>', function()
  local pos = vim.fn.win_screenpos(0)
  if pos[2] < 3 then
    vim.cmd('10wincmd >')
  else
    vim.cmd('10wincmd <')
  end
end, { silent = true, desc = 'Resize window right (step 10)' })

vim.keymap.set('n', '<S-Left>', function()
  local pos = vim.fn.win_screenpos(0)
  if pos[2] < 3 then
    vim.cmd('10wincmd <')
  else
    vim.cmd('10wincmd >')
  end
end, { silent = true, desc = 'Resize window left (step 10)' })

-- Command-line mode shortcut with ;
vim.keymap.set({ 'n', 'x' }, ';', ':')

-- Tabpage operations
vim.keymap.set('n', '<Space>t', '<cmd>tabe<CR>', { desc = 'Open new tab' })
vim.keymap.set('n', '<C-j>', 'gT', { desc = 'Previous tab' })
vim.keymap.set('n', '<C-k>', 'gt', { desc = 'Next tab' })

-- Improved G (jump to end and center scroll with offset)
vim.keymap.set('n', 'G', 'Gzz7<C-y>')

-- Change local directory to current file's parent
vim.keymap.set('n', '<Leader>cd', '<cmd>tcd %:h<CR>', { desc = 'Change tab-local dir to file directory' })

-- Visual line movement
vim.keymap.set({ 'n', 'x' }, 'j', 'gj')
vim.keymap.set({ 'n', 'x' }, 'k', 'gk')

-- Command-line navigation (Readline style)
vim.keymap.set('c', '<C-a>', '<Home>')
vim.keymap.set('c', '<C-e>', '<End>')
vim.keymap.set('c', '<C-n>', '<Down>')
vim.keymap.set('c', '<C-p>', '<Up>')
vim.keymap.set('c', '<C-y>', '<C-r>*')
vim.keymap.set('c', '<C-f>', '<Right>')
vim.keymap.set('c', '<C-b>', '<Left>')

-- User commands
vim.api.nvim_create_user_command('Undotree', function()
  vim.cmd('packadd nvim.undotree')
  vim.cmd('Undotree')
end, { desc = 'Load and toggle undotree' })

vim.api.nvim_create_user_command('DiffTool', function()
  vim.cmd('packadd nvim.difftool')
  vim.cmd('DiffTool')
end, { desc = 'Load and launch difftool' })

-- Snippet jump keymaps (vim.snippet / vsnip migration)
vim.keymap.set({ 'i', 's' }, '<C-f>', function()
  if vim.snippet.active({ direction = 1 }) then
    return '<Cmd>lua vim.snippet.jump(1)<CR>'
  else
    return '<C-f>'
  end
end, { desc = 'Snippet: Jump next placeholder', expr = true, silent = true })

vim.keymap.set({ 'i', 's' }, '<C-b>', function()
  if vim.snippet.active({ direction = -1 }) then
    return '<Cmd>lua vim.snippet.jump(-1)<CR>'
  else
    return '<C-b>'
  end
end, { desc = 'Snippet: Jump prev placeholder', expr = true, silent = true })

-- Yank file/line reference for AI CLIs (agy / claude)
local function format_path_ref(path, opts)
  opts = opts or {}
  local norm_path = vim.fs.normalize(path)
  local cwd = vim.fs.normalize(opts.cwd or vim.fn.getcwd())
  local rel = vim.fs.relpath(cwd, norm_path)
  local display = (rel and rel ~= '' and not vim.startswith(rel, '..'))
    and rel
    or vim.fn.fnamemodify(norm_path, ':~')

  if opts.is_dir and display ~= '/' and not vim.endswith(display, '/') then
    display = display .. '/'
  end

  local ref = '@' .. display
  local l1, l2 = opts.l1, opts.l2
  if l1 and l2 then
    if l1 > l2 then
      l1, l2 = l2, l1
    end
    if l1 == l2 then
      ref = string.format('%s L%d', ref, l1)
    else
      ref = string.format('%s L%d-L%d', ref, l1, l2)
    end
  end
  return ref
end

local function format_dir_refs(buf, l1, l2)
  local dir = vim.api.nvim_buf_get_name(buf)
  if not dir or dir == '' then
    return nil
  end

  -- nvim.dir sets buffer-local cwd via :bcd, so resolve relative to tab/global cwd
  local cwd = vim.fn.getcwd(-1, 0)
  if l1 and l2 then
    if l1 > l2 then
      l1, l2 = l2, l1
    end
  else
    l1 = vim.fn.line('.')
    l2 = l1
  end

  local lines = vim.api.nvim_buf_get_lines(buf, l1 - 1, l2, false)
  local refs = {}
  for _, line in ipairs(lines) do
    if line ~= '' then
      local is_dir = line:sub(-1) == '/'
      local raw = is_dir and line:sub(1, -2) or line
      local name = raw:gsub('%z', '\n')
      local full = vim.fs.joinpath(dir, name)
      refs[#refs + 1] = format_path_ref(full, { is_dir = is_dir, cwd = cwd })
    end
  end

  if #refs == 0 then
    return format_path_ref(dir, { is_dir = true, cwd = cwd })
  end
  return table.concat(refs, ' ')
end

local function format_file_ref(buf, l1, l2)
  if vim.bo[buf].filetype == 'directory' then
    return format_dir_refs(buf, l1, l2)
  end

  local path = vim.api.nvim_buf_get_name(buf)
  if not path or path == '' then
    return nil
  end

  return format_path_ref(path, { l1 = l1, l2 = l2 })
end

local function yank_file_ref(with_lines)
  local reg = vim.v.register
  if reg == nil or reg == '' or reg == '"' then
    reg = ''
  end

  local l1, l2
  if with_lines then
    l1 = vim.fn.line('v')
    l2 = vim.fn.line('.')
    local esc = vim.api.nvim_replace_termcodes('<Esc>', true, false, true)
    vim.api.nvim_feedkeys(esc, 'nx', false)
  end

  local ref = format_file_ref(0, l1, l2)
  if not ref then
    vim.notify('No file name for current buffer', vim.log.levels.WARN)
    return
  end

  vim.fn.setreg(reg, ref, 'c')
  if reg == '' then
    vim.fn.setreg('0', ref, 'c')
    local cb = vim.o.clipboard or ''
    if cb:find('unnamedplus', 1, true) then
      pcall(vim.fn.setreg, '+', ref, 'c')
    end
    if cb:find('unnamed', 1, true) then
      pcall(vim.fn.setreg, '*', ref, 'c')
    end
  end

  vim.notify('Yanked ref: ' .. ref, vim.log.levels.INFO)
end

vim.keymap.set('n', '<Leader>y', function()
  yank_file_ref(false)
end, { silent = true, desc = 'Yank file reference (@path)' })

vim.keymap.set('x', '<Leader>y', function()
  yank_file_ref(true)
end, { silent = true, desc = 'Yank file/line range reference (@path Lstart-Lend)' })

vim.api.nvim_create_user_command('YankRef', function(opts)
  if opts.range > 0 then
    local ref = format_file_ref(0, opts.line1, opts.line2)
    if not ref then
      vim.notify('No file name for current buffer', vim.log.levels.WARN)
      return
    end
    vim.fn.setreg('', ref, 'c')
    vim.fn.setreg('0', ref, 'c')
    vim.notify('Yanked ref: ' .. ref, vim.log.levels.INFO)
  else
    yank_file_ref(false)
  end
end, { range = true, desc = 'Yank file or line range reference (@path)' })
