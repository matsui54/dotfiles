local store = require('my.term.store')
local window = require('my.term.window')
local yank = require('my.term.yank')

local M = {}

local uv = vim.uv or vim.loop

---@param path string
---@return boolean
local function path_exists(path)
  if not path or path == '' then
    return false
  end
  local st = uv.fs_stat(path)
  return st ~= nil
end

---@param candidate string
---@param entry? MyTermEntry
---@return string|nil
local function resolve_candidate_path(candidate, entry)
  if not candidate or candidate == '' then
    return nil
  end

  local p = candidate
  if p == '~' then
    p = vim.fn.expand('~')
  elseif vim.startswith(p, '~/') then
    p = vim.fn.expand('~') .. p:sub(2)
  end

  if vim.startswith(p, '/') then
    local norm = vim.fs.normalize(p)
    return path_exists(norm) and norm or nil
  end

  local bases = {}
  local seen = {}
  local function add_base(dir)
    if type(dir) == 'string' and dir ~= '' then
      local n = vim.fs.normalize(dir)
      if not seen[n] then
        seen[n] = true
        bases[#bases + 1] = n
      end
    end
  end

  if entry and entry.cwd then
    add_base(entry.cwd)
  end
  add_base(vim.fn.getcwd())

  local git_base = entry and entry.cwd or vim.fn.getcwd()
  local ok_root, git_root = pcall(vim.fs.root, git_base, '.git')
  if ok_root and git_root then
    add_base(git_root)
  end

  for _, base in ipairs(bases) do
    local joined = vim.fs.normalize(base .. '/' .. p)
    if path_exists(joined) then
      return joined
    end
  end

  return nil
end

---@param raw string
---@return string path, integer|nil lnum, integer|nil col
local function parse_path_location(raw)
  local s = raw
  if vim.startswith(s, 'file://') then
    s = s:sub(8)
  end

  local p, l, c = s:match('^(.-):(%d+):(%d+):?$')
  if p then
    return p, tonumber(l), tonumber(c)
  end

  p, l = s:match('^(.-):(%d+):?$')
  if p then
    return p, tonumber(l), nil
  end

  p, l, c = s:match('^(.-)%((%d+),%s*(%d+)%)$')
  if p then
    return p, tonumber(l), tonumber(c)
  end

  p, l = s:match('^(.-)%((%d+)%)$')
  if p then
    return p, tonumber(l), nil
  end

  p, l = s:match('^(.-)#L(%d+)$')
  if p then
    return p, tonumber(l), nil
  end

  return s, nil, nil
end

---@param line string
---@param col0 integer
---@return string|nil
local function extract_token_at(line, col0)
  if line == '' then
    return nil
  end
  local len = #line
  local idx = math.max(1, math.min(col0 + 1, len))

  if line:sub(idx, idx):match('%s') then
    local next_nonws = line:find('%S', idx)
    if not next_nonws then
      return nil
    end
    idx = next_nonws
  end

  local s = idx
  while s > 1 and not line:sub(s - 1, s - 1):match('%s') do
    s = s - 1
  end
  local e = idx
  while e < len and not line:sub(e + 1, e + 1):match('%s') do
    e = e + 1
  end

  local token = line:sub(s, e)

  local stripped_leading_paren = false
  while token ~= '' do
    local first = token:sub(1, 1)
    if first == '"' or first == "'" or first == '`' or first == '<' or first == '[' then
      token = token:sub(2)
    elseif first == '(' then
      stripped_leading_paren = true
      token = token:sub(2)
    else
      break
    end
  end

  while token ~= '' do
    local last = token:sub(-1)
    if last == '"' or last == "'" or last == '`' or last == '>' or last == ']' or last == ',' or last == ';' or last == '.' then
      token = token:sub(1, -2)
    elseif last == ':' and not token:match(':%d+:$') then
      token = token:sub(1, -2)
    elseif last == ')' and (stripped_leading_paren or not token:find('(', 1, true)) then
      token = token:sub(1, -2)
    else
      break
    end
  end

  return token ~= '' and token or nil
end

---@param filepath string
---@param entry? MyTermEntry
---@return string|nil
local function try_resolve_variants(filepath, entry)
  local resolved = resolve_candidate_path(filepath, entry)
  if resolved then
    return resolved
  end
  -- Strip git diff a/ or b/ prefixes if needed
  if filepath:match('^[ab]/') then
    resolved = resolve_candidate_path(filepath:sub(3), entry)
    if resolved then
      return resolved
    end
  end
  return nil
end

---@param cur_win integer
---@param cur_tab integer
---@param entry? MyTermEntry
local function focus_or_create_target_win(cur_win, cur_tab, entry)
  local cfg = vim.api.nvim_win_get_config(cur_win)
  local is_float = cfg and cfg.relative and cfg.relative ~= ''

  local target = store.get_last_normal_win(cur_tab)
  if target and vim.api.nvim_win_is_valid(target) then
    if is_float and entry then
      window.hide_win(cur_win, entry)
    end
    vim.api.nvim_set_current_win(target)
    return
  end

  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(cur_tab)) do
    if vim.api.nvim_win_is_valid(w) then
      local wcfg = vim.api.nvim_win_get_config(w)
      local wfloat = wcfg and wcfg.relative and wcfg.relative ~= ''
      local wbuf = vim.api.nvim_win_get_buf(w)
      if not wfloat and not vim.wo[w].winfixbuf and not store.is_term_buf(wbuf) then
        if is_float and entry then
          window.hide_win(cur_win, entry)
        end
        vim.api.nvim_set_current_win(w)
        return
      end
    end
  end

  if is_float then
    if entry then
      window.hide_win(cur_win, entry)
    end
    local w0 = vim.api.nvim_get_current_win()
    if store.is_term_buf(vim.api.nvim_win_get_buf(w0)) or vim.wo[w0].winfixbuf then
      vim.cmd('topleft vsplit')
    end
  else
    vim.cmd('topleft vsplit')
  end
end

---@param buf integer
---@param entry? MyTermEntry
function M.goto_file(buf, entry)
  buf = buf or vim.api.nvim_get_current_buf()
  entry = entry or store.get_by_buf(buf)

  local cur_win = vim.api.nvim_get_current_win()
  local cur_tab = vim.api.nvim_get_current_tabpage()
  local cursor = vim.api.nvim_win_get_cursor(cur_win)
  local logical_line, logical_col0 = yank.get_logical_line(buf, cursor[1], cursor[2])

  local token = extract_token_at(logical_line, logical_col0)
  local raw_display = token or ''

  local resolved, lnum, col
  if token then
    local path_part, l, c = parse_path_location(token)
    resolved = try_resolve_variants(path_part, entry)
    lnum, col = l, c
  end

  if not resolved then
    local ok_cf, cf = pcall(vim.fn.expand, '<cfile>')
    if ok_cf and type(cf) == 'string' and cf ~= '' then
      if raw_display == '' then
        raw_display = cf
      end
      local path_part, l, c = parse_path_location(cf)
      resolved = try_resolve_variants(path_part, entry)
      if resolved then
        lnum, col = l, c
      end
    end
  end

  if not resolved then
    vim.notify('File not found: ' .. (raw_display ~= '' and raw_display or '(empty)'), vim.log.levels.WARN)
    return
  end

  focus_or_create_target_win(cur_win, cur_tab, entry)

  local ok_edit, err_edit = pcall(vim.cmd, 'edit ' .. vim.fn.fnameescape(resolved))
  if not ok_edit then
    vim.notify('Failed to open file: ' .. tostring(err_edit), vim.log.levels.ERROR)
    return
  end

  if lnum and lnum > 0 then
    local lc = vim.api.nvim_buf_line_count(0)
    local target_line = math.max(1, math.min(lnum, math.max(1, lc)))
    local line_str = vim.api.nvim_buf_get_lines(0, target_line - 1, target_line, false)[1] or ''
    local target_col = math.max(0, (col and col > 0) and (col - 1) or 0)
    target_col = math.min(target_col, #line_str)
    pcall(vim.api.nvim_win_set_cursor, 0, { target_line, target_col })
    vim.cmd('normal! zz')
  end
end

return M
