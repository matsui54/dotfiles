local editor = require('my.term.editor')
local guard = require('my.term.guard')
local jump = require('my.term.jump')
local prompt = require('my.term.prompt')
local shell = require('my.term.shell')
local store = require('my.term.store')
local window = require('my.term.window')
local yank = require('my.term.yank')

local M = {}

M.config = {
  signs = true,
  auto_close_on_zero = true,
  buflisted = false,
  persist_mode = true,
  default_layout = 'vertical',
  guard_exit = true,
}

local setup_done = false
local augroup = vim.api.nvim_create_augroup('my_term', { clear = true })
local suppress_term_leave = {} ---@type table<integer, boolean>

---@param entry? MyTermEntry
local function exit_terminal_mode_if_needed(entry)
  local mode = vim.api.nvim_get_mode().mode
  if mode:sub(1, 1) == 't' then
    local buf = (entry and entry.buf) or vim.api.nvim_get_current_buf()
    if entry then
      entry.last_mode = 't'
    end
    suppress_term_leave[buf] = true
    pcall(vim.cmd, 'stopinsert')
    vim.schedule(function()
      suppress_term_leave[buf] = nil
    end)
  end
end

---@param entry? MyTermEntry
local function restore_mode(entry)
  if not entry or not entry.running then
    return
  end
  if not M.config.persist_mode or entry.last_mode == 't' then
    vim.schedule(function()
      if not entry.buf or not vim.api.nvim_buf_is_valid(entry.buf) or not entry.running then
        return
      end
      if vim.api.nvim_get_current_buf() == entry.buf then
        pcall(vim.cmd, 'startinsert')
      end
    end)
  end
end

---@param entry MyTermEntry
local function close_entry_and_cleanup(entry)
  if not entry then
    return
  end
  prompt.cleanup(entry.id)
  if entry.buf and vim.api.nvim_buf_is_valid(entry.buf) then
    if vim.api.nvim_get_current_buf() == entry.buf then
      exit_terminal_mode_if_needed(entry)
    end
    for _, win in ipairs(vim.fn.win_findbuf(entry.buf)) do
      window.hide_win(win, entry)
    end
    pcall(vim.api.nvim_buf_delete, entry.buf, { force = true })
  end
  store.remove(entry.id)
  pcall(vim.cmd, 'redrawstatus')
end

---@param buf integer
---@param entry MyTermEntry
local function attach_buf_keymaps(buf, entry)
  local function map(mode, lhs, rhs, opts)
    local o = vim.tbl_extend('force', { buffer = buf, silent = true }, opts or {})
    vim.keymap.set(mode, lhs, rhs, o)
  end

  map('n', 'gf', function()
    jump.goto_file(buf, store.get(entry.id) or entry)
  end, { desc = 'Term: smart goto file' })

  map('n', 'gF', function()
    jump.goto_file(buf, store.get(entry.id) or entry)
  end, { desc = 'Term: smart goto file' })

  map('n', 'gy', function()
    shell.yank_output(buf, store.get(entry.id) or entry)
  end, { desc = 'Term: yank command output block' })

  map('n', 'go', function()
    shell.open_output_scratch(buf, store.get(entry.id) or entry)
  end, { desc = 'Term: open command output in scratch buffer' })

  map('n', 'q', function()
    local e = store.get(entry.id)
    if e and not e.running then
      return '<Cmd>lua require("my.term").kill(' .. tostring(e.id) .. ')<CR>'
    end
    return 'q'
  end, { expr = true, nowait = true, desc = 'Term: close exited terminal' })

  map('n', '<C-o>', function()
    local e = store.get(entry.id) or entry
    if e and e.running and e.job_id and e.job_id > 0 then
      pcall(vim.api.nvim_chan_send, e.job_id, '\x0f')
      return
    end
    local key = vim.api.nvim_replace_termcodes('<C-o>', true, false, true)
    vim.api.nvim_feedkeys(key, 'n', false)
  end, { desc = 'Term: send Ctrl-O to terminal without leaving normal mode' })
end

---@param win integer
---@return boolean
local function reapply_term_win_opts(win)
  if not win or not vim.api.nvim_win_is_valid(win) then
    return false
  end
  vim.wo[win].number = false
  vim.wo[win].relativenumber = false
  vim.wo[win].foldcolumn = '0'
  vim.wo[win].foldenable = false
  vim.wo[win].spell = false
  vim.wo[win].list = false
  vim.wo[win].wrap = false
  vim.wo[win].signcolumn = 'yes:1'
  vim.wo[win].winfixbuf = false
  return true
end

---@param opts? { cmd?: string|string[], name?: string, cmd_key?: string, transient?: boolean, cwd?: string, env?: table<string, string>, layout?: string, target_win?: integer, auto_close?: boolean, on_exit?: fun(code: integer, entry: MyTermEntry) }
---@return MyTermEntry|nil
function M.create(opts)
  M.setup()
  opts = opts or {}

  local buf = vim.api.nvim_create_buf(M.config.buflisted, false)
  vim.bo[buf].bufhidden = 'hide'

  local cwd = opts.cwd or vim.fn.getcwd()
  local cmd = opts.cmd or vim.o.shell
  local layout = opts.layout or M.config.default_layout

  local entry = store.add({
    buf = buf,
    job_id = 0,
    name = opts.name,
    cmd_key = opts.cmd_key,
    transient = opts.transient,
    cmd = cmd,
    cwd = cwd,
    running = true,
    last_mode = 't',
    last_layout = (layout == 'current') and 'vertical' or layout,
  })

  local win = window.open_buf(buf, entry, layout, { target_win = opts.target_win })

  local job_opts = {
    term = true,
    cwd = cwd,
    on_exit = function(_, code)
      vim.schedule(function()
        local e = store.get(entry.id)
        if not e then
          return
        end
        e.running = false
        e.exit_code = code

        local should_close = M.config.auto_close_on_zero
        if opts.auto_close ~= nil then
          should_close = opts.auto_close
        end

        if code == 0 and should_close then
          close_entry_and_cleanup(e)
        else
          window.update_float_title(e)
          pcall(vim.cmd, 'redrawstatus')
        end

        if type(opts.on_exit) == 'function' then
          pcall(opts.on_exit, code, e)
        end
      end)
    end,
  }
  if opts.env then
    job_opts.env = opts.env
  end

  local ok_job, job_id = pcall(vim.fn.jobstart, cmd, job_opts)
  if not ok_job or type(job_id) ~= 'number' or job_id <= 0 then
    window.hide_win(win, entry)
    if vim.api.nvim_buf_is_valid(buf) then
      pcall(vim.api.nvim_buf_delete, buf, { force = true })
    end
    store.remove(entry.id)
    vim.notify('Failed to start terminal: ' .. tostring(job_id), vim.log.levels.ERROR)
    return nil
  end

  entry.job_id = job_id
  vim.bo[buf].buflisted = M.config.buflisted
  vim.bo[buf].bufhidden = 'hide'
  reapply_term_win_opts(win)

  local tw = yank.get_term_text_width(win)
  if tw then
    entry.pty_cols = tw
  end

  yank.attach(buf, entry, function(b, e)
    shell.flush_pending(b, e)
  end)
  attach_buf_keymaps(buf, entry)
  window.update_float_title(entry)
  if not entry.cmd_key and not entry.transient then
    store.touch(entry.id)
  end
  restore_mode(entry)

  return entry
end

---@param layout? 'vertical'|'horizontal'|'float'
---@param opts? table
function M.toggle(layout, opts)
  M.setup()
  layout = layout or M.config.default_layout

  local cur_win = vim.api.nvim_get_current_win()
  local cur_buf = vim.api.nvim_win_get_buf(cur_win)
  local cur_entry = store.get_by_buf(cur_buf)
  local cur_tab = vim.api.nvim_get_current_tabpage()

  if cur_entry then
    local mode = vim.api.nvim_get_mode().mode
    if mode:sub(1, 1) == 't' then
      exit_terminal_mode_if_needed(cur_entry)
    else
      cur_entry.last_mode = 'n'
    end
    prompt.hide_for_term(cur_entry.id, cur_tab)
    window.hide_win(cur_win, cur_entry)
    return
  end

  local cur = store.get_current()
  if cur then
    local wins = store.find_wins_in_tab(cur.buf, cur_tab)
    if #wins > 0 then
      prompt.hide_for_term(cur.id, cur_tab)
      window.hide_win(wins[1], cur)
      return
    end
  end

  local visible = store.find_all_term_wins_in_tab(cur_tab)
  if #visible > 0 then
    prompt.hide_for_term(visible[1].entry.id, cur_tab)
    window.hide_win(visible[1].win, visible[1].entry)
    return
  end

  if cur and vim.api.nvim_buf_is_valid(cur.buf) then
    window.open_buf(cur.buf, cur, layout)
    store.touch(cur.id)
    restore_mode(cur)
  else
    M.create(vim.tbl_extend('force', opts or {}, { layout = layout }))
  end
end

---@param wins integer[]
---@return integer|nil
local function first_non_floating_win(wins)
  for _, win in ipairs(wins) do
    if vim.api.nvim_win_is_valid(win) and not window.is_floating(win) then
      return win
    end
  end
  return nil
end

---@param opts? table
---@return MyTermEntry|nil
function M.open_horizontal(opts)
  M.setup()
  opts = opts or {}

  local cur_win = vim.api.nvim_get_current_win()
  local cur_buf = vim.api.nvim_win_get_buf(cur_win)
  local cur_entry = store.get_by_buf(cur_buf)
  local cur_tab = vim.api.nvim_get_current_tabpage()
  local cur = store.get_current()

  local has_visible_term = false
  local target_win = nil

  if cur_entry then
    has_visible_term = true
    local mode = vim.api.nvim_get_mode().mode
    if mode:sub(1, 1) == 't' then
      exit_terminal_mode_if_needed(cur_entry)
    else
      cur_entry.last_mode = 'n'
    end
    if not window.is_floating(cur_win) then
      target_win = cur_win
    end
  end

  if not target_win and cur then
    local wins = store.find_wins_in_tab(cur.buf, cur_tab)
    if #wins > 0 then
      has_visible_term = true
      target_win = first_non_floating_win(wins)
    end
  end

  if not target_win then
    local visible = store.find_all_term_wins_in_tab(cur_tab)
    if #visible > 0 then
      has_visible_term = true
      for _, item in ipairs(visible) do
        if vim.api.nvim_win_is_valid(item.win) and not window.is_floating(item.win) then
          target_win = item.win
          break
        end
      end
    end
  end

  if has_visible_term then
    return M.create(vim.tbl_extend('force', opts, {
      layout = 'horizontal',
      target_win = target_win,
    }))
  end

  if cur and vim.api.nvim_buf_is_valid(cur.buf) then
    window.open_buf(cur.buf, cur, 'horizontal')
    store.touch(cur.id)
    restore_mode(cur)
    return cur
  end

  return M.create(vim.tbl_extend('force', opts, { layout = 'horizontal' }))
end

---@param opts? table
---@return MyTermEntry|nil
function M.new(opts)
  M.setup()
  opts = opts or {}
  local cur_entry = store.get_by_buf(0)
  exit_terminal_mode_if_needed(cur_entry)
  return M.create(opts)
end

---@param id integer
---@param opts? { layout?: string, force_new_win?: boolean }
---@return integer|nil win
function M.open(id, opts)
  M.setup()
  opts = opts or {}
  local entry = store.get(id)
  if not entry or not vim.api.nvim_buf_is_valid(entry.buf) then
    return nil
  end

  exit_terminal_mode_if_needed(store.get_by_buf(0))

  local layout = opts.layout or 'auto'
  local cur_tab = vim.api.nvim_get_current_tabpage()

  if layout == 'auto' and not opts.force_new_win then
    local wins = store.find_wins_in_tab(entry.buf, cur_tab)
    if #wins > 0 then
      pcall(vim.api.nvim_set_current_win, wins[1])
      store.touch(entry.id)
      restore_mode(entry)
      return wins[1]
    end
    layout = entry.last_layout or M.config.default_layout
  end

  local win = window.open_buf(entry.buf, entry, layout)
  store.touch(entry.id)
  restore_mode(entry)
  return win
end

---@param opts { key?: string, name?: string, cmd?: string|string[], cwd?: string, env?: table<string, string>, layout?: string, auto_close?: boolean }
---@return MyTermEntry|nil
function M.toggle_cmd(opts)
  M.setup()
  opts = opts or {}
  local key = opts.key or opts.name
  if not key or key == '' then
    vim.notify('my.term.toggle_cmd requires name or key', vim.log.levels.ERROR)
    return nil
  end

  local existing = store.get_by_key(key)
  local cur_tab = vim.api.nvim_get_current_tabpage()
  local cur_win = vim.api.nvim_get_current_win()

  if existing and vim.api.nvim_buf_is_valid(existing.buf) then
    local wins = store.find_wins_in_tab(existing.buf, cur_tab)
    if #wins > 0 then
      if cur_win == wins[1] then
        local mode = vim.api.nvim_get_mode().mode
        if mode:sub(1, 1) == 't' then
          exit_terminal_mode_if_needed(existing)
        else
          existing.last_mode = 'n'
        end
      end
      window.hide_win(wins[1], existing)
      return existing
    end

    exit_terminal_mode_if_needed(store.get_by_buf(0))
    window.open_buf(existing.buf, existing, opts.layout or existing.last_layout or 'float')
    store.touch(existing.id, { set_current = false })
    restore_mode(existing)
    return existing
  end

  exit_terminal_mode_if_needed(store.get_by_buf(0))
  return M.create({
    cmd = opts.cmd,
    name = opts.name or key,
    cmd_key = key,
    cwd = opts.cwd,
    env = opts.env,
    layout = opts.layout or 'float',
    auto_close = opts.auto_close,
  })
end

---@param text string
---@param opts? { layout?: string, newline?: boolean }
function M.send(text, opts)
  M.setup()
  opts = opts or {}
  if type(text) ~= 'string' or text == '' then
    return
  end

  local entry = store.get_current()
  if not entry or not entry.running or not entry.job_id or entry.job_id <= 0 then
    -- Check if any running main terminal exists
    for _, e in ipairs(store.list()) do
      if not e.cmd_key and e.running and e.job_id and e.job_id > 0 then
        entry = e
        break
      end
    end
  end

  local origin_win = vim.api.nvim_get_current_win()
  if not entry or not entry.running then
    entry = M.create({
      layout = opts.layout or M.config.default_layout,
    })
    if not entry then
      return
    end
    if vim.api.nvim_win_is_valid(origin_win) then
      pcall(vim.api.nvim_set_current_win, origin_win)
    end
  else
    local cur_tab = vim.api.nvim_get_current_tabpage()
    local wins = store.find_wins_in_tab(entry.buf, cur_tab)
    if #wins == 0 then
      window.open_buf(entry.buf, entry, opts.layout or entry.last_layout or M.config.default_layout)
      if vim.api.nvim_win_is_valid(origin_win) then
        pcall(vim.api.nvim_set_current_win, origin_win)
      end
    end
  end

  local payload = text:gsub('\r\n', '\r'):gsub('\n', '\r')
  if opts.newline ~= false and not payload:match('\r$') then
    payload = payload .. '\r'
  end
  pcall(vim.api.nvim_chan_send, entry.job_id, payload)
end

function M.send_current_line()
  local line = vim.api.nvim_get_current_line()
  if line ~= '' then
    M.send(line)
  end
end

function M.send_visual()
  local mode = vim.fn.mode()
  local lines
  if vim.fn.exists('*getregion') == 1 then
    lines = vim.fn.getregion(vim.fn.getpos('v'), vim.fn.getpos('.'), { type = mode })
  else
    local l1 = vim.fn.line('v')
    local l2 = vim.fn.line('.')
    if l1 > l2 then
      l1, l2 = l2, l1
    end
    lines = vim.api.nvim_buf_get_lines(0, l1 - 1, l2, false)
  end

  local esc = vim.api.nvim_replace_termcodes('<Esc>', true, false, true)
  vim.api.nvim_feedkeys(esc, 'nx', false)

  if type(lines) == 'table' and #lines > 0 then
    local text = table.concat(lines, '\n')
    if text ~= '' then
      M.send(text)
    end
  end
end

---@return integer|nil win, MyTermEntry|nil entry
local function find_active_or_visible_term_win()
  local cur_win = vim.api.nvim_get_current_win()
  local cur_entry = store.get_by_buf(vim.api.nvim_win_get_buf(cur_win))
  if cur_entry then
    return cur_win, cur_entry
  end
  local visible = store.find_all_term_wins_in_tab(vim.api.nvim_get_current_tabpage())
  if #visible > 0 then
    return visible[1].win, visible[1].entry
  end
  return nil, nil
end

function M.zoom()
  M.setup()
  local win, entry = find_active_or_visible_term_win()
  if not win or not entry then
    vim.notify('No visible terminal in current tab', vim.log.levels.INFO)
    return
  end
  window.toggle_zoom(win, entry)
end

function M.rotate()
  M.setup()
  local win, entry = find_active_or_visible_term_win()
  if not win or not entry then
    vim.notify('No visible terminal in current tab', vim.log.levels.INFO)
    return
  end

  local cur_win = vim.api.nvim_get_current_win()
  local was_in_term = (cur_win == win)
  if was_in_term then
    local mode = vim.api.nvim_get_mode().mode
    if mode:sub(1, 1) == 't' then
      exit_terminal_mode_if_needed(entry)
    else
      entry.last_mode = 'n'
    end
  end

  local new_win = window.rotate(win, entry)
  store.touch(entry.id)
  if was_in_term then
    if new_win and vim.api.nvim_win_is_valid(new_win) then
      pcall(vim.api.nvim_set_current_win, new_win)
    end
    restore_mode(entry)
  elseif cur_win and vim.api.nvim_win_is_valid(cur_win) then
    pcall(vim.api.nvim_set_current_win, cur_win)
  end
end

---@param opts? { startinsert?: boolean }
---@return integer|nil win
function M.prompt(opts)
  M.setup()
  return prompt.toggle(opts)
end

---@param entry? MyTermEntry
function M.exit_terminal_mode(entry)
  exit_terminal_mode_if_needed(entry)
end

---@return table[]
function M.busy_terminals()
  return guard.list_busy()
end

---@param opts? table
function M.list(opts)
  M.setup()
  exit_terminal_mode_if_needed(store.get_by_buf(0))
  require('my.finder').terminals(opts)
end

---@param id? integer
function M.kill(id)
  M.setup()
  local entry = id and store.get(id) or store.get_by_buf(0) or store.get_current()
  if not entry then
    return
  end
  if entry.running and entry.job_id and entry.job_id > 0 then
    pcall(vim.fn.jobstop, entry.job_id)
  end
  close_entry_and_cleanup(entry)
end

---@param id? integer
---@param name? string
function M.rename(id, name)
  M.setup()
  local entry = id and store.get(id) or store.get_by_buf(0) or store.get_current()
  if not entry then
    return
  end
  if name == nil then
    vim.ui.input({
      prompt = 'Terminal name: ',
      default = entry.name or '',
    }, function(input)
      if input ~= nil then
        local trimmed = vim.trim(input)
        entry.name = trimmed ~= '' and trimmed or nil
        window.update_float_title(entry)
        pcall(vim.cmd, 'redrawstatus')
      end
    end)
  else
    local trimmed = vim.trim(name)
    entry.name = trimmed ~= '' and trimmed or nil
    window.update_float_title(entry)
    pcall(vim.cmd, 'redrawstatus')
  end
end

---@param buf? integer
---@return string|nil
function M.statusline_label(buf)
  local entry = store.get_by_buf(buf or 0)
  if not entry then
    return nil
  end
  local name = store.display_name(entry)
  local cwd = entry.cwd and vim.fn.fnamemodify(entry.cwd, ':~') or ''
  local icon = entry.running and '●' or ((entry.exit_code == 0) and '✓' or '✗')
  if cwd ~= '' then
    return string.format('term#%d %s %s (%s)', entry.id, icon, name, cwd)
  end
  return string.format('term#%d %s %s', entry.id, icon, name)
end

local function register_autocmds()
  vim.api.nvim_clear_autocmds({ group = augroup })

  vim.api.nvim_create_autocmd('WinEnter', {
    group = augroup,
    callback = function()
      if window.opening then
        return
      end
      local win = vim.api.nvim_get_current_win()
      if not vim.api.nvim_win_is_valid(win) then
        return
      end
      local buf = vim.api.nvim_win_get_buf(win)
      local entry = store.get_by_buf(buf)
      if entry then
        store.touch(entry.id)
        local tw = yank.get_term_text_width(win)
        if tw and tw ~= entry.pty_cols then
          yank.refresh_visible(buf, entry, win)
        end
      else
        store.set_last_normal_win(win)
      end
    end,
  })

  vim.api.nvim_create_autocmd('TermEnter', {
    group = augroup,
    callback = function(ev)
      suppress_term_leave[ev.buf] = nil
      local entry = store.get_by_buf(ev.buf)
      if entry then
        entry.last_mode = 't'
        store.touch(entry.id)
      end
    end,
  })

  vim.api.nvim_create_autocmd('TermLeave', {
    group = augroup,
    callback = function(ev)
      if suppress_term_leave[ev.buf] then
        suppress_term_leave[ev.buf] = nil
        return
      end
      local entry = store.get_by_buf(ev.buf)
      if entry then
        entry.last_mode = 'n'
      end
    end,
  })

  vim.api.nvim_create_autocmd('TermRequest', {
    group = augroup,
    callback = function(ev)
      local entry = store.get_by_buf(ev.buf)
      if entry then
        shell.on_term_request(ev, entry)
      end
    end,
  })

  vim.api.nvim_create_autocmd('TextYankPost', {
    group = augroup,
    callback = function(ev)
      yank.on_text_yank_post(ev)
    end,
  })

  vim.api.nvim_create_autocmd('WinResized', {
    group = augroup,
    callback = function()
      local wins = vim.v.event and vim.v.event.windows or {}
      for _, win in ipairs(wins) do
        if vim.api.nvim_win_is_valid(win) then
          local buf = vim.api.nvim_win_get_buf(win)
          local entry = store.get_by_buf(buf)
          if entry then
            window.record_size(win)
            yank.refresh_visible(buf, entry, win)
          end
        end
      end
    end,
  })

  vim.api.nvim_create_autocmd('VimResized', {
    group = augroup,
    callback = function()
      window.on_vim_resized()
    end,
  })

  vim.api.nvim_create_autocmd('BufWipeout', {
    group = augroup,
    callback = function(ev)
      shell.cleanup_buf(ev.buf)
      local entry = store.get_by_buf(ev.buf)
      if entry then
        prompt.cleanup(entry.id)
        store.remove(entry.id)
      end
    end,
  })

  vim.api.nvim_create_autocmd('ColorScheme', {
    group = augroup,
    callback = function()
      shell.setup_highlights()
    end,
  })

  vim.api.nvim_create_autocmd('QuitPre', {
    group = augroup,
    callback = function()
      if M.config.guard_exit ~= false then
        guard.on_quit_pre()
      end
    end,
  })
end

local function register_commands()
  vim.api.nvim_create_user_command('Term', function(cmd_opts)
    local arg = vim.trim(cmd_opts.args or '')
    local layout = (arg ~= '' and arg) or M.config.default_layout
    M.toggle(layout)
  end, {
    nargs = '?',
    complete = function()
      return { 'vertical', 'horizontal', 'float' }
    end,
    desc = 'Toggle terminal',
  })

  vim.api.nvim_create_user_command('TermNew', function(cmd_opts)
    local arg = vim.trim(cmd_opts.args or '')
    local layout = (arg ~= '' and arg) or M.config.default_layout
    M.new({ layout = layout })
  end, {
    nargs = '?',
    complete = function()
      return { 'vertical', 'horizontal', 'float', 'tab' }
    end,
    desc = 'Create a new terminal',
  })

  vim.api.nvim_create_user_command('TermToggle', function(cmd_opts)
    local arg = vim.trim(cmd_opts.args or '')
    M.toggle((arg ~= '' and arg) or M.config.default_layout)
  end, {
    nargs = '?',
    complete = function()
      return { 'vertical', 'horizontal', 'float' }
    end,
    desc = 'Toggle terminal',
  })

  vim.api.nvim_create_user_command('TermList', function()
    M.list()
  end, { desc = 'List managed terminals' })

  vim.api.nvim_create_user_command('TermRename', function(cmd_opts)
    local arg = vim.trim(cmd_opts.args or '')
    M.rename(nil, arg ~= '' and arg or nil)
  end, { nargs = '?', desc = 'Rename current terminal' })

  vim.api.nvim_create_user_command('TermZoom', function()
    M.zoom()
  end, { desc = 'Zoom/restore terminal window' })

  vim.api.nvim_create_user_command('TermRotate', function()
    M.rotate()
  end, { desc = 'Rotate terminal layout' })

  vim.api.nvim_create_user_command('TermUnwrapToggle', function()
    yank.toggle()
  end, { desc = 'Toggle terminal yank unwrap' })

  vim.api.nvim_create_user_command('TermPrompt', function()
    M.prompt()
  end, { desc = 'Toggle dedicated prompt buffer for terminal' })
end

---@param opts? table
function M.setup(opts)
  if opts then
    M.config = vim.tbl_extend('force', M.config, opts)
  end
  shell.signs_enabled = M.config.signs ~= false

  if setup_done then
    return
  end
  setup_done = true

  shell.setup_highlights()
  editor.setup()
  prompt.setup()
  register_autocmds()
  register_commands()

  -- Record initial normal window if valid
  store.set_last_normal_win(vim.api.nvim_get_current_win())
end

return M
