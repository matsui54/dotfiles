local store = require('my.term.store')
local window = require('my.term.window')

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
---@field edit_kind 'cmdline'|'prompt'|'normal'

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

local GIT_EDITOR_FILES = {
  COMMIT_EDITMSG = true,
  MERGE_MSG = true,
  TAG_EDITMSG = true,
  SQUASH_MSG = true,
  NOTES_EDITMSG = true,
  ['git-rebase-todo'] = true,
  ['addp-hunk-edit.diff'] = true,
}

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

---@param norm_path string
---@return boolean
local function is_in_temp_dir(norm_path)
  local tmp_dirs = { '/tmp', '/var/tmp', '/private/tmp', '/dev/shm' }
  for _, env_key in ipairs({ 'TMPDIR', 'TEMP', 'TMP' }) do
    local v = vim.env[env_key]
    if type(v) == 'string' and v ~= '' then
      tmp_dirs[#tmp_dirs + 1] = vim.fs.normalize(v)
    end
  end
  for _, dir in ipairs(tmp_dirs) do
    local base = dir:gsub('/+$', '')
    if base ~= '' and vim.startswith(norm_path, base .. '/') then
      return true
    end
  end
  return false
end

---@param text string|nil
---@return boolean
local function matches_ai_cli_name(text)
  if type(text) ~= 'string' or text == '' then
    return false
  end
  local lower = text:lower()
  for _, name in ipairs({ 'agy', 'antigravity', 'claude', 'codex', 'gemini' }) do
    if lower:find(name, 1, true) then
      return true
    end
  end
  return false
end

---@param entry MyTermEntry|nil
---@return boolean
local function is_ai_cli_term(entry)
  if not entry then
    return false
  end
  local cmd0 = type(entry.cmd) == 'table' and entry.cmd[1] or entry.cmd
  if matches_ai_cli_name(cmd0) or matches_ai_cli_name(entry.last_cmd) or matches_ai_cli_name(entry.name) then
    return true
  end
  if entry.running and type(entry.job_id) == 'number' and entry.job_id > 0 then
    local ok_pid, pid = pcall(vim.fn.jobpid, entry.job_id)
    if ok_pid and type(pid) == 'number' and pid > 0 then
      local uv = vim.uv or vim.loop
      local task_dir = '/proc/' .. tostring(pid) .. '/task'
      local handle = uv.fs_scandir(task_dir)
      if handle then
        while true do
          local tid = uv.fs_scandir_next(handle)
          if not tid then
            break
          end
          local f = io.open(task_dir .. '/' .. tid .. '/children', 'r')
          if f then
            local children = f:read('*a')
            f:close()
            for cpid in (children or ''):gmatch('%d+') do
              local cf = io.open('/proc/' .. cpid .. '/comm', 'r')
              if cf then
                local comm = vim.trim(cf:read('*a') or '')
                cf:close()
                if matches_ai_cli_name(comm) then
                  return true
                end
              end
            end
          end
        end
      end
    end
  end
  return false
end

---@param files string[]
---@param origin_term_entry MyTermEntry|nil
---@return 'cmdline'|'prompt'|'normal'
local function detect_edit_kind(files, origin_term_entry)
  if is_zsh_cmdline_files(files) then
    return 'cmdline'
  end

  local ai_term = is_ai_cli_term(origin_term_entry)
  for _, f in ipairs(files or {}) do
    local p = vim.fs.normalize(f)
    local base = vim.fn.fnamemodify(p, ':t')
    if GIT_EDITOR_FILES[base] or p:find('/%.git/', 1, false) then
      return 'normal'
    end

    local lower_base = base:lower()
    local lower_path = p:lower()
    if lower_base:find('claude%-prompt') or lower_base:find('tmpclaude') or lower_base:find('agy%-prompt') then
      return 'prompt'
    end

    if is_in_temp_dir(p) then
      if lower_base:match('%.md$') or lower_base:match('%.txt$') then
        return 'prompt'
      end
      if matches_ai_cli_name(lower_path) or lower_base:find('prompt', 1, true) then
        return 'prompt'
      end
      if ai_term then
        return 'prompt'
      end
    end
  end

  return 'normal'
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

local PROMPT_MAX_HEIGHT = 12
local prompt_win_widths = {} ---@type table<integer, integer>

---@param win integer
---@param buf integer
---@return integer
local function compute_prompt_text_height(win, buf)
  local ok, res = pcall(vim.api.nvim_win_text_height, win, { start_row = 0, end_row = -1 })
  if ok and type(res) == 'table' and type(res.all) == 'number' then
    return math.max(1, res.all)
  end
  return math.max(1, vim.api.nvim_buf_line_count(buf))
end

---@param win integer
---@param buf integer
local function resize_prompt_win(win, buf)
  if not win or not vim.api.nvim_win_is_valid(win) then
    return
  end
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  local cfg = vim.api.nvim_win_get_config(win)
  if cfg and cfg.relative and cfg.relative ~= '' then
    return
  end
  if vim.api.nvim_win_get_buf(win) ~= buf then
    return
  end

  local avail_h = math.max(1, vim.o.lines - vim.o.cmdheight - 2)
  local max_h = math.min(PROMPT_MAX_HEIGHT, math.max(1, math.floor(avail_h / 2)))
  local text_h = compute_prompt_text_height(win, buf)
  local target_h = math.max(1, math.min(max_h, text_h))

  prompt_win_widths[win] = vim.api.nvim_win_get_width(win)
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
local function resize_prompt_wins(buf)
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    resize_prompt_win(win, buf)
  end
end

---@param buf integer
---@param session MyTermEditorSession
---@param edit_kind 'cmdline'|'prompt'|'normal'
local function attach_session_buf(buf, session, edit_kind)
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  if vim.bo[buf].buftype == '' then
    vim.bo[buf].bufhidden = 'wipe'
  end
  if edit_kind == 'cmdline' or edit_kind == 'prompt' then
    vim.bo[buf].swapfile = false
  end
  if edit_kind == 'prompt' and vim.bo[buf].filetype == '' then
    vim.bo[buf].filetype = 'markdown'
  end

  if not session.bufs[buf] then
    session.bufs[buf] = true
    session.remaining = session.remaining + 1
  end
  sessions_by_buf[buf] = session
  install_cq_abbrev(buf)

  if edit_kind == 'prompt' then
    vim.api.nvim_create_autocmd({ 'TextChanged', 'TextChangedI', 'TextChangedP', 'BufWinEnter' }, {
      group = augroup,
      buffer = buf,
      callback = function()
        resize_prompt_wins(buf)
      end,
    })
  end

  vim.api.nvim_create_autocmd('BufWipeout', {
    group = augroup,
    buffer = buf,
    once = true,
    callback = function()
      for w in pairs(prompt_win_widths) do
        if not vim.api.nvim_win_is_valid(w) then
          prompt_win_widths[w] = nil
        end
      end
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

---@param cur_tab integer
---@return integer|nil
local function find_normal_win(cur_tab)
  local target = store.get_last_normal_win(cur_tab)
  if target and vim.api.nvim_win_is_valid(target) then
    local tcfg = vim.api.nvim_win_get_config(target)
    local tfloat = tcfg and tcfg.relative and tcfg.relative ~= ''
    local tbuf = vim.api.nvim_win_get_buf(target)
    if not tfloat and not vim.wo[target].winfixbuf and not store.is_term_buf(tbuf) then
      return target
    end
  end

  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(cur_tab)) do
    if vim.api.nvim_win_is_valid(w) then
      local wcfg = vim.api.nvim_win_get_config(w)
      local wfloat = wcfg and wcfg.relative and wcfg.relative ~= ''
      local wbuf = vim.api.nvim_win_get_buf(w)
      if not wfloat and not vim.wo[w].winfixbuf and not store.is_term_buf(wbuf) then
        return w
      end
    end
  end

  return nil
end

---@param files string[]
---@param cmds string[]|nil
---@param origin_term_entry? MyTermEntry
---@param open_mode? 'edit'|'split'|'vsplit'|'tab'
local function handle_nonblocking(files, cmds, origin_term_entry, open_mode)
  local cur_win = vim.api.nvim_get_current_win()
  local cur_tab = vim.api.nvim_get_current_tabpage()
  local cur_cfg = vim.api.nvim_win_get_config(cur_win)
  local is_float = cur_cfg and cur_cfg.relative and cur_cfg.relative ~= ''

  if open_mode == 'tab' and files and #files > 0 then
    if is_float and origin_term_entry then
      window.hide_win(cur_win, origin_term_entry)
    end
    for idx, file in ipairs(files) do
      vim.cmd('tabedit ' .. vim.fn.fnameescape(file))
      if idx == 1 then
        run_cmds(cmds)
      end
    end
    return
  end

  local target = find_normal_win(cur_tab)
  if target then
    if is_float and origin_term_entry then
      window.hide_win(cur_win, origin_term_entry)
    end
    vim.api.nvim_set_current_win(target)
  else
    if is_float then
      if origin_term_entry then
        window.hide_win(cur_win, origin_term_entry)
      end
      ensure_non_floating_win()
    end
    local w0 = vim.api.nvim_get_current_win()
    local b0 = vim.api.nvim_win_get_buf(w0)
    if store.is_term_buf(b0) or vim.wo[w0].winfixbuf then
      if not files or #files == 0 then
        vim.cmd('topleft vnew')
      else
        vim.cmd('topleft vsplit')
      end
    end
  end

  if not files or #files == 0 then
    run_cmds(cmds)
    return
  end

  local multi_cmd = (open_mode == 'vsplit') and 'vsplit ' or 'split '
  for idx, file in ipairs(files) do
    local escaped = vim.fn.fnameescape(file)
    if idx == 1 then
      vim.cmd('edit ' .. escaped)
      run_cmds(cmds)
    else
      vim.cmd(multi_cmd .. escaped)
    end
  end
end

---@param req { chan_id?: integer, files?: string[], cmds?: string[], wait?: boolean, cwd?: string, open_mode?: 'edit'|'split'|'vsplit'|'tab' }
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
    handle_nonblocking(files, cmds, origin_term_entry, req.open_mode)
    return { wait = false, code = 0 }
  end

  local edit_kind = detect_edit_kind(files, origin_term_entry)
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
    edit_kind = edit_kind,
  }
  active_sessions[session] = true

  local function compute_cmdline_height()
    local win_h = vim.api.nvim_win_get_height(0)
    return math.min(6, math.max(3, math.floor(win_h / 2)))
  end

  local first_win = nil
  if #files == 0 then
    if edit_kind == 'cmdline' then
      local h = compute_cmdline_height()
      vim.cmd('noswapfile aboveleft ' .. h .. 'new')
    elseif edit_kind == 'prompt' then
      vim.cmd('noswapfile belowright 1new')
    else
      vim.cmd('vnew')
    end
    first_win = vim.api.nvim_get_current_win()
    attach_session_buf(vim.api.nvim_get_current_buf(), session, edit_kind)
    run_cmds(cmds)
  else
    for idx, file in ipairs(files) do
      local escaped = vim.fn.fnameescape(file)
      if idx == 1 then
        if edit_kind == 'cmdline' then
          local h = compute_cmdline_height()
          vim.cmd('noswapfile aboveleft ' .. h .. 'split ' .. escaped)
        elseif edit_kind == 'prompt' then
          vim.cmd('noswapfile belowright 1split ' .. escaped)
        else
          vim.cmd('vsplit ' .. escaped)
        end
        first_win = vim.api.nvim_get_current_win()
        attach_session_buf(vim.api.nvim_get_current_buf(), session, edit_kind)
        run_cmds(cmds)
      else
        vim.cmd('split ' .. escaped)
        attach_session_buf(vim.api.nvim_get_current_buf(), session, edit_kind)
      end
    end
  end

  if first_win and vim.api.nvim_win_is_valid(first_win) then
    if edit_kind == 'prompt' then
      vim.wo[first_win].wrap = true
      vim.wo[first_win].linebreak = true
      vim.wo[first_win].winfixheight = true
      resize_prompt_wins(vim.api.nvim_win_get_buf(first_win))
    end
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

  vim.api.nvim_create_autocmd('VimResized', {
    group = augroup,
    callback = function()
      for b, s in pairs(sessions_by_buf) do
        if s and s.edit_kind == 'prompt' and vim.api.nvim_buf_is_valid(b) then
          resize_prompt_wins(b)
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
          local b = vim.api.nvim_win_get_buf(win)
          local s = sessions_by_buf[b]
          if s and s.edit_kind == 'prompt' then
            local cur_w = vim.api.nvim_win_get_width(win)
            if cur_w ~= prompt_win_widths[win] then
              resize_prompt_win(win, b)
            end
          end
        end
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
