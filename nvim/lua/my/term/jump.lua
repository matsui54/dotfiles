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

---@param s string
---@return string
local function url_decode(s)
  return (s:gsub('%%(%x%x)', function(hex)
    return string.char(tonumber(hex, 16))
  end))
end

---@param raw string
---@return string path, integer|nil lnum, integer|nil col
local function parse_path_location(raw)
  local s = raw
  if vim.startswith(s, 'file://') then
    s = url_decode(s:sub(8))
  end

  local p, l, c = s:match('^(.-):(%d+):(%d+):?$')
  if p then
    return p, tonumber(l), tonumber(c)
  end

  p, l = s:match('^(.-):[Ll]?(%d+)%-[Ll]?%d+:?$')
  if p then
    return p, tonumber(l), nil
  end

  p, l = s:match('^(.-):[Ll](%d+):?$')
  if p then
    return p, tonumber(l), nil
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

  p, l, c = s:match('^(.-)#[Ll](%d+)[Cc](%d+)$')
  if p then
    return p, tonumber(l), tonumber(c)
  end

  p, l = s:match('^(.-)#[Ll](%d+)%-[Ll]?%d+$')
  if p then
    return p, tonumber(l), nil
  end

  p, l = s:match('^(.-)#[Ll](%d+)$')
  if p then
    return p, tonumber(l), nil
  end

  return s, nil, nil
end

---@param token string
---@return string|nil
local function strip_token_wrappers(token)
  -- Markdown link: [label](target) or tail fragment ...](target)
  local md_target = token:match('%]%(([^%)%s]+)%)')
  if md_target and md_target ~= '' then
    token = md_target
  end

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

---@param line string
---@param col0 integer
---@return string|nil token, integer|nil start_idx, integer|nil end_idx
local function extract_token_at(line, col0)
  if line == '' then
    return nil, nil, nil
  end
  local len = #line
  local idx = math.max(1, math.min(col0 + 1, len))

  if line:sub(idx, idx):match('%s') then
    local next_nonws = line:find('%S', idx)
    if not next_nonws then
      return nil, nil, nil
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

  local token = strip_token_wrappers(line:sub(s, e))
  return token, s, e
end

---@param byte integer
---@return boolean
local function is_ascii_token_byte(byte)
  return byte > 0x20 and byte < 0x7f
end

---@param line string
---@param col0 integer
---@return string|nil token, integer|nil start_idx, integer|nil end_idx
local function extract_ascii_token_at(line, col0)
  if line == '' then
    return nil, nil, nil
  end
  local len = #line
  local idx = math.max(1, math.min(col0 + 1, len))

  if not is_ascii_token_byte(line:byte(idx)) then
    local found = nil
    for i = idx, len do
      if is_ascii_token_byte(line:byte(i)) then
        found = i
        break
      end
    end
    if not found then
      return nil, nil, nil
    end
    idx = found
  end

  local s = idx
  while s > 1 and is_ascii_token_byte(line:byte(s - 1)) do
    s = s - 1
  end
  local e = idx
  while e < len and is_ascii_token_byte(line:byte(e + 1)) do
    e = e + 1
  end

  local token = strip_token_wrappers(line:sub(s, e))
  return token, s, e
end

---@param line string
---@param after_idx integer|nil
---@return integer|nil
local function extract_trailing_lnum(line, after_idx)
  if not after_idx or after_idx >= #line then
    return nil
  end
  local rest = line:sub(after_idx + 1)
  local l = rest:match('^%s+[Ll](%d+)%-[Ll]?%d+%f[^%w_]')
    or rest:match('^%s+[Ll](%d+)%f[^%w_]')
    or rest:match('^%s+%([Ll](%d+)%-[Ll]?%d+%)')
    or rest:match('^%s+%([Ll](%d+)%)')
  return l and tonumber(l) or nil
end

---@param token string|nil
---@return integer|nil
local function parse_standalone_line_ref(token)
  if not token or token == '' then
    return nil
  end
  local l = token:match('^[Ll](%d+)%-[Ll]?%d+$') or token:match('^[Ll](%d+)$')
  return l and tonumber(l) or nil
end

---@param line string
---@param before_idx integer|nil
---@return string|nil
local function extract_prev_token(line, before_idx)
  if not before_idx or before_idx <= 1 then
    return nil
  end
  local e = before_idx - 1
  while e >= 1 and line:sub(e, e):match('%s') do
    e = e - 1
  end
  if e < 1 then
    return nil
  end
  local s = e
  while s > 1 and not line:sub(s - 1, s - 1):match('%s') do
    s = s - 1
  end
  local tok = strip_token_wrappers(line:sub(s, e))
  if tok then
    return tok
  end
  return nil
end

---@param line string
---@param before_idx integer|nil
---@return string|nil
local function extract_prev_ascii_token(line, before_idx)
  if not before_idx or before_idx <= 1 then
    return nil
  end
  local e = before_idx - 1
  while e >= 1 and not is_ascii_token_byte(line:byte(e)) do
    e = e - 1
  end
  if e < 1 then
    return nil
  end
  local s = e
  while s > 1 and is_ascii_token_byte(line:byte(s - 1)) do
    s = s - 1
  end
  return strip_token_wrappers(line:sub(s, e))
end

---@param filepath string
---@param entry? MyTermEntry
---@return string|nil
local function try_resolve_variants(filepath, entry)
  local resolved = resolve_candidate_path(filepath, entry)
  if resolved then
    return resolved
  end
  -- Strip leading @ mention prefix (e.g., @path/to/file.lua)
  if vim.startswith(filepath, '@') and #filepath > 1 then
    resolved = resolve_candidate_path(filepath:sub(2), entry)
    if resolved then
      return resolved
    end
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

local BOX_CHARS = { '│', '╭', '╮', '╰', '╯', '─', '┌', '┐', '└', '┘', '├', '┤' }

local DIFF_HEADER_VERBS = {
  'writing to',
  'replacing in',
  'edited',
  'editing',
  'edit',
  'updated',
  'updating',
  'update',
  'created',
  'creating',
  'create',
  'written',
  'writing',
  'write',
  'modified',
  'modifying',
  'modify',
  'replaced',
  'replacing',
  'replace',
  'patched',
  'patching',
  'patch',
  'deleted',
  'deleting',
  'added',
  'file:',
}

---@param line string
---@return string
local function strip_box_chars(line)
  local s = line
  for _, ch in ipairs(BOX_CHARS) do
    s = s:gsub(ch, ' ')
  end
  return s
end

---@param line string
---@return string
local function strip_box_edges(line)
  local s = line:gsub('^%s*│', ''):gsub('│%s*$', '')
  s = s:gsub('│', '|')
  return s
end

---@param line string
---@return integer|nil
local function parse_numbered_diff_line(line)
  if not line or line == '' then
    return nil
  end
  local s = strip_box_edges(line)

  -- Two-column line numbers (old_lnum new_lnum): prefer new_lnum
  local _, new_num = s:match('^%s*(%d+)%s+(%d+)%s*|%s*')
  if new_num then
    return tonumber(new_num)
  end
  _, new_num = s:match('^%s*(%d+)%s+(%d+)%s+[%+%-]')
  if new_num then
    return tonumber(new_num)
  end
  _, new_num = s:match('^%s*(%d+)%s+(%d+)%s%s+')
  if new_num then
    return tonumber(new_num)
  end
  _, new_num = s:match('^%s*(%d+)%s+(%d+)%s*$')
  if new_num then
    return tonumber(new_num)
  end

  -- Pipe/vertical-bar separated single line number (e.g. "  10 | +code" or "  10 │ -code")
  local num = s:match('^%s*(%d+)%s*|%s*[%+%- ]')
  if num then
    return tonumber(num)
  end
  num = s:match('^%s*(%d+)%s*|%s*$')
  if num then
    return tonumber(num)
  end

  -- Single line number (Claude Code / Codex / Gemini Ink boxes)
  num = s:match('^%s*(%d+)%s+[%+%-]')
  if num then
    return tonumber(num)
  end
  num = s:match('^%s*(%d+)%s%s+')
  if num then
    return tonumber(num)
  end
  num = s:match('^%s*(%d+)%s*$')
  if num then
    return tonumber(num)
  end

  return nil
end

---@param line string
---@return string[]
local function extract_diff_header_candidates(line)
  local candidates = {}
  local seen = {}
  local function add(c)
    if type(c) ~= 'string' or c == '' then
      return
    end
    local cleaned = strip_token_wrappers(vim.trim(c))
    if cleaned and cleaned ~= '' and not seen[cleaned] then
      seen[cleaned] = true
      candidates[#candidates + 1] = cleaned
    end
  end

  -- Unified diff headers
  local plus_path = line:match('^%+%+%+%s+([^\t]+)')
  if plus_path and vim.trim(plus_path) ~= '/dev/null' then
    add(plus_path)
  end
  local git_b = line:match('^diff %-%-git %S+ (%S+)')
  if git_b then
    add(git_b)
  end

  -- Claude Code: "⏺ Update(path/to/file)" / "● Create(path/to/file)"
  if line:find('⏺', 1, true) or line:find('●', 1, true) then
    for inside in line:gmatch('[%w_%-]+%(([^%(%)]+)%)') do
      add(inside)
    end
  end

  -- Codex CLI: "• Edited path (+3 -1)" / "  └ path (+3 -1)"
  local codex_single = line:match('•%s+%w+%s+(.-)%s+%(%+%d')
  if codex_single and not codex_single:match('^%d+%s+files?$') then
    add(codex_single)
  end
  local codex_sub = line:match('└%s+(.-)%s+%(%+%d')
  if codex_sub then
    add(codex_sub)
  end

  -- Box-bordered or generic AI CLI headers (Gemini / agy / etc.)
  local stripped = strip_box_chars(line)

  -- Tool call style: edit_file(path), WriteFile(path), etc.
  for inside in stripped:gmatch('[%w_%-]+%(([^%(%)%s]+)%)') do
    add(inside)
  end

  -- Verb + path style: "Writing to path", "Replacing in path", "Edited path", "File: path"
  local lower = stripped:lower()
  for _, verb in ipairs(DIFF_HEADER_VERBS) do
    local search_pos = 1
    while true do
      local vs, ve = lower:find(verb, search_pos, true)
      if not vs then
        break
      end
      local prev_ok = (vs == 1) or (not lower:sub(vs - 1, vs - 1):match('[%w_]'))
      local next_ch = lower:sub(ve + 1, ve + 1)
      local next_ok = (next_ch == '' or next_ch:match('%s'))
      if prev_ok and next_ok then
        local rest = stripped:sub(ve + 1)
        local tok = rest:match('^%s+(%S+)')
        if tok then
          add(tok)
        end
      end
      search_pos = ve + 1
    end
  end

  return candidates
end

---@param lines string[]
---@param entry? MyTermEntry
---@return string|nil resolved, integer|nil lnum
local function parse_unified_diff(lines, entry)
  local n = #lines
  if n == 0 then
    return nil, nil
  end

  local cur_line = lines[n]
  local hunk_idx = nil
  local new_start = nil

  local _, ns = cur_line:match('^@@%s+%-(%d+),?%d*%s+%+(%d+),?%d*%s+@@')
  if ns then
    hunk_idx = n
    new_start = tonumber(ns)
  else
    local ch = cur_line:sub(1, 1)
    if ch ~= '+' and ch ~= '-' and ch ~= ' ' then
      return nil, nil
    end
    if vim.startswith(cur_line, '+++ ') or vim.startswith(cur_line, '--- ') then
      return nil, nil
    end

    for i = n - 1, 1, -1 do
      local l = lines[i]
      local _, h_ns = l:match('^@@%s+%-(%d+),?%d*%s+%+(%d+),?%d*%s+@@')
      if h_ns then
        hunk_idx = i
        new_start = tonumber(h_ns)
        break
      end
      if vim.startswith(l, 'diff --git ') or vim.startswith(l, '+++ ') or vim.startswith(l, '--- ') then
        return nil, nil
      end
      local c = l:sub(1, 1)
      if l ~= '' and c ~= '+' and c ~= '-' and c ~= ' ' and c ~= '\\' then
        return nil, nil
      end
    end
  end

  if not hunk_idx or not new_start then
    return nil, nil
  end

  local target_lnum = new_start
  if hunk_idx < n then
    local cur_new = new_start
    for i = hunk_idx + 1, n do
      local l = lines[i]
      local c = l:sub(1, 1)
      if i == n then
        target_lnum = cur_new
        break
      end
      if c == ' ' or c == '+' or l == '' then
        cur_new = cur_new + 1
      end
    end
  end

  local minus_fallback = nil
  for i = hunk_idx - 1, 1, -1 do
    local l = lines[i]
    local plus_p = l:match('^%+%+%+%s+([^\t]+)')
    if plus_p then
      plus_p = vim.trim(plus_p)
      if plus_p ~= '/dev/null' then
        local res = try_resolve_variants(plus_p, entry)
        if res then
          return res, target_lnum
        end
      end
    end
    local minus_p = l:match('^%-%-%-%s+([^\t]+)')
    if minus_p then
      minus_p = vim.trim(minus_p)
      if minus_p ~= '/dev/null' and not minus_fallback then
        minus_fallback = minus_p
      end
    end
    local git_a, git_b = l:match('^diff %-%-git (%S+) (%S+)')
    if git_b then
      local res = try_resolve_variants(git_b, entry)
        or (minus_fallback and try_resolve_variants(minus_fallback, entry))
        or try_resolve_variants(git_a, entry)
      if res then
        return res, target_lnum
      end
      break
    end
  end

  if minus_fallback then
    local res = try_resolve_variants(minus_fallback, entry)
    if res then
      return res, target_lnum
    end
  end

  return nil, nil
end

---@param lines string[]
---@param entry? MyTermEntry
---@return string|nil resolved, integer|nil lnum
local function parse_numbered_diff(lines, entry)
  local n = #lines
  if n == 0 then
    return nil, nil
  end

  local lnum = parse_numbered_diff_line(lines[n])
  if not lnum or lnum <= 0 then
    return nil, nil
  end

  for i = n - 1, 1, -1 do
    local candidates = extract_diff_header_candidates(lines[i])
    for _, cand in ipairs(candidates) do
      local path_part = parse_path_location(cand)
      local res = try_resolve_variants(path_part, entry)
      if res then
        return res, lnum
      end
    end
  end

  return nil, nil
end

---@param buf integer
---@param row1 integer
---@param logical_line string
---@param entry? MyTermEntry
---@return string|nil resolved, integer|nil lnum
local function resolve_diff_location(buf, row1, logical_line, entry)
  local max_search = 500
  local start0 = math.max(0, row1 - max_search - 1)
  local lines = vim.api.nvim_buf_get_lines(buf, start0, row1, false)
  if #lines == 0 then
    return nil, nil
  end
  if type(logical_line) == 'string' and logical_line ~= '' then
    lines[#lines] = logical_line
  end

  local res, lnum = parse_unified_diff(lines, entry)
  if res then
    return res, lnum
  end

  return parse_numbered_diff(lines, entry)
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
  local logical_line, logical_col0, logical_start_row1 = yank.get_logical_line(buf, cursor[1], cursor[2])

  local token, tok_s, tok_e = extract_token_at(logical_line, logical_col0)
  local raw_display = token or ''

  local resolved, lnum, col
  local function resolve_token(tok, s_idx, e_idx)
    if not tok then
      return nil, nil, nil
    end
    local standalone_l = parse_standalone_line_ref(tok)
    if standalone_l then
      for _, prev in ipairs({ extract_prev_token(logical_line, s_idx), extract_prev_ascii_token(logical_line, s_idx) }) do
        if prev then
          local prev_path = parse_path_location(prev)
          local prev_res = try_resolve_variants(prev_path, entry)
          if prev_res then
            return prev_res, standalone_l, nil
          end
        end
      end
    end
    local path_part, l, c = parse_path_location(tok)
    local res = try_resolve_variants(path_part, entry)
    if res then
      if not l then
        l = extract_trailing_lnum(logical_line, e_idx)
      end
      return res, l, c
    end
    return nil, nil, nil
  end

  resolved, lnum, col = resolve_token(token, tok_s, tok_e)

  if not resolved then
    local ascii_tok, a_s, a_e = extract_ascii_token_at(logical_line, logical_col0)
    if ascii_tok and ascii_tok ~= token then
      resolved, lnum, col = resolve_token(ascii_tok, a_s, a_e)
      if resolved and raw_display == '' then
        raw_display = ascii_tok
      end
    end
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
    local diff_res, diff_lnum = resolve_diff_location(buf, logical_start_row1 or cursor[1], logical_line, entry)
    if diff_res then
      resolved = diff_res
      lnum = diff_lnum
      col = nil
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
