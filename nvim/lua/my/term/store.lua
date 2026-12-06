local M = {}

---@class MyTermPrompt
---@field a_id integer
---@field b_id? integer
---@field c_id? integer
---@field d_id? integer
---@field sign_id? integer
---@field cmd? string
---@field exit_code? integer
---@field started_at? integer
---@field finished_at? integer

---@class MyTermEntry
---@field id integer
---@field buf integer
---@field job_id integer
---@field name? string
---@field cmd_key? string
---@field transient? boolean
---@field cmd string|string[]
---@field cwd string
---@field running boolean
---@field exit_code? integer
---@field created_at integer
---@field last_used integer
---@field last_mode 't'|'n'
---@field last_layout 'vertical'|'horizontal'|'float'|'tab'|'current'
---@field prompts MyTermPrompt[]
---@field current_prompt? MyTermPrompt
---@field last_cmd? string
---@field last_exit? integer
---@field pty_cols integer

local state = {
  next_id = 1,
  seq = 0,
  entries = {}, ---@type table<integer, MyTermEntry>
  by_buf = {}, ---@type table<integer, integer>
  by_key = {}, ---@type table<string, integer>
  current_id = nil, ---@type integer|nil
  last_normal_win_by_tab = {}, ---@type table<integer, integer>
}

---@return integer
local function next_seq()
  state.seq = state.seq + 1
  return state.seq
end

---@param id integer
local function remove_raw(id)
  local entry = state.entries[id]
  if not entry then
    return
  end
  state.entries[id] = nil
  if entry.buf and state.by_buf[entry.buf] == id then
    state.by_buf[entry.buf] = nil
  end
  if entry.cmd_key and state.by_key[entry.cmd_key] == id then
    state.by_key[entry.cmd_key] = nil
  end
end

local function pick_fallback_current()
  local best_main = nil
  for _, entry in pairs(state.entries) do
    if entry.buf and vim.api.nvim_buf_is_valid(entry.buf) and not entry.cmd_key and not entry.transient then
      if not best_main or entry.last_used > best_main.last_used then
        best_main = entry
      end
    end
  end
  state.current_id = best_main and best_main.id or nil
end

function M.prune()
  local removed_current = false
  local to_remove = {}
  for id, entry in pairs(state.entries) do
    if not entry.buf or not vim.api.nvim_buf_is_valid(entry.buf) then
      to_remove[#to_remove + 1] = id
    end
  end
  for _, id in ipairs(to_remove) do
    if state.current_id == id then
      removed_current = true
    end
    remove_raw(id)
  end
  if removed_current or (state.current_id and not state.entries[state.current_id]) then
    pick_fallback_current()
  end
end

---@param buf integer|nil
---@return boolean
function M.is_term_buf(buf)
  return type(buf) == 'number' and vim.api.nvim_buf_is_valid(buf) and vim.bo[buf].buftype == 'terminal'
end

---@param opts { buf: integer, job_id?: integer, name?: string, cmd_key?: string, transient?: boolean, cmd?: string|string[], cwd?: string, running?: boolean, exit_code?: integer, last_mode?: 't'|'n', last_layout?: string, pty_cols?: integer }
---@return MyTermEntry
function M.add(opts)
  M.prune()
  local id = state.next_id
  state.next_id = id + 1
  local seq = next_seq()

  local entry = {
    id = id,
    buf = opts.buf,
    job_id = opts.job_id or 0,
    name = opts.name,
    cmd_key = opts.cmd_key,
    transient = opts.transient == true,
    cmd = opts.cmd or vim.o.shell,
    cwd = opts.cwd or vim.fn.getcwd(),
    running = opts.running ~= false,
    exit_code = opts.exit_code,
    created_at = os.time(),
    last_used = seq,
    last_mode = opts.last_mode or 't',
    last_layout = opts.last_layout or 'vertical',
    prompts = {},
    current_prompt = nil,
    last_cmd = nil,
    last_exit = nil,
    pty_cols = opts.pty_cols or 80,
  }

  state.entries[id] = entry
  state.by_buf[entry.buf] = id
  if entry.cmd_key and entry.cmd_key ~= '' then
    state.by_key[entry.cmd_key] = id
  end
  if not entry.cmd_key and not entry.transient then
    state.current_id = id
  end

  return entry
end

---@param id integer
function M.remove(id)
  local was_current = (state.current_id == id)
  remove_raw(id)
  if was_current then
    pick_fallback_current()
  end
end

---@param id integer|nil
---@return MyTermEntry|nil
function M.get(id)
  if not id then
    return nil
  end
  M.prune()
  return state.entries[id]
end

---@param buf integer|nil
---@return MyTermEntry|nil
function M.get_by_buf(buf)
  if not buf then
    return nil
  end
  if buf == 0 then
    buf = vim.api.nvim_get_current_buf()
  end
  M.prune()
  local id = state.by_buf[buf]
  return id and state.entries[id] or nil
end

---@param key string|nil
---@return MyTermEntry|nil
function M.get_by_key(key)
  if not key or key == '' then
    return nil
  end
  M.prune()
  local id = state.by_key[key]
  return id and state.entries[id] or nil
end

---@param id integer
---@param opts? { set_current?: boolean, force_current?: boolean }
function M.touch(id, opts)
  local entry = M.get(id)
  if not entry then
    return
  end
  entry.last_used = next_seq()
  local set_current = not opts or opts.set_current ~= false
  if set_current and ((not entry.cmd_key and not entry.transient) or (opts and opts.force_current)) then
    state.current_id = id
  end
end

---@return MyTermEntry|nil
function M.get_current()
  M.prune()
  if state.current_id and state.entries[state.current_id] then
    return state.entries[state.current_id]
  end
  pick_fallback_current()
  return state.current_id and state.entries[state.current_id] or nil
end

---@return MyTermEntry[]
function M.list()
  M.prune()
  local out = {}
  for _, entry in pairs(state.entries) do
    out[#out + 1] = entry
  end
  table.sort(out, function(a, b)
    if a.last_used ~= b.last_used then
      return a.last_used > b.last_used
    end
    return a.id > b.id
  end)
  return out
end

---@param buf integer
---@param tab? integer
---@return integer[]
function M.find_wins_in_tab(buf, tab)
  tab = tab or vim.api.nvim_get_current_tabpage()
  if not vim.api.nvim_tabpage_is_valid(tab) or not vim.api.nvim_buf_is_valid(buf) then
    return {}
  end
  local wins = {}
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
    if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == buf then
      wins[#wins + 1] = win
    end
  end
  return wins
end

---@param tab? integer
---@return { win: integer, entry: MyTermEntry }[]
function M.find_all_term_wins_in_tab(tab)
  M.prune()
  tab = tab or vim.api.nvim_get_current_tabpage()
  if not vim.api.nvim_tabpage_is_valid(tab) then
    return {}
  end
  local out = {}
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
    if vim.api.nvim_win_is_valid(win) then
      local buf = vim.api.nvim_win_get_buf(win)
      local id = state.by_buf[buf]
      local entry = id and state.entries[id] or nil
      if entry then
        out[#out + 1] = { win = win, entry = entry }
      end
    end
  end
  table.sort(out, function(a, b)
    if a.entry.last_used ~= b.entry.last_used then
      return a.entry.last_used > b.entry.last_used
    end
    return a.win < b.win
  end)
  return out
end

---@param buf integer
---@return integer[]
function M.find_tabs_for_buf(buf)
  if not vim.api.nvim_buf_is_valid(buf) then
    return {}
  end
  local tabs = {}
  for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
      if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == buf then
        tabs[#tabs + 1] = vim.api.nvim_tabpage_get_number(tab)
        break
      end
    end
  end
  table.sort(tabs)
  return tabs
end

---@param win integer
---@return boolean
local function is_normal_editable_win(win)
  if not win or not vim.api.nvim_win_is_valid(win) then
    return false
  end
  local cfg = vim.api.nvim_win_get_config(win)
  if cfg and cfg.relative and cfg.relative ~= '' then
    return false
  end
  if vim.wo[win].winfixbuf then
    return false
  end
  local buf = vim.api.nvim_win_get_buf(win)
  if not vim.api.nvim_buf_is_valid(buf) or M.is_term_buf(buf) then
    return false
  end
  return vim.bo[buf].buftype == ''
end

---@param win integer
function M.set_last_normal_win(win)
  if not is_normal_editable_win(win) then
    return
  end
  local tab = vim.api.nvim_win_get_tabpage(win)
  state.last_normal_win_by_tab[tab] = win
end

---@param tab? integer
---@return integer|nil
function M.get_last_normal_win(tab)
  tab = tab or vim.api.nvim_get_current_tabpage()
  if not vim.api.nvim_tabpage_is_valid(tab) then
    return nil
  end
  local win = state.last_normal_win_by_tab[tab]
  if win and vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_tabpage(win) == tab and is_normal_editable_win(win) then
    return win
  end
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
    if is_normal_editable_win(w) then
      state.last_normal_win_by_tab[tab] = w
      return w
    end
  end
  return nil
end

---@param entry MyTermEntry
---@return string
function M.display_name(entry)
  if entry.name and entry.name ~= '' then
    return entry.name
  end
  if entry.last_cmd and entry.last_cmd ~= '' then
    local one_line = entry.last_cmd:gsub('%s+', ' ')
    one_line = vim.trim(one_line)
    if #one_line > 36 then
      one_line = one_line:sub(1, 35) .. '…'
    end
    if one_line ~= '' then
      return one_line
    end
  end
  local cmd0 = type(entry.cmd) == 'table' and entry.cmd[1] or entry.cmd
  if type(cmd0) == 'string' and cmd0 ~= '' then
    return vim.fn.fnamemodify(cmd0, ':t')
  end
  return 'term #' .. tostring(entry.id)
end

return M
