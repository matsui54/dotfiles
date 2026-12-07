local M = {}

local GIT_EDITOR_FILES = {
  COMMIT_EDITMSG = true,
  MERGE_MSG = true,
  TAG_EDITMSG = true,
  SQUASH_MSG = true,
  NOTES_EDITMSG = true,
  ['git-rebase-todo'] = true,
  ['addp-hunk-edit.diff'] = true,
}

---@param p string
---@param cwd string
---@return string
local function resolve_path(p, cwd)
  if p == '' then
    return p
  end
  if vim.startswith(p, '/') then
    return vim.fs.normalize(p)
  end
  return vim.fs.normalize(cwd .. '/' .. p)
end

---@param files string[]
---@return boolean
local function should_wait_for_files(files)
  for _, f in ipairs(files or {}) do
    local p = vim.fs.normalize(f)
    local base = vim.fn.fnamemodify(p, ':t')
    if GIT_EDITOR_FILES[base] or p:find('/%.git/', 1, false) then
      return true
    end
    if p:match('/zsh[^/]+%.zsh$') or p:match('^zsh[^/]+%.zsh$') then
      return true
    end
  end
  return false
end

---@param argv string[]
---@param cwd? string
---@return table|nil parsed
function M._parse_argv(argv, cwd)
  cwd = cwd or vim.fn.getcwd()
  local files = {}
  local cmds = {}
  local open_mode = nil
  local after_double_dash = false

  local i = 2
  while i <= #argv do
    local a = argv[i]
    if after_double_dash then
      files[#files + 1] = resolve_path(a, cwd)
    elseif a == '--' then
      after_double_dash = true
    elseif a == '--embed' or a == '-f' or a == '-n' or a == '--nofork' then
      -- Ignore wrapper/embedded-UI flags
    elseif a == '--headless' or a == '-' then
      return nil
    elseif a == '-c' then
      if i + 1 > #argv then
        return nil
      end
      i = i + 1
      cmds[#cmds + 1] = argv[i]
    elseif a:sub(1, 2) == '-c' and #a > 2 then
      cmds[#cmds + 1] = a:sub(3)
    elseif a:sub(1, 1) == '+' then
      if a == '+' then
        cmds[#cmds + 1] = '$'
      else
        local lnum = a:match('^%+(%d+)$')
        if lnum then
          cmds[#cmds + 1] = lnum
        else
          cmds[#cmds + 1] = a:sub(2)
        end
      end
    elseif a:match('^%-O%d*$') then
      open_mode = 'vsplit'
    elseif a:match('^%-o%d*$') then
      open_mode = 'split'
    elseif a:match('^%-p%d*$') then
      open_mode = 'tab'
    elseif a == '-R' then
      cmds[#cmds + 1] = 'setlocal readonly'
    elseif a:sub(1, 1) == '-' then
      -- Bail out on specialized startup flags (-d, -u, --cmd, --listen, -S, etc.)
      return nil
    else
      files[#files + 1] = resolve_path(a, cwd)
    end
    i = i + 1
  end

  if #files == 0 and #cmds > 0 then
    return nil
  end

  return {
    files = files,
    cmds = cmds,
    open_mode = open_mode,
  }
end

---@return boolean
function M.try_open_in_parent()
  local addr = vim.env.NVIM
  if type(addr) ~= 'string' or addr == '' or addr == vim.v.servername or vim.env.MY_TERM_NO_REMOTE == '1' then
    return false
  end

  if vim.fn.has('ttyin') ~= 1 or vim.fn.has('ttyout') ~= 1 or #vim.api.nvim_list_uis() == 0 then
    return false
  end

  local cwd = vim.fn.getcwd()
  local parsed = M._parse_argv(vim.v.argv or {}, cwd)
  if not parsed then
    return false
  end

  local wait = (vim.env.MY_TERM_WAIT == '1') or should_wait_for_files(parsed.files)

  local ok_conn, ch = pcall(vim.fn.sockconnect, 'pipe', addr, { rpc = true })
  if not ok_conn or type(ch) ~= 'number' or ch <= 0 then
    return false
  end

  local my_id = 0
  if wait then
    local ok_info, api_info = pcall(vim.rpcrequest, ch, 'nvim_get_api_info')
    if not ok_info or type(api_info) ~= 'table' or type(api_info[1]) ~= 'number' then
      pcall(vim.fn.chanclose, ch)
      return false
    end
    my_id = api_info[1]
  end

  _G.__my_term_editor_exit = nil
  local ok_req, resp = pcall(
    vim.rpcrequest,
    ch,
    'nvim_exec_lua',
    'return require("my.term.editor").handle_request(...)',
    {
      {
        chan_id = my_id,
        files = parsed.files,
        cmds = parsed.cmds,
        wait = wait,
        cwd = cwd,
        open_mode = parsed.open_mode,
      },
    }
  )

  if not ok_req then
    pcall(vim.fn.chanclose, ch)
    return false
  end

  if not wait or (type(resp) == 'table' and resp.wait == false) then
    pcall(vim.fn.chanclose, ch)
    local code = (type(resp) == 'table' and tonumber(resp.code)) or 0
    os.exit(code)
  end

  while _G.__my_term_editor_exit == nil do
    local disconnected = false
    vim.wait(60000, function()
      if _G.__my_term_editor_exit ~= nil then
        return true
      end
      local info = vim.api.nvim_get_chan_info(ch)
      if not info or vim.tbl_isempty(info) then
        disconnected = true
        return true
      end
      return false
    end, 50)
    if disconnected then
      pcall(vim.fn.chanclose, ch)
      os.exit(1)
    end
  end

  local code = tonumber(_G.__my_term_editor_exit) or 0
  pcall(vim.fn.chanclose, ch)
  os.exit(code)
end

return M
