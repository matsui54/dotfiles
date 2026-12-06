local store = require('my.term.store')

local M = {}

local uv = vim.uv or vim.loop

local SHELL_NAMES = {
  sh = true,
  bash = true,
  zsh = true,
  fish = true,
  dash = true,
  ash = true,
  ksh = true,
  mksh = true,
  tcsh = true,
  csh = true,
  nu = true,
  elvish = true,
  pwsh = true,
  powershell = true,
}

---@param path string
---@return string|nil
local function read_trimmed_file(path)
  local f = io.open(path, 'r')
  if not f then
    return nil
  end
  local data = f:read('*a')
  f:close()
  if not data then
    return nil
  end
  return vim.trim(data)
end

---@param pid integer|nil
---@return string[]
local function get_child_processes(pid)
  if type(pid) ~= 'number' or pid <= 0 then
    return {}
  end

  local task_dir = '/proc/' .. tostring(pid) .. '/task'
  local handle = uv.fs_scandir(task_dir)
  if not handle then
    return {}
  end

  local procs = {}
  local seen = {}
  while true do
    local tid = uv.fs_scandir_next(handle)
    if not tid then
      break
    end
    local children = read_trimmed_file(task_dir .. '/' .. tid .. '/children')
    if children and children ~= '' then
      for cpid in children:gmatch('%d+') do
        if not seen[cpid] then
          seen[cpid] = true
          local comm = read_trimmed_file('/proc/' .. cpid .. '/comm')
          procs[#procs + 1] = (comm and comm ~= '') and comm or ('pid:' .. cpid)
        end
      end
    end
  end

  return procs
end

---@param cmd string|string[]|nil
---@return boolean
local function is_shell_cmd(cmd)
  local exe = type(cmd) == 'table' and cmd[1] or cmd
  if type(exe) ~= 'string' or exe == '' then
    return true
  end
  -- Shell command line like "zsh -i" -> take first token
  local first = exe:match('^%S+') or exe
  local base = vim.fn.fnamemodify(first, ':t'):lower()
  if SHELL_NAMES[base] then
    return true
  end
  local user_shell = vim.fn.fnamemodify(vim.o.shell or '', ':t'):lower()
  return user_shell ~= '' and base == user_shell
end

---@param job_id integer|nil
---@return boolean
local function is_job_running(job_id)
  if type(job_id) ~= 'number' or job_id <= 0 then
    return false
  end
  local ok, res = pcall(vim.fn.jobwait, { job_id }, 0)
  return ok and type(res) == 'table' and res[1] == -1
end

---@return { id?: integer, buf: integer, label: string, procs: string[], cwd?: string }[]
function M.list_busy()
  local busy = {}
  local seen_bufs = {}

  for _, entry in ipairs(store.list()) do
    seen_bufs[entry.buf] = true
    if entry.running and is_job_running(entry.job_id) then
      local ok_pid, pid = pcall(vim.fn.jobpid, entry.job_id)
      local procs = ok_pid and get_child_processes(pid) or {}
      local non_shell = entry.transient == true or entry.cmd_key ~= nil or not is_shell_cmd(entry.cmd)
      local osc_running = entry.current_prompt ~= nil
        and entry.current_prompt.c_id ~= nil
        and entry.current_prompt.d_id == nil

      if non_shell or #procs > 0 or osc_running then
        local detail = (#procs > 0 and table.concat(procs, ', '))
          or (osc_running and entry.current_prompt.cmd)
          or store.display_name(entry)
        busy[#busy + 1] = {
          id = entry.id,
          buf = entry.buf,
          label = string.format('#%d %s', entry.id, detail),
          procs = procs,
          cwd = entry.cwd,
        }
      end
    end
  end

  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if not seen_bufs[buf] and vim.api.nvim_buf_is_valid(buf) and vim.bo[buf].buftype == 'terminal' then
      local job_id = vim.b[buf].terminal_job_id
      if is_job_running(job_id) then
        local ok_pid, pid = pcall(vim.fn.jobpid, job_id)
        local procs = ok_pid and get_child_processes(pid) or {}
        if #procs > 0 then
          busy[#busy + 1] = {
            buf = buf,
            label = string.format('buf#%d %s', buf, table.concat(procs, ', ')),
            procs = procs,
          }
        end
      end
    end
  end

  return busy
end

local guard_buf = nil ---@type integer|nil
local guard_pending = false

---@return integer
local function ensure_guard_buf()
  if guard_buf and vim.api.nvim_buf_is_valid(guard_buf) then
    return guard_buf
  end
  -- Keep the guard buffer strictly unnamed so :wqa / :xa refuses with E141
  -- instead of writing a file to disk.
  local b = vim.api.nvim_create_buf(false, false)
  vim.bo[b].buftype = ''
  vim.bo[b].bufhidden = 'hide'
  vim.bo[b].swapfile = false
  guard_buf = b
  return b
end

---@param busy table[]
---@return string
local function format_busy_warning(busy)
  local parts = {}
  for _, item in ipairs(busy) do
    local cwd = item.cwd and vim.fn.fnamemodify(item.cwd, ':~') or ''
    if cwd ~= '' then
      parts[#parts + 1] = string.format('  - %s (%s)', item.label, cwd)
    else
      parts[#parts + 1] = string.format('  - %s', item.label)
    end
  end
  return 'Running terminal job(s) active (use :qa! to force quit):\n' .. table.concat(parts, '\n')
end

function M.on_quit_pre()
  local busy = M.list_busy()
  if #busy == 0 then
    return
  end

  local origin_buf = vim.api.nvim_get_current_buf()
  local g = ensure_guard_buf()
  vim.bo[g].modified = true

  if guard_pending then
    return
  end
  guard_pending = true

  vim.schedule(function()
    guard_pending = false
    local jumped = false
    if vim.api.nvim_buf_is_valid(g) then
      vim.bo[g].modified = false
      for _, w in ipairs(vim.api.nvim_list_wins()) do
        if vim.api.nvim_win_get_buf(w) == g then
          jumped = true
          if vim.api.nvim_buf_is_valid(origin_buf) then
            pcall(vim.api.nvim_win_set_buf, w, origin_buf)
          end
        end
      end
      pcall(vim.api.nvim_buf_delete, g, { force = true })
    end
    if guard_buf == g then
      guard_buf = nil
    end

    local errmsg = vim.v.errmsg
    local blocked_by_guard = jumped
      or (type(errmsg) == 'string' and (
        errmsg:find('buffer ' .. tostring(g), 1, true) ~= nil
        or errmsg:find('E948', 1, true) ~= nil
      ))
    if blocked_by_guard then
      vim.notify(format_busy_warning(busy), vim.log.levels.WARN)
    end
  end)
end

return M
