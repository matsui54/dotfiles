local addr = vim.env.NVIM
if not addr or addr == '' or vim.env.MY_TERM_NO_REMOTE == '1' then
  io.stderr:write('my.term.editor_client: parent $NVIM server not available\n')
  os.exit(1)
end

local cwd = vim.fn.getcwd()
local args = _G.arg or {}

---@param p string
---@return string
local function resolve_path(p)
  if p == '' then
    return p
  end
  if vim.startswith(p, '/') then
    return vim.fs.normalize(p)
  end
  return vim.fs.normalize(cwd .. '/' .. p)
end

local files = {}
local cmds = {}
local wait = true
local after_double_dash = false

local i = 1
while i <= #args do
  local a = args[i]
  if after_double_dash then
    files[#files + 1] = resolve_path(a)
  elseif a == '--' then
    after_double_dash = true
  elseif a == '--no-wait' then
    wait = false
  elseif a == '-c' then
    if i + 1 <= #args then
      i = i + 1
      cmds[#cmds + 1] = args[i]
    end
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
  elseif a == '-f' or a == '-n' or a == '--nofork' or a == '-R' then
    -- Ignore common EDITOR wrapper flags
  else
    files[#files + 1] = resolve_path(a)
  end
  i = i + 1
end

local ok_conn, ch = pcall(vim.fn.sockconnect, 'pipe', addr, { rpc = true })
if not ok_conn or type(ch) ~= 'number' or ch <= 0 then
  io.stderr:write('my.term.editor_client: failed to connect to parent Neovim at ' .. tostring(addr) .. '\n')
  os.exit(1)
end

local ok_info, api_info = pcall(vim.rpcrequest, ch, 'nvim_get_api_info')
if not ok_info or type(api_info) ~= 'table' or type(api_info[1]) ~= 'number' then
  pcall(vim.fn.chanclose, ch)
  io.stderr:write('my.term.editor_client: failed to query parent channel id\n')
  os.exit(1)
end

local my_id = api_info[1]
_G.__my_term_editor_exit = nil

local ok_req, resp = pcall(
  vim.rpcrequest,
  ch,
  'nvim_exec_lua',
  'return require("my.term.editor").handle_request(...)',
  { { chan_id = my_id, files = files, cmds = cmds, wait = wait, cwd = cwd } }
)

if not ok_req then
  pcall(vim.fn.chanclose, ch)
  io.stderr:write('my.term.editor_client: request failed: ' .. tostring(resp) .. '\n')
  os.exit(1)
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
    os.exit(1)
  end
end

local code = tonumber(_G.__my_term_editor_exit) or 0
pcall(vim.fn.chanclose, ch)
os.exit(code)
