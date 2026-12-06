local store = require('my.term.store')

local M = {}

local setup_done = false
local augroup = vim.api.nvim_create_augroup('my_term_editor', { clear = true })

---@class MyTermEditorSession
---@field chan_id integer
---@field bufs table<integer, boolean>
---@field remaining integer
---@field exit_code integer
---@field notified boolean
---@field origin_win integer|nil
---@field origin_was_term_mode boolean
---@field origin_term_entry MyTermEntry|nil
---@field is_cmdline boolean

local sessions_by_buf = {} ---@type table<integer, MyTermEditorSession>
local active_sessions = {} ---@type table<MyTermEditorSession, boolean>

local CLIENT_PATH = vim.fs.normalize(
  vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':h') .. '/editor_client.lua'
)

---@param s string
---@return string
local function quote_arg(s)
  if s:match('^[%w%._/%-]+$') then
    return s
  end
  return vim.fn.shellescape(s)
end

---@return string
function M.editor_cmd()
  local prog = vim.v.progpath
  if not prog or prog == '' then
    prog = 'nvim'
  end
  return quote_arg(prog) .. ' -l ' .. quote_arg(CLIENT_PATH)
end

---@return table<string, string>|nil
function M.env()
  local server = vim.v.servername
  if not server or server == '' then
    return nil
  end
  local cmd = M.editor_cmd()
  return {
    NVIM = server,
    EDITOR = cmd,
    VISUAL = cmd,
    GIT_EDITOR = cmd,
  }
end

---@param files string[]
---@return boolean
local function is_zsh_cmdline_files(files)
  for _, f in ipairs(files or {}) do
    local p = vim.fs.normalize(f)
    if p:match('/zsh[^/]+%.zsh$') or p:match('^zsh[^/]+%.zsh$') then
      return true
    end
  end
  return false
end

local function ensure_non_floating_win()
  local cfg = vim.api.nvim_win_get_config(0)
  if not cfg or not cfg.relative or cfg.relative == '' then
    return
  end
  local fallback = store.get_last_normal_win(0)
  if fallback and vim.api.nvim_win_is_valid(fallback) then
    pcall(vim.api.nvim_set_current_win, fallback)
    return
  end
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    local wcfg = vim.api.nvim_win_get_config(w)
    if not wcfg or not wcfg.relative or wcfg.relative == '' then
      pcall(vim.api.nvim_set_current_win, w)
      return
    end
  end
end

---@param session MyTermEditorSession
local function notify_session(session)
  if not session or session.notified then
    return
  end
  session.notified = true
  active_sessions[session] = nil
  if session.chan_id and session.chan_id > 0 then
    pcall(
      vim.rpcnotify,
      session.chan_id,
      'nvim_exec_lua',
      '_G.__my_term_editor_exit = ...',
      { session.exit_code or 0 }
    )
  end
end

---@param session MyTermEditorSession
local function finish_session_if_done(session)
  if not session or session.remaining > 0 then
    return
  end
  notify_session(session)
  vim.schedule(function()
    if session.origin_win and vim.api.nvim_win_is_valid(session.origin_win) then
      pcall(vim.api.nvim_set_current_win, session.origin_win)
      if session.origin_was_term_mode and session.origin_term_entry and session.origin_term_entry.running then
        if vim.api.nvim_get_current_buf() == session.origin_term_entry.buf then
          pcall(vim.cmd, 'startinsert')
        end
      end
    end
  end)
end

---@param buf integer
local function install_cq_abbrev(buf)
  for _, lhs in ipairs({ 'cq', 'cquit' }) do
    vim.keymap.set('ca', lhs, function()
      if vim.fn.getcmdtype() == ':' and vim.fn.getcmdline():match('^%s*' .. lhs .. '$') then
        return 'TermEditAbort'
      end
      return lhs
    end, { buffer = buf, expr = true })
  end
end

---@param buf integer
---@param session MyTermEditorSession
---@param is_cmdline boolean
local function attach_session_buf(buf, session, is_cmdline)
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  if vim.bo[buf].buftype == '' then
    vim.bo[buf].bufhidden = 'wipe'
  end
  if is_cmdline then
    vim.bo[buf].swapfile = false
  end

  if not session.bufs[buf] then
    session.bufs[buf] = true
    session.remaining = session.remaining + 1
  end
  sessions_by_buf[buf] = session
  install_cq_abbrev(buf)

  vim.api.nvim_create_autocmd('BufWipeout', {
    group = augroup,
    buffer = buf,
    once = true,
    callback = function()
      local s = sessions_by_buf[buf]
      sessions_by_buf[buf] = nil
      if not s then
        return
      end
      if s.bufs[buf] then
        s.bufs[buf] = nil
        s.remaining = math.max(0, s.remaining - 1)
      end
      finish_session_if_done(s)
    end,
  })
end

---@param cmds string[]|nil
local function run_cmds(cmds)
  for _, cmd in ipairs(cmds or {}) do
    if type(cmd) == 'string' and cmd ~= '' then
      pcall(vim.cmd, cmd)
    end
  end
end

---@param files string[]
---@param cmds string[]|nil
local function handle_nonblocking(files, cmds)
  local cur_win = vim.api.nvim_get_current_win()
  local cur_tab = vim.api.nvim_get_current_tabpage()
  local cur_buf = vim.api.nvim_win_get_buf(cur_win)
  local cur_cfg = vim.api.nvim_win_get_config(cur_win)
  local is_float = cur_cfg and cur_cfg.relative and cur_cfg.relative ~= ''

  local target = store.get_last_normal_win(cur_tab)
  if target and vim.api.nvim_win_is_valid(target) then
    vim.api.nvim_set_current_win(target)
  elseif is_float then
    ensure_non_floating_win()
    if store.is_term_buf(vim.api.nvim_get_current_buf()) or vim.wo.winfixbuf then
      vim.cmd('topleft vsplit')
    end
  elseif store.is_term_buf(cur_buf) or vim.wo.winfixbuf then
    vim.cmd('topleft vsplit')
  end

  if not files or #files == 0 then
    run_cmds(cmds)
    return
  end

  for idx, file in ipairs(files) do
    local escaped = vim.fn.fnameescape(file)
    if idx == 1 then
      vim.cmd('edit ' .. escaped)
      run_cmds(cmds)
    else
      vim.cmd('split ' .. escaped)
    end
  end
end

---@param req { chan_id?: integer, files?: string[], cmds?: string[], wait?: boolean, cwd?: string }
---@return { wait: boolean, code?: integer }
function M.handle_request(req)
  M.setup()
  req = req or {}
  local files = req.files or {}
  local cmds = req.cmds or {}

  local origin_win = vim.api.nvim_get_current_win()
  local origin_buf = vim.api.nvim_win_get_buf(origin_win)
  local origin_mode = vim.api.nvim_get_mode().mode
  local origin_term_entry = store.get_by_buf(origin_buf)
  local origin_was_term_mode = origin_mode:sub(1, 1) == 't'

  if origin_was_term_mode then
    require('my.term').exit_terminal_mode(origin_term_entry)
  end

  if req.wait == false then
    handle_nonblocking(files, cmds)
    return { wait = false, code = 0 }
  end

  local is_cmdline = is_zsh_cmdline_files(files)
  ensure_non_floating_win()

  local session = {
    chan_id = req.chan_id or 0,
    bufs = {},
    remaining = 0,
    exit_code = 0,
    notified = false,
    origin_win = origin_win,
    origin_was_term_mode = origin_was_term_mode,
    origin_term_entry = origin_term_entry,
    is_cmdline = is_cmdline,
  }
  active_sessions[session] = true

  local first_win = nil
  if #files == 0 then
    if is_cmdline then
      local h = math.min(6, math.max(3, math.floor(vim.api.nvim_win_get_height(0) / 2)))
      vim.cmd('aboveleft ' .. h .. 'new')
    else
      vim.cmd('vnew')
    end
    first_win = vim.api.nvim_get_current_win()
    attach_session_buf(vim.api.nvim_get_current_buf(), session, is_cmdline)
    run_cmds(cmds)
  else
    for idx, file in ipairs(files) do
      local escaped = vim.fn.fnameescape(file)
      if idx == 1 then
        if is_cmdline then
          local h = math.min(6, math.max(3, math.floor(vim.api.nvim_win_get_height(0) / 2)))
          vim.cmd('aboveleft ' .. h .. 'split ' .. escaped)
        else
          vim.cmd('vsplit ' .. escaped)
        end
        first_win = vim.api.nvim_get_current_win()
        attach_session_buf(vim.api.nvim_get_current_buf(), session, is_cmdline)
        run_cmds(cmds)
      else
        vim.cmd('split ' .. escaped)
        attach_session_buf(vim.api.nvim_get_current_buf(), session, is_cmdline)
      end
    end
  end

  if first_win and vim.api.nvim_win_is_valid(first_win) then
    pcall(vim.api.nvim_set_current_win, first_win)
  end

  return { wait = true }
end

function M.setup()
  local env = M.env()
  if env then
    for k, v in pairs(env) do
      vim.env[k] = v
    end
  end

  if setup_done then
    return
  end
  setup_done = true

  vim.api.nvim_create_autocmd('VimLeavePre', {
    group = augroup,
    callback = function()
      for session in pairs(active_sessions) do
        session.exit_code = 1
        notify_session(session)
      end
    end,
  })

  vim.api.nvim_create_user_command('TermEditAbort', function(opts)
    local buf = vim.api.nvim_get_current_buf()
    local session = sessions_by_buf[buf]
    if not session then
      local code = tonumber(opts.args)
      if code and code > 0 then
        vim.cmd('cquit ' .. tostring(code))
      else
        vim.cmd('cquit' .. (opts.bang and '!' or ''))
      end
      return
    end

    local code = tonumber(opts.args)
    session.exit_code = (code and code > 0) and code or 1

    local to_wipe = {}
    for b in pairs(session.bufs) do
      to_wipe[#to_wipe + 1] = b
    end
    for _, b in ipairs(to_wipe) do
      if vim.api.nvim_buf_is_valid(b) then
        pcall(vim.cmd, 'silent! bwipeout! ' .. tostring(b))
      end
    end
    finish_session_if_done(session)
  end, { nargs = '?', bang = true, desc = 'Abort remote editor session (replacement for :cq)' })
end

return M
