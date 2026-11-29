local store = require('my.term.store')

local M = {
  enabled = true,
  ns = vim.api.nvim_create_namespace('my_term_softwrap'),
}

local pending = {} ---@type table<integer, { min_row: integer, max_row: integer, scheduled: boolean }>
local attached_bufs = {} ---@type table<integer, boolean>
local in_post = false

---@return boolean
function M.toggle()
  M.enabled = not M.enabled
  vim.notify('Terminal auto-unwrap yank: ' .. (M.enabled and 'ON' or 'OFF'), vim.log.levels.INFO)
  return M.enabled
end

---@param win integer
---@return integer|nil
function M.get_term_text_width(win)
  if not win or not vim.api.nvim_win_is_valid(win) then
    return nil
  end
  local info = vim.fn.getwininfo(win)
  if type(info) == 'table' and info[1] then
    local w = (info[1].width or vim.api.nvim_win_get_width(win)) - (info[1].textoff or 0)
    return math.max(1, w)
  end
  return math.max(1, vim.api.nvim_win_get_width(win))
end

---@param buf integer
---@param entry? MyTermEntry
---@return integer
local function resolve_pty_cols(buf, entry)
  local cur_win = vim.api.nvim_get_current_win()
  if vim.api.nvim_win_is_valid(cur_win) and vim.api.nvim_win_get_buf(cur_win) == buf then
    local w = M.get_term_text_width(cur_win)
    if w then
      if entry then
        entry.pty_cols = w
      end
      return w
    end
  end

  local wins = vim.fn.win_findbuf(buf)
  for _, win in ipairs(wins) do
    local w = M.get_term_text_width(win)
    if w then
      if entry then
        entry.pty_cols = w
      end
      return w
    end
  end

  if entry and entry.pty_cols and entry.pty_cols > 0 then
    return entry.pty_cols
  end
  return math.max(1, vim.o.columns)
end

---@param line string
---@param next_line string
---@param cols integer
---@return boolean
local function should_mark_soft_wrap(line, next_line, cols)
  if line == '' or next_line == '' then
    return false
  end
  local w = vim.fn.strdisplaywidth(line)
  if w == cols then
    return true
  end
  if w == cols - 1 then
    local first_ch = vim.fn.strcharpart(next_line, 0, 1)
    if first_ch ~= '' and vim.fn.strdisplaywidth(first_ch) == 2 then
      return true
    end
  end
  return false
end

---@param buf integer
---@param start_row0 integer
---@param end_row0 integer
---@param cols integer
local function scan_range(buf, start_row0, end_row0, cols)
  if not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  local line_count = vim.api.nvim_buf_line_count(buf)
  if line_count < 2 then
    vim.api.nvim_buf_clear_namespace(buf, M.ns, 0, -1)
    return
  end

  local r_from = math.max(0, start_row0)
  local r_to = math.min(line_count - 2, end_row0)
  if r_from > r_to then
    return
  end

  -- Fetch r_from .. (r_to + 1) inclusive (end index is exclusive in nvim_buf_get_lines)
  local lines = vim.api.nvim_buf_get_lines(buf, r_from, r_to + 2, false)
  vim.api.nvim_buf_clear_namespace(buf, M.ns, r_from, r_to + 1)

  for idx = 1, (r_to - r_from + 1) do
    local line = lines[idx] or ''
    local next_line = lines[idx + 1] or ''
    if should_mark_soft_wrap(line, next_line, cols) then
      local row0 = r_from + idx - 1
      pcall(vim.api.nvim_buf_set_extmark, buf, M.ns, row0, 0, {})
    end
  end
end

---@param buf integer
---@param entry? MyTermEntry
---@param win? integer
function M.refresh_visible(buf, entry, win)
  if not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  entry = entry or store.get_by_buf(buf)
  local cols
  if win and vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == buf then
    cols = M.get_term_text_width(win)
    if cols and entry then
      entry.pty_cols = cols
    end
  end
  cols = cols or resolve_pty_cols(buf, entry)

  local line_count = vim.api.nvim_buf_line_count(buf)
  local win_h = (win and vim.api.nvim_win_is_valid(win)) and vim.api.nvim_win_get_height(win) or vim.o.lines
  local start_row0 = math.max(0, line_count - win_h - 5)
  local end_row0 = math.max(0, line_count - 2)
  scan_range(buf, start_row0, end_row0, cols)
end

---@param buf integer
---@param entry? MyTermEntry
---@param on_flush? fun(buf: integer, entry?: MyTermEntry)
function M.attach(buf, entry, on_flush)
  if not buf or not vim.api.nvim_buf_is_valid(buf) or attached_bufs[buf] then
    return
  end
  attached_bufs[buf] = true

  vim.api.nvim_buf_attach(buf, false, {
    on_lines = function(_, b, _, first, _, new_last)
      local state = pending[b]
      if not state then
        state = {
          min_row = first,
          max_row = new_last,
          scheduled = false,
        }
        pending[b] = state
      else
        if first < state.min_row then
          state.min_row = first
        end
        if new_last > state.max_row then
          state.max_row = new_last
        end
      end

      if not state.scheduled then
        state.scheduled = true
        vim.schedule(function()
          local st = pending[b]
          pending[b] = nil
          if not st or not vim.api.nvim_buf_is_valid(b) then
            return
          end
          local e = entry or store.get_by_buf(b)
          local cols = resolve_pty_cols(b, e)
          local lc = vim.api.nvim_buf_line_count(b)
          local r0 = math.max(0, st.min_row - 1)
          local r1 = math.min(lc - 2, st.max_row)
          if r1 >= r0 then
            scan_range(b, r0, r1, cols)
          end
          if on_flush then
            on_flush(b, e)
          end
        end)
      end
    end,
    on_detach = function(_, b)
      attached_bufs[b] = nil
      pending[b] = nil
    end,
  })
end

---@param buf integer
---@param row0 integer
---@return boolean
function M.is_soft_wrapped(buf, row0)
  if not vim.api.nvim_buf_is_valid(buf) or row0 < 0 then
    return false
  end
  local line_count = vim.api.nvim_buf_line_count(buf)
  if row0 + 1 >= line_count then
    return false
  end
  local marks = vim.api.nvim_buf_get_extmarks(buf, M.ns, { row0, 0 }, { row0, -1 }, { limit = 1 })
  if #marks == 0 then
    return false
  end
  local next_line = vim.api.nvim_buf_get_lines(buf, row0 + 1, row0 + 2, false)[1]
  return next_line ~= nil and next_line ~= ''
end

---@param buf integer
---@param start_row1 integer
---@param end_row1 integer
---@param raw_lines string[]
---@return string[]
function M.unwrap_lines(buf, start_row1, end_row1, raw_lines)
  if not raw_lines or #raw_lines == 0 then
    return {}
  end

  local out = {}
  local cur = (raw_lines[1] or ''):gsub('\r', '')

  for i = 1, #raw_lines - 1 do
    local row0 = start_row1 + i - 2
    local next_piece = (raw_lines[i + 1] or ''):gsub('\r', '')
    if row0 >= 0 and (start_row1 + i - 1) < end_row1 and M.is_soft_wrapped(buf, row0) then
      cur = cur .. next_piece
    else
      out[#out + 1] = cur
      cur = next_piece
    end
  end
  out[#out + 1] = cur
  return out
end

---@param buf integer
---@param row1 integer
---@param col0 integer
---@return string logical_line, integer logical_col0, integer start_row1, integer end_row1
function M.get_logical_line(buf, row1, col0)
  local line_count = vim.api.nvim_buf_line_count(buf)
  local r1 = math.max(1, math.min(row1, line_count))
  local start_row1 = r1
  while start_row1 > 1 and M.is_soft_wrapped(buf, start_row1 - 2) do
    start_row1 = start_row1 - 1
  end

  local end_row1 = r1
  while end_row1 < line_count and M.is_soft_wrapped(buf, end_row1 - 1) do
    end_row1 = end_row1 + 1
  end

  local raw = vim.api.nvim_buf_get_lines(buf, start_row1 - 1, end_row1, false)
  local parts = {}
  local logical_col0 = col0 or 0
  local prefix_bytes = 0

  for i, s in ipairs(raw) do
    local cleaned = s:gsub('\r', '')
    local cur_row1 = start_row1 + i - 1
    if cur_row1 < r1 then
      prefix_bytes = prefix_bytes + #cleaned
    elseif cur_row1 == r1 then
      logical_col0 = prefix_bytes + math.min(col0 or 0, #cleaned)
    end
    parts[#parts + 1] = cleaned
  end

  return table.concat(parts), logical_col0, start_row1, end_row1
end

---@param regname string
---@param lines string[]
---@param regtype string
function M.set_yank_registers(regname, lines, regtype)
  vim.fn.setreg(regname, lines, regtype)
  if regname == '' then
    vim.fn.setreg('0', lines, regtype)
    local cb = vim.o.clipboard or ''
    if cb:find('unnamedplus', 1, true) then
      pcall(vim.fn.setreg, '+', lines, regtype)
    end
    if cb:find('unnamed', 1, true) then
      pcall(vim.fn.setreg, '*', lines, regtype)
    end
  end
end

---@param ev table
function M.on_text_yank_post(ev)
  if in_post or not M.enabled then
    return
  end
  local buf = ev and ev.buf or vim.api.nvim_get_current_buf()
  if not buf or not vim.api.nvim_buf_is_valid(buf) or vim.bo[buf].buftype ~= 'terminal' then
    return
  end

  local v = vim.v.event
  if type(v) ~= 'table' or v.operator ~= 'y' then
    return
  end

  local regcontents = v.regcontents
  if type(regcontents) ~= 'table' or #regcontents <= 1 then
    return
  end

  local regtype = v.regtype or 'v'
  if regtype:sub(1, 1) == '\22' then
    -- Blockwise (<C-v>) yank is preserved verbatim
    return
  end

  local p1 = vim.fn.getpos("'[")[2]
  local p2 = vim.fn.getpos("']")[2]
  if not p1 or not p2 or p2 < p1 or (p2 - p1 + 1) ~= #regcontents then
    return
  end

  local joined = M.unwrap_lines(buf, p1, p2, regcontents)
  if #joined >= #regcontents then
    return
  end

  in_post = true
  local ok, err = pcall(M.set_yank_registers, v.regname or '', joined, regtype)
  in_post = false
  if not ok then
    vim.notify('my.term.yank error: ' .. tostring(err), vim.log.levels.DEBUG)
  end
end

return M
