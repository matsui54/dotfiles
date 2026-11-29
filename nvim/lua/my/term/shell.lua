local store = require('my.term.store')
local window = require('my.term.window')
local yank = require('my.term.yank')

local M = {
  ns = vim.api.nvim_create_namespace('my_term_osc133'),
  signs_enabled = true,
}

local MAX_PROMPTS = 200
local uv = vim.uv or vim.loop
local pending_by_buf = {} ---@type table<integer, { reqs: table[], timer: userdata|nil }>

local function setup_highlights()
  vim.api.nvim_set_hl(0, 'MyTermSignOk', { link = 'DiagnosticOk', default = true })
  vim.api.nvim_set_hl(0, 'MyTermSignErr', { link = 'DiagnosticError', default = true })
end

setup_highlights()

---@param s string
---@return string
local function url_decode(s)
  return (s:gsub('%%(%x%x)', function(hex)
    return string.char(tonumber(hex, 16))
  end))
end

---@param buf integer
---@param prompt MyTermPrompt
local function delete_prompt_marks(buf, prompt)
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  for _, key in ipairs({ 'a_id', 'b_id', 'c_id', 'd_id', 'sign_id' }) do
    if prompt[key] then
      pcall(vim.api.nvim_buf_del_extmark, buf, M.ns, prompt[key])
    end
  end
end

---@param buf integer
---@param id integer|nil
---@return integer|nil row0, integer|nil col0
local function get_mark(buf, id)
  if not id or not buf or not vim.api.nvim_buf_is_valid(buf) then
    return nil, nil
  end
  local pos = vim.api.nvim_buf_get_extmark_by_id(buf, M.ns, id, {})
  if type(pos) == 'table' and pos[1] ~= nil then
    return pos[1], pos[2] or 0
  end
  return nil, nil
end

---@param buf integer
---@param b_id integer|nil
---@param c_id integer|nil
---@return string|nil
local function extract_command_text(buf, b_id, c_id)
  local br0, bc0 = get_mark(buf, b_id)
  local cr0, cc0 = get_mark(buf, c_id)
  if not br0 or not cr0 or cr0 < br0 then
    return nil
  end
  local lines = vim.api.nvim_buf_get_lines(buf, br0, cr0 + 1, false)
  if #lines == 0 then
    return nil
  end
  if #lines == 1 then
    local seg = lines[1]:sub(bc0 + 1, cc0):gsub('\r', '')
    seg = vim.trim(seg)
    return seg ~= '' and seg or nil
  end

  local parts = {}
  for i, raw in ipairs(lines) do
    local s = raw:gsub('\r', '')
    if i == 1 then
      s = s:sub(bc0 + 1)
    elseif i == #lines then
      s = (cc0 > 0) and s:sub(1, cc0) or ''
    end
    if s ~= '' then
      parts[#parts + 1] = s
    end
  end
  local joined = vim.trim(table.concat(parts, ''))
  return joined ~= '' and joined or nil
end

---@param buf integer
---@param row0 integer
---@param col0 integer
---@return integer
local function place_mark(buf, row0, col0)
  local lc = vim.api.nvim_buf_line_count(buf)
  local r0 = math.max(0, math.min(row0, math.max(0, lc - 1)))
  local line = vim.api.nvim_buf_get_lines(buf, r0, r0 + 1, false)[1] or ''
  local c0 = math.max(0, math.min(col0, #line))
  return vim.api.nvim_buf_set_extmark(buf, M.ns, r0, c0, {})
end

---@param buf integer
---@param entry MyTermEntry
---@param req { kind: string, rest?: string, row0: integer, col0: integer }
local function apply_osc133(buf, entry, req)
  local kind = req.kind
  local rest = req.rest
  local row0 = req.row0
  local col0 = req.col0

  if kind == 'A' then
    local prompt = {
      a_id = place_mark(buf, row0, 0),
    }
    entry.prompts[#entry.prompts + 1] = prompt
    while #entry.prompts > MAX_PROMPTS do
      local oldest = table.remove(entry.prompts, 1)
      if oldest then
        delete_prompt_marks(buf, oldest)
      end
    end
    entry.current_prompt = prompt
  elseif kind == 'B' then
    local p = entry.current_prompt
    if p then
      p.b_id = place_mark(buf, row0, col0)
    end
  elseif kind == 'C' then
    local p = entry.current_prompt
    if p then
      p.c_id = place_mark(buf, row0, col0)
      p.started_at = os.time()
      local cmd = extract_command_text(buf, p.b_id, p.c_id)
      if cmd then
        p.cmd = cmd
        entry.last_cmd = cmd
        window.update_float_title(entry)
        pcall(vim.cmd, 'redrawstatus')
      end
    end
  elseif kind == 'D' then
    local p = entry.current_prompt
    local code_str = rest and rest:match('^;(%d+)') or nil
    local code = code_str and tonumber(code_str) or nil
    if p then
      p.d_id = place_mark(buf, row0, col0)
      p.exit_code = code
      p.finished_at = os.time()
      if M.signs_enabled and code ~= nil and p.a_id then
        local a_r0 = get_mark(buf, p.a_id)
        if a_r0 then
          if p.sign_id then
            pcall(vim.api.nvim_buf_del_extmark, buf, M.ns, p.sign_id)
          end
          local ok_s, sid = pcall(vim.api.nvim_buf_set_extmark, buf, M.ns, a_r0, 0, {
            sign_text = (code == 0) and '✓' or '✗',
            sign_hl_group = (code == 0) and 'MyTermSignOk' or 'MyTermSignErr',
            priority = 10,
          })
          if ok_s then
            p.sign_id = sid
          end
        end
      end
    end
    if code ~= nil then
      entry.last_exit = code
    end
  end
end

---@param buf integer
---@param entry? MyTermEntry
function M.flush_pending(buf, entry)
  local st = pending_by_buf[buf]
  if not st then
    return
  end
  if st.timer then
    pcall(function()
      st.timer:stop()
    end)
  end
  if #st.reqs == 0 then
    return
  end
  local reqs = st.reqs
  st.reqs = {}
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  entry = entry or store.get_by_buf(buf)
  if not entry then
    return
  end
  for _, req in ipairs(reqs) do
    apply_osc133(buf, entry, req)
  end
end

---@param buf integer
function M.cleanup_buf(buf)
  local st = pending_by_buf[buf]
  if not st then
    return
  end
  pending_by_buf[buf] = nil
  if st.timer then
    pcall(function()
      st.timer:stop()
      if not st.timer:is_closing() then
        st.timer:close()
      end
    end)
  end
end

---@param ev table
---@param entry? MyTermEntry
function M.on_term_request(ev, entry)
  local buf = ev and ev.buf or vim.api.nvim_get_current_buf()
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  entry = entry or store.get_by_buf(buf)
  if not entry then
    return
  end

  local seq = (ev.data and ev.data.sequence) or vim.v.termrequest
  if type(seq) ~= 'string' or seq == '' then
    return
  end

  local osc7_path = seq:match('^\27%]7;file://[^/]*(/.*)$')
  if osc7_path then
    local decoded = url_decode(osc7_path)
    if #decoded > 1 then
      decoded = decoded:gsub('/+$', '')
    end
    if decoded ~= '' and decoded ~= entry.cwd then
      entry.cwd = decoded
      window.update_float_title(entry)
      pcall(vim.cmd, 'redrawstatus')
    end
    return
  end

  local kind, rest = seq:match('^\27%]133;([A-D])(.*)$')
  if not kind then
    return
  end

  local cursor = ev.data and ev.data.cursor
  local row0 = (type(cursor) == 'table' and cursor[1]) and math.max(0, cursor[1] - 1) or math.max(0, vim.api.nvim_buf_line_count(buf) - 1)
  local col0 = (type(cursor) == 'table' and cursor[2]) and math.max(0, cursor[2]) or 0

  -- Defer extmark placement until Neovim's terminal refresh flushes cells into buffer lines.
  local st = pending_by_buf[buf]
  if not st then
    st = { reqs = {}, timer = uv.new_timer() }
    pending_by_buf[buf] = st
  end
  st.reqs[#st.reqs + 1] = {
    kind = kind,
    rest = rest,
    row0 = row0,
    col0 = col0,
  }
  if st.timer then
    pcall(function()
      st.timer:stop()
      st.timer:start(30, 0, vim.schedule_wrap(function()
        M.flush_pending(buf)
      end))
    end)
  end
end

---@param buf integer
---@param entry? MyTermEntry
---@param row1? integer
---@return string[]|nil lines, MyTermPrompt|nil prompt
function M.get_block_at_cursor(buf, entry, row1)
  entry = entry or store.get_by_buf(buf)
  if not entry or not entry.prompts or #entry.prompts == 0 then
    return nil, nil
  end
  row1 = row1 or vim.api.nvim_win_get_cursor(0)[1]
  local row0 = row1 - 1

  local blocks = {}
  for idx, p in ipairs(entry.prompts) do
    local a_r0 = get_mark(buf, p.a_id)
    local c_r0, c_c0 = get_mark(buf, p.c_id)
    local d_r0, d_c0 = get_mark(buf, p.d_id)
    if a_r0 then
      blocks[#blocks + 1] = {
        idx = idx,
        prompt = p,
        a_r0 = a_r0,
        c_r0 = c_r0,
        c_c0 = c_c0,
        d_r0 = d_r0,
        d_c0 = d_c0,
      }
    end
  end

  if #blocks == 0 then
    return nil, nil
  end

  local chosen_i = nil
  for i = #blocks, 1, -1 do
    if blocks[i].a_r0 <= row0 then
      chosen_i = i
      break
    end
  end
  chosen_i = chosen_i or 1

  local chosen = blocks[chosen_i]
  if not chosen.c_r0 then
    -- Cursor is on an unfinished prompt with no command run yet: fall back to latest executed block.
    for i = chosen_i - 1, 1, -1 do
      if blocks[i].c_r0 then
        chosen_i = i
        chosen = blocks[i]
        break
      end
    end
  end

  if not chosen or not chosen.c_r0 then
    return nil, nil
  end

  local line_count = vim.api.nvim_buf_line_count(buf)
  local out_start1 = (chosen.c_c0 == 0) and (chosen.c_r0 + 1) or (chosen.c_r0 + 2)
  local out_end1
  if chosen.d_r0 then
    local d_row1 = chosen.d_r0 + 1
    out_end1 = (chosen.d_c0 == 0) and (d_row1 - 1) or d_row1
  elseif blocks[chosen_i + 1] then
    out_end1 = blocks[chosen_i + 1].a_r0
  else
    out_end1 = line_count
  end

  out_end1 = math.min(line_count, out_end1)
  if out_start1 < 1 or out_end1 < out_start1 then
    return {}, chosen.prompt
  end

  local raw = vim.api.nvim_buf_get_lines(buf, out_start1 - 1, out_end1, false)
  local lines = yank.unwrap_lines(buf, out_start1, out_end1, raw)
  while #lines > 0 and lines[#lines] == '' do
    table.remove(lines, #lines)
  end

  return lines, chosen.prompt
end

---@param buf integer
---@param entry? MyTermEntry
function M.yank_output(buf, entry)
  local lines, prompt = M.get_block_at_cursor(buf, entry)
  if not lines then
    vim.notify('No OSC 133 command block found', vim.log.levels.INFO)
    return
  end
  if #lines == 0 then
    vim.notify('Command block has no output', vim.log.levels.INFO)
    return
  end

  local reg = vim.v.register
  if reg == nil or reg == '' or reg == '"' then
    reg = ''
  end
  yank.set_yank_registers(reg, lines, 'V')

  local cmd_hint = (prompt and prompt.cmd and prompt.cmd ~= '') and (' (' .. prompt.cmd .. ')') or ''
  vim.notify(string.format('Yanked %d lines%s', #lines, cmd_hint), vim.log.levels.INFO)
end

---@param buf integer
---@param entry? MyTermEntry
function M.open_output_scratch(buf, entry)
  local lines, prompt = M.get_block_at_cursor(buf, entry)
  if not lines then
    vim.notify('No OSC 133 command block found', vim.log.levels.INFO)
    return
  end
  if #lines == 0 then
    vim.notify('Command block has no output', vim.log.levels.INFO)
    return
  end

  local cur_win = vim.api.nvim_get_current_win()
  local cur_tab = vim.api.nvim_get_current_tabpage()
  local cfg = vim.api.nvim_win_get_config(cur_win)
  local is_float = cfg and cfg.relative and cfg.relative ~= ''
  local target = store.get_last_normal_win(cur_tab)

  if target and vim.api.nvim_win_is_valid(target) then
    if is_float and entry then
      window.hide_win(cur_win, entry)
    end
    vim.api.nvim_set_current_win(target)
  else
    if is_float and entry then
      window.hide_win(cur_win, entry)
    end
    vim.cmd('topleft vsplit')
  end

  local sbuf = vim.api.nvim_create_buf(false, true)
  vim.bo[sbuf].buftype = 'nofile'
  vim.bo[sbuf].bufhidden = 'wipe'
  vim.bo[sbuf].swapfile = false
  vim.bo[sbuf].filetype = 'log'

  vim.api.nvim_buf_set_lines(sbuf, 0, -1, false, lines)
  vim.bo[sbuf].modifiable = false
  vim.bo[sbuf].modified = false

  vim.api.nvim_win_set_buf(0, sbuf)
  if prompt and prompt.cmd and prompt.cmd ~= '' then
    pcall(vim.api.nvim_buf_set_name, sbuf, 'term-output://' .. prompt.cmd:gsub('%s+', ' '):sub(1, 48))
  end

  vim.keymap.set('n', 'q', function()
    local win = vim.api.nvim_get_current_win()
    if vim.fn.winnr('$') > 1 then
      pcall(vim.api.nvim_win_close, win, true)
    else
      pcall(vim.cmd, 'bdelete!')
    end
  end, { buffer = sbuf, nowait = true, silent = true, desc = 'Close command output scratch' })
end

function M.setup_highlights()
  setup_highlights()
end

return M
