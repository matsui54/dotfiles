local store = require('my.term.store')
local window = require('my.term.window')

local M = {}

M.config = {
  submit_delay = 100,
  max_height = 12,
}

local setup_done = false
local augroup = vim.api.nvim_create_augroup('my_term_prompt', { clear = true })

local by_term_id = {} ---@type table<integer, integer>
local term_id_by_buf = {} ---@type table<integer, integer>
local host_by_win = {} ---@type table<integer, integer>
local split_widths = {} ---@type table<integer, integer>
local saved_term_fixh = {} ---@type table<integer, boolean>

---@param win integer
---@return boolean
local function is_usable_host_win(win)
  if not win or not vim.api.nvim_win_is_valid(win) or window.is_floating(win) then
    return false
  end
  if vim.wo[win].winfixbuf then
    return false
  end
  local b = vim.api.nvim_win_get_buf(win)
  if not vim.api.nvim_buf_is_valid(b) then
    return false
  end
  return not store.is_term_buf(b) and term_id_by_buf[b] == nil
end

---@param tab integer
---@return integer|nil
local function find_host_win(tab)
  local last = store.get_last_normal_win(tab)
  if last and is_usable_host_win(last) then
    return last
  end
  if vim.api.nvim_tabpage_is_valid(tab) then
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
      if is_usable_host_win(win) then
        return win
      end
    end
  end
  return nil
end

---@param entry? MyTermEntry
---@param tab integer
local function protect_term_wins(entry, tab)
  if not entry or not entry.buf or not vim.api.nvim_buf_is_valid(entry.buf) then
    return
  end
  for _, twin in ipairs(store.find_wins_in_tab(entry.buf, tab)) do
    if vim.api.nvim_win_is_valid(twin) and not window.is_floating(twin) then
      if saved_term_fixh[twin] == nil then
        saved_term_fixh[twin] = vim.wo[twin].winfixheight
      end
      vim.wo[twin].winfixheight = true
    end
  end
end

---@param entry? MyTermEntry
---@param tab integer
local function restore_term_wins(entry, tab)
  for w in pairs(saved_term_fixh) do
    if not vim.api.nvim_win_is_valid(w) then
      saved_term_fixh[w] = nil
    end
  end
  if not entry or not entry.buf or not vim.api.nvim_buf_is_valid(entry.buf) then
    return
  end
  local pbuf = by_term_id[entry.id]
  if pbuf and vim.api.nvim_buf_is_valid(pbuf) and #store.find_wins_in_tab(pbuf, tab) > 0 then
    return
  end
  for _, twin in ipairs(store.find_wins_in_tab(entry.buf, tab)) do
    if saved_term_fixh[twin] ~= nil then
      if vim.api.nvim_win_is_valid(twin) then
        vim.wo[twin].winfixheight = saved_term_fixh[twin]
      end
      saved_term_fixh[twin] = nil
    end
  end
end

---@param win integer
---@param buf integer
---@return integer
local function compute_text_height(win, buf)
  local ok, res = pcall(vim.api.nvim_win_text_height, win, { start_row = 0, end_row = -1 })
  if ok and type(res) == 'table' and type(res.all) == 'number' then
    return math.max(1, res.all)
  end
  return math.max(1, vim.api.nvim_buf_line_count(buf))
end

---@param win integer
---@param buf integer
local function resize_win(win, buf)
  if not win or not vim.api.nvim_win_is_valid(win) or window.is_floating(win) then
    return
  end
  if not buf or not vim.api.nvim_buf_is_valid(buf) or vim.api.nvim_win_get_buf(win) ~= buf then
    return
  end

  local host = host_by_win[win]
  local max_h
  if host and vim.api.nvim_win_is_valid(host) and not window.is_floating(host) then
    local combined_h = vim.api.nvim_win_get_height(host) + vim.api.nvim_win_get_height(win)
    max_h = math.min(M.config.max_height or 12, math.max(1, math.floor(combined_h / 2)))
  else
    local avail_h = math.max(1, vim.o.lines - vim.o.cmdheight - 2)
    max_h = math.min(M.config.max_height or 12, math.max(1, math.floor(avail_h / 2)))
  end

  local text_h = compute_text_height(win, buf)
  local target_h = math.max(1, math.min(max_h, text_h))
  split_widths[win] = vim.api.nvim_win_get_width(win)
  if vim.api.nvim_win_get_height(win) ~= target_h then
    pcall(vim.api.nvim_win_set_height, win, target_h)
  end
  if text_h <= target_h then
    vim.api.nvim_win_call(win, function()
      pcall(vim.fn.winrestview, { topline = 1 })
    end)
  end
end

---@param buf integer
local function resize_buf_wins(buf)
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    resize_win(win, buf)
  end
end

---@param win integer
local function apply_win_opts(win)
  if not win or not vim.api.nvim_win_is_valid(win) then
    return
  end
  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true
  vim.wo[win].winfixheight = true
  vim.wo[win].number = false
  vim.wo[win].relativenumber = false
  vim.wo[win].signcolumn = 'no'
  vim.wo[win].foldcolumn = '0'
  vim.wo[win].foldenable = false
  vim.wo[win].spell = false
end

---@param win integer
local function schedule_startinsert(win)
  vim.schedule(function()
    if vim.api.nvim_win_is_valid(win) and vim.api.nvim_get_current_win() == win then
      pcall(vim.cmd, 'startinsert!')
    end
  end)
end

---@param tab integer
---@return integer[]
local function non_floating_wins_in_tab(tab)
  local wins = {}
  if not vim.api.nvim_tabpage_is_valid(tab) then
    return wins
  end
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
    if vim.api.nvim_win_is_valid(w) and not window.is_floating(w) then
      wins[#wins + 1] = w
    end
  end
  return wins
end

---@param win integer
local function clear_win_state(win)
  host_by_win[win] = nil
  split_widths[win] = nil
end

---@param win integer
local function close_prompt_win(win)
  if not win or not vim.api.nvim_win_is_valid(win) then
    clear_win_state(win)
    return
  end
  local tab = vim.api.nvim_win_get_tabpage(win)
  local tid = term_id_by_buf[vim.api.nvim_win_get_buf(win)]
  clear_win_state(win)

  if #non_floating_wins_in_tab(tab) > 1 then
    pcall(vim.api.nvim_win_close, win, true)
  else
    local alt = vim.fn.bufnr('#')
    vim.api.nvim_win_call(win, function()
      if alt > 0 and vim.api.nvim_buf_is_valid(alt) and vim.fn.buflisted(alt) == 1 and not term_id_by_buf[alt] then
        vim.api.nvim_win_set_buf(win, alt)
      else
        vim.cmd('enew')
      end
    end)
  end

  if tid then
    restore_term_wins(store.get(tid), tab)
  end
end

---@param entry MyTermEntry
local function follow_term(entry)
  if not entry or not entry.buf or not vim.api.nvim_buf_is_valid(entry.buf) then
    return
  end
  local lc = vim.api.nvim_buf_line_count(entry.buf)
  if lc < 1 then
    return
  end
  for _, win in ipairs(store.find_wins_in_tab(entry.buf)) do
    if vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_set_cursor, win, { lc, 0 })
    end
  end
end

---@param content string
---@return string
local function format_payload(content)
  if not content:find('\n', 1, true) and vim.startswith(content, '/') then
    return content
  end
  return '\27[200~' .. content .. '\27[201~'
end

local function prune_invalid_win_maps()
  for _, tbl in ipairs({ host_by_win, split_widths, saved_term_fixh }) do
    for w in pairs(tbl) do
      if not vim.api.nvim_win_is_valid(w) then
        tbl[w] = nil
      end
    end
  end
end

---@param entry MyTermEntry
---@return integer buf
local function ensure_buf(entry)
  local existing = by_term_id[entry.id]
  if existing and vim.api.nvim_buf_is_valid(existing) then
    return existing
  end

  local buf = vim.api.nvim_create_buf(false, false)
  vim.bo[buf].buftype = 'acwrite'
  vim.bo[buf].bufhidden = 'hide'
  vim.bo[buf].buflisted = false
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = 'markdown'
  pcall(vim.api.nvim_buf_set_name, buf, 'term-prompt://#' .. tostring(entry.id))

  by_term_id[entry.id] = buf
  term_id_by_buf[buf] = entry.id

  vim.keymap.set('n', '<CR>', function()
    if M.submit(buf) then
      M.close_to_term(buf)
    end
  end, { buffer = buf, silent = true, nowait = true, desc = 'TermPrompt: submit and return to terminal normal mode' })

  vim.keymap.set('n', 'q', function()
    M.close_to_term(buf)
  end, { buffer = buf, silent = true, nowait = true, desc = 'TermPrompt: close and return to terminal normal mode' })

  for _, dir in ipairs({ 'h', 'j', 'k', 'l' }) do
    vim.keymap.set('i', '<A-' .. dir .. '>', [[<C-\><C-n><C-w>]] .. dir, {
      buffer = buf,
      silent = true,
      nowait = true,
      desc = 'TermPrompt: window move ' .. dir,
    })
  end

  vim.api.nvim_create_autocmd('BufWriteCmd', {
    group = augroup,
    buffer = buf,
    callback = function()
      M.submit(buf)
    end,
  })

  vim.api.nvim_create_autocmd({ 'TextChanged', 'TextChangedI', 'TextChangedP', 'BufWinEnter' }, {
    group = augroup,
    buffer = buf,
    callback = function()
      resize_buf_wins(buf)
    end,
  })

  vim.api.nvim_create_autocmd('BufWipeout', {
    group = augroup,
    buffer = buf,
    once = true,
    callback = function()
      local tid = term_id_by_buf[buf]
      term_id_by_buf[buf] = nil
      if tid and by_term_id[tid] == buf then
        by_term_id[tid] = nil
      end
      prune_invalid_win_maps()
    end,
  })

  return buf
end

---@param buf? integer
---@return boolean
function M.submit(buf)
  buf = buf or vim.api.nvim_get_current_buf()
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return false
  end

  local term_id = term_id_by_buf[buf]
  local entry = term_id and store.get(term_id) or nil
  if not entry or not entry.running or not entry.job_id or entry.job_id <= 0 then
    vim.notify('Target terminal is not running', vim.log.levels.WARN)
    return false
  end

  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local content = table.concat(lines, '\n')
  if content == '' or content:match('^%s*$') then
    return false
  end

  local ok_send = pcall(vim.api.nvim_chan_send, entry.job_id, format_payload(content))
  if not ok_send then
    vim.notify('Failed to send prompt to terminal', vim.log.levels.ERROR)
    return false
  end

  follow_term(entry)

  local delay = M.config.submit_delay or 100
  local function send_enter()
    local e = store.get(term_id)
    if e and e.running and e.job_id and e.job_id > 0 then
      pcall(vim.api.nvim_chan_send, e.job_id, '\r')
      follow_term(e)
    end
  end

  if delay <= 0 then
    send_enter()
  else
    vim.defer_fn(send_enter, delay)
  end

  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { '' })
  vim.bo[buf].modified = false
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    if vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_set_cursor, win, { 1, 0 })
      resize_win(win, buf)
    end
  end

  return true
end

---@param buf? integer
function M.close_to_term(buf)
  buf = buf or vim.api.nvim_get_current_buf()
  local cur_win = vim.api.nvim_get_current_win()
  local cur_tab = vim.api.nvim_get_current_tabpage()
  local tid = term_id_by_buf[buf]

  if vim.api.nvim_get_mode().mode:sub(1, 1) == 'i' then
    pcall(vim.cmd, 'stopinsert')
  end
  close_prompt_win(cur_win)

  local entry = tid and store.get(tid) or nil
  if entry and entry.buf and vim.api.nvim_buf_is_valid(entry.buf) then
    local twins = store.find_wins_in_tab(entry.buf, cur_tab)
    if #twins > 0 then
      entry.last_mode = 'n'
      pcall(vim.api.nvim_set_current_win, twins[1])
    end
  end
end

---@param term_id integer
---@param tab? integer
function M.hide_for_term(term_id, tab)
  local buf = by_term_id[term_id]
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  local wins = tab and store.find_wins_in_tab(buf, tab) or vim.fn.win_findbuf(buf)
  for _, win in ipairs(wins) do
    close_prompt_win(win)
  end
end

---@param term_id integer
function M.cleanup(term_id)
  local buf = by_term_id[term_id]
  by_term_id[term_id] = nil
  if buf and vim.api.nvim_buf_is_valid(buf) then
    term_id_by_buf[buf] = nil
    for _, win in ipairs(vim.fn.win_findbuf(buf)) do
      close_prompt_win(win)
    end
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
  end
end

---@param entry MyTermEntry
---@param opts? { startinsert?: boolean }
---@return integer|nil win
function M.open(entry, opts)
  M.setup()
  opts = opts or {}
  if not entry then
    return nil
  end

  local buf = ensure_buf(entry)
  local cur_tab = vim.api.nvim_get_current_tabpage()
  local existing_wins = store.find_wins_in_tab(buf, cur_tab)
  if #existing_wins > 0 then
    local pwin = existing_wins[1]
    pcall(vim.api.nvim_set_current_win, pwin)
    apply_win_opts(pwin)
    resize_win(pwin, buf)
    if opts.startinsert ~= false then
      schedule_startinsert(pwin)
    end
    return pwin
  end

  local host = find_host_win(cur_tab)
  if host then
    protect_term_wins(entry, cur_tab)
    pcall(vim.api.nvim_set_current_win, host)
  end

  vim.cmd('noswapfile belowright 1split')
  local pwin = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(pwin, buf)
  if host then
    host_by_win[pwin] = host
  end
  apply_win_opts(pwin)
  resize_win(pwin, buf)

  if opts.startinsert ~= false then
    schedule_startinsert(pwin)
  end

  return pwin
end

---@param tab integer
---@return integer|nil win
local function find_visible_prompt_win_in_tab(tab)
  if not vim.api.nvim_tabpage_is_valid(tab) then
    return nil
  end
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
    if vim.api.nvim_win_is_valid(win) and term_id_by_buf[vim.api.nvim_win_get_buf(win)] ~= nil then
      return win
    end
  end
  return nil
end

---@param opts? { startinsert?: boolean }
---@return integer|nil win
function M.toggle(opts)
  M.setup()
  opts = opts or {}

  local cur_win = vim.api.nvim_get_current_win()
  local cur_buf = vim.api.nvim_win_get_buf(cur_win)
  local cur_tab = vim.api.nvim_get_current_tabpage()

  -- 1. Currently inside a prompt buffer: keep prompt open & jump to associated terminal in Normal mode
  local cur_prompt_tid = term_id_by_buf[cur_buf]
  if cur_prompt_tid then
    if vim.api.nvim_get_mode().mode:sub(1, 1) == 'i' then
      pcall(vim.cmd, 'stopinsert')
    end
    local entry = store.get(cur_prompt_tid)
    if entry and entry.buf and vim.api.nvim_buf_is_valid(entry.buf) then
      local twins = store.find_wins_in_tab(entry.buf, cur_tab)
      if #twins > 0 then
        pcall(vim.api.nvim_set_current_win, twins[1])
        return twins[1]
      end
    end
    close_prompt_win(cur_win)
    return nil
  end

  -- 2. Currently inside a terminal buffer: open or focus its docked prompt
  local cur_entry = store.get_by_buf(cur_buf)
  if cur_entry then
    require('my.term').exit_terminal_mode(cur_entry)
    cur_entry.last_mode = 'n'
    return M.open(cur_entry, opts)
  end

  -- 3. In a normal buffer: focus an already-visible prompt, or open one for active terminal
  local visible_pwin = find_visible_prompt_win_in_tab(cur_tab)
  if visible_pwin then
    pcall(vim.api.nvim_set_current_win, visible_pwin)
    if opts.startinsert ~= false then
      schedule_startinsert(visible_pwin)
    end
    return visible_pwin
  end

  local visible_terms = store.find_all_term_wins_in_tab(cur_tab)
  local target_entry = (#visible_terms > 0 and visible_terms[1].entry) or store.get_current()
  if not target_entry or not target_entry.running then
    vim.notify('No running terminal found', vim.log.levels.INFO)
    return nil
  end

  return M.open(target_entry, opts)
end

---@param opts? table
function M.setup(opts)
  if opts then
    M.config = vim.tbl_extend('force', M.config, opts)
  end
  if setup_done then
    return
  end
  setup_done = true

  vim.api.nvim_create_autocmd('QuitPre', {
    group = augroup,
    callback = function()
      for buf in pairs(term_id_by_buf) do
        if vim.api.nvim_buf_is_valid(buf) then
          vim.bo[buf].modified = false
        end
      end
    end,
  })

  vim.api.nvim_create_autocmd('VimResized', {
    group = augroup,
    callback = function()
      for buf in pairs(term_id_by_buf) do
        if vim.api.nvim_buf_is_valid(buf) then
          resize_buf_wins(buf)
        end
      end
    end,
  })

  vim.api.nvim_create_autocmd('WinResized', {
    group = augroup,
    callback = function()
      local wins = vim.v.event and vim.v.event.windows or {}
      for _, win in ipairs(wins) do
        if vim.api.nvim_win_is_valid(win) then
          local buf = vim.api.nvim_win_get_buf(win)
          if term_id_by_buf[buf] ~= nil and vim.api.nvim_win_get_width(win) ~= split_widths[win] then
            resize_win(win, buf)
          end
        end
      end
    end,
  })

  vim.api.nvim_create_autocmd('WinClosed', {
    group = augroup,
    callback = function(ev)
      local closed_win = tonumber(ev.match)
      if not closed_win then
        return
      end
      clear_win_state(closed_win)
      if not vim.api.nvim_win_is_valid(closed_win) then
        return
      end
      local tab = vim.api.nvim_win_get_tabpage(closed_win)

      local prompt_tid = term_id_by_buf[ev.buf]
      if prompt_tid then
        vim.schedule(function()
          if vim.api.nvim_tabpage_is_valid(tab) then
            restore_term_wins(store.get(prompt_tid), tab)
          end
        end)
        return
      end

      local entry = store.get_by_buf(ev.buf)
      if not entry then
        return
      end
      local tid = entry.id
      local tbuf = entry.buf
      vim.schedule(function()
        if not vim.api.nvim_tabpage_is_valid(tab) then
          return
        end
        if tbuf and vim.api.nvim_buf_is_valid(tbuf) and #store.find_wins_in_tab(tbuf, tab) > 0 then
          return
        end
        M.hide_for_term(tid, tab)
      end)
    end,
  })
end

return M
