local M = {}

local uv = vim.uv or vim.loop

local function get_finder_dir()
  local source = debug.getinfo(1, 'S').source
  if source:sub(1, 1) == '@' then
    source = source:sub(2)
  end
  return vim.fn.fnamemodify(source, ':p:h')
end

local FINDER_DIR = get_finder_dir()
local RUST_DIR = FINDER_DIR .. '/rust'

local function shared_ext()
  local sys = uv.os_uname().sysname
  if sys == 'Darwin' then
    return 'dylib'
  elseif sys:match('Windows') then
    return 'dll'
  end
  return 'so'
end

local NATIVE_EXT = shared_ext()
local NATIVE_PATH = FINDER_DIR .. '/native.' .. NATIVE_EXT
local TARGET_PATH = RUST_DIR .. '/target/release/libmy_finder_native.' .. NATIVE_EXT

local native = nil
local load_attempted = false
local load_error = nil
local initialized = false
local TRACK_COOLDOWN_SEC = 30
local MAX_FALLBACK_HISTORY = 50
local MAX_FALLBACK_BLINES_SESSIONS = 8
local last_tracked_at = {}
local fallback_history = {}
local fallback_blines = {
  next_id = 0,
  use_clock = 0,
  sessions = {},
}

---@return table|nil, string|nil
local function load_native()
  if native then
    return native, nil
  end
  if load_attempted then
    return nil, load_error
  end
  load_attempted = true

  local candidates = { NATIVE_PATH, TARGET_PATH }
  local last_err = 'native shared library not found'
  for _, path in ipairs(candidates) do
    if uv.fs_stat(path) then
      local fn, err = package.loadlib(path, 'luaopen_my_finder_native')
      if fn then
        local ok, mod = pcall(fn)
        if ok and type(mod) == 'table' then
          native = mod
          load_error = nil
          return native, nil
        else
          last_err = tostring(mod)
        end
      else
        last_err = tostring(err)
      end
    end
  end

  load_error = last_err
  return nil, load_error
end

---@return string|nil
local function resolve_rustup_toolchain()
  if vim.fn.executable('rustup') ~= 1 then
    return nil
  end
  local out = vim.fn.systemlist({ 'rustup', 'default' })
  if vim.v.shell_error == 0 and out[1] then
    return out[1]:match('^(%S+)')
  end
  return nil
end

---@param opts? { sync?: boolean, on_done?: fun(ok: boolean, msg: string) }
---@return boolean
function M.build(opts)
  opts = opts or {}
  local env = nil
  local toolchain = resolve_rustup_toolchain()
  if toolchain then
    env = { RUSTUP_TOOLCHAIN = toolchain }
  end

  local cmd = { 'cargo', 'build', '--release', '--locked' }

  local function finalize(res)
    if res.code ~= 0 then
      local msg = 'my.finder cargo build failed:\n' .. (res.stderr or '')
      if opts.on_done then
        opts.on_done(false, msg)
      else
        vim.notify(msg, vim.log.levels.ERROR)
      end
      return false
    end

    local ok_copy, copy_err = uv.fs_copyfile(TARGET_PATH, NATIVE_PATH)
    if not ok_copy then
      local msg = 'my.finder failed to copy native lib: ' .. tostring(copy_err)
      if opts.on_done then
        opts.on_done(false, msg)
      else
        vim.notify(msg, vim.log.levels.ERROR)
      end
      return false
    end

    native = nil
    load_attempted = false
    load_error = nil
    initialized = false

    local msg = 'my.finder native core built successfully'
    if opts.on_done then
      opts.on_done(true, msg)
    else
      vim.notify(msg, vim.log.levels.INFO)
    end
    return true
  end

  if opts.sync then
    local res = vim.system(cmd, { cwd = RUST_DIR, env = env }):wait()
    return finalize(res)
  end

  vim.notify('my.finder: building Rust core...', vim.log.levels.INFO)
  vim.system(cmd, { cwd = RUST_DIR, env = env }, function(res)
    vim.schedule(function()
      finalize(res)
    end)
  end)
  return true
end

---@return boolean
function M.is_available()
  local mod = load_native()
  return mod ~= nil
end

---@return string|nil
function M.last_error()
  return load_error
end

---@param opts? { state_dir?: string, base_path?: string }
---@return boolean
function M.init(opts)
  opts = opts or {}
  local mod, err = load_native()
  if not mod then
    if not opts.quiet then
      vim.notify('my.finder: native core unavailable (' .. tostring(err) .. '). Run :MyFinderBuild', vim.log.levels.WARN)
    end
    return false
  end

  if initialized and not opts.force then
    if opts.base_path and opts.base_path ~= '' then
      pcall(mod.ensure_dir, opts.base_path)
    end
    return true
  end

  local state_dir = opts.state_dir or vim.fs.joinpath(vim.fn.stdpath('state'), 'my_finder')
  local base_path = opts.base_path or vim.fn.getcwd()
  local ok, call_err = pcall(mod.init, {
    state_dir = state_dir,
    base_path = base_path,
  })
  if not ok then
    -- Home dir or root dir may intentionally decline scanning; still initialize LMDB without base_path
    local ok2 = pcall(mod.init, { state_dir = state_dir })
    initialized = ok2
    if not ok2 and not opts.quiet then
      vim.notify('my.finder init failed: ' .. tostring(call_err), vim.log.levels.WARN)
    end
    return ok2
  end

  initialized = true
  return true
end

---@param dir string
---@return string|nil, string|nil
function M.ensure_dir(dir)
  if not M.init({ quiet = true }) then
    return nil, load_error or 'native core not loaded'
  end
  local mod = load_native()
  if not mod then
    return nil, load_error
  end
  local ok, res = pcall(mod.ensure_dir, dir)
  if not ok then
    return nil, tostring(res)
  end
  return res, nil
end

---@param dir string
---@return { scanning: boolean, total_files: integer }
function M.scan_status(dir)
  local mod = load_native()
  if not mod then
    return { scanning = false, total_files = 0 }
  end
  local ok, res = pcall(mod.scan_status, dir)
  if not ok or type(res) ~= 'table' then
    return { scanning = false, total_files = 0 }
  end
  return res
end

---@param dir string
---@param query string
---@param opts? { limit?: integer, current_file?: string }
---@return table|nil, string|nil
function M.search_files(dir, query, opts)
  if not M.init({ quiet = true }) then
    return nil, load_error or 'native core not loaded'
  end
  local mod = load_native()
  if not mod then
    return nil, load_error
  end
  local ok, res = pcall(mod.search_files, dir, query or '', opts or {})
  if not ok then
    return nil, tostring(res)
  end
  return res, nil
end

---@param dir string
---@param query string
---@param opts? { limit?: integer, current_file?: string }
---@return table|nil, string|nil
function M.search_dirs(dir, query, opts)
  if not M.init({ quiet = true }) then
    return nil, load_error or 'native core not loaded'
  end
  local mod = load_native()
  if not mod or type(mod.search_dirs) ~= 'function' then
    return nil, load_error or 'search_dirs unavailable in native core'
  end
  local ok, res = pcall(mod.search_dirs, dir, query or '', opts or {})
  if not ok then
    return nil, tostring(res)
  end
  return res, nil
end

---@param dir string
---@param query string
---@param opts? { limit?: integer, max_matches_per_file?: integer, mode?: 'plain'|'regex'|'fuzzy', time_budget_ms?: integer }
---@return table|nil, string|nil
function M.live_grep(dir, query, opts)
  if not M.init({ quiet = true }) then
    return nil, load_error or 'native core not loaded'
  end
  local mod = load_native()
  if not mod then
    return nil, load_error
  end
  local ok, res = pcall(mod.live_grep, dir, query or '', opts or {})
  if not ok then
    return nil, tostring(res)
  end
  return res, nil
end

---@param path string
---@param opts? { force?: boolean }
function M.track_access(path, opts)
  if not path or path == '' then
    return
  end
  local mod = load_native()
  if not mod or not initialized then
    return
  end
  local norm = vim.fs.normalize(path)
  local now = os.time()
  if (not opts or not opts.force) and (now - (last_tracked_at[norm] or 0)) < TRACK_COOLDOWN_SEC then
    return
  end
  last_tracked_at[norm] = now
  pcall(mod.track_access, path)
end

---@param kind string
---@param scope string|nil
---@return string
local function normalize_history_scope(kind, scope)
  local s = scope or ''
  if (kind == 'files' or kind == 'grep' or kind == 'dirs' or kind == 'dirs_in_dir') and s ~= '' then
    return vim.fs.normalize(s)
  end
  return s
end

---@param kind string
---@param scope string
---@param query string
local function push_fallback_history(kind, scope, query)
  if not kind or kind == '' or not scope or scope == '' or not query or vim.trim(query) == '' then
    return
  end
  local key = kind .. '\0' .. scope
  local list = fallback_history[key]
  if not list then
    list = {}
    fallback_history[key] = list
  end
  for i = #list, 1, -1 do
    if list[i] == query then
      table.remove(list, i)
    end
  end
  table.insert(list, 1, query)
  while #list > MAX_FALLBACK_HISTORY do
    table.remove(list)
  end
end

---@param dir string
---@param query string
---@param path string
function M.track_query(dir, query, path)
  if not dir or dir == '' or not query or vim.trim(query) == '' or not path or path == '' then
    return
  end
  local norm_dir = normalize_history_scope('files', dir)
  push_fallback_history('files', norm_dir, query)
  if not M.init({ quiet = true }) then
    return
  end
  local mod = load_native()
  if mod then
    pcall(mod.track_query, dir, query, path)
  end
end

---@param kind string
---@param scope string
---@param query string
function M.track_query_history(kind, scope, query)
  if not kind or kind == '' or not scope or scope == '' or not query or vim.trim(query) == '' then
    return
  end
  local norm_scope = normalize_history_scope(kind, scope)
  push_fallback_history(kind, norm_scope, query)
  if not M.init({ quiet = true }) then
    return
  end
  local mod = load_native()
  if mod and type(mod.track_query_history) == 'function' then
    pcall(mod.track_query_history, kind, norm_scope, query)
  end
end

---@param kind string
---@param scope string
---@param opts? { limit?: integer }
---@return string[]
function M.get_query_history(kind, scope, opts)
  opts = opts or {}
  local limit = math.max(1, opts.limit or MAX_FALLBACK_HISTORY)
  if not kind or kind == '' or not scope or scope == '' then
    return {}
  end
  local norm_scope = normalize_history_scope(kind, scope)
  local fb = fallback_history[kind .. '\0' .. norm_scope]

  if M.init({ quiet = true }) then
    local mod = load_native()
    if mod and type(mod.get_query_history) == 'function' then
      local ok, res = pcall(mod.get_query_history, kind, norm_scope, { limit = limit })
      if ok and type(res) == 'table' and (#res > 0 or not fb or #fb == 0) then
        return res
      end
    end
  end

  if not fb or #fb == 0 then
    return {}
  end
  local out = {}
  local n = math.min(limit, #fb)
  for i = 1, n do
    out[i] = fb[i]
  end
  return out
end

---@param query string
---@param items string[]
---@param opts? { limit?: integer }
---@return { items: { idx: integer, score: integer, match_indices: integer[] }[], total_matched: integer, total_items: integer }
function M.fuzzy_match_list(query, items, opts)
  opts = opts or {}
  local limit = opts.limit or 200
  local mod = load_native()
  if mod then
    local ok, res = pcall(mod.fuzzy_match_list, query or '', items, { limit = limit })
    if ok and type(res) == 'table' then
      return res
    end
  end

  -- Fallback if native core is not yet compiled
  if not query or vim.trim(query) == '' then
    local out = {}
    local n = math.min(limit, #items)
    for i = 1, n do
      out[i] = { idx = i, score = 0, match_indices = {} }
    end
    return { items = out, total_matched = #items, total_items = #items }
  end

  local res = vim.fn.matchfuzzypos(items, query)
  local matched_texts = res[1] or {}
  local positions = res[2] or {}
  local scores = res[3] or {}

  local text_to_indices = {}
  for idx, s in ipairs(items) do
    text_to_indices[s] = text_to_indices[s] or {}
    table.insert(text_to_indices[s], idx)
  end
  local used_cursor = {}

  local out = {}
  local n = math.min(limit, #matched_texts)
  for i = 1, n do
    local t = matched_texts[i]
    local q = text_to_indices[t]
    local cursor = (used_cursor[t] or 0) + 1
    used_cursor[t] = cursor
    local orig_idx = q and q[cursor]
    if orig_idx then
      out[#out + 1] = {
        idx = orig_idx,
        score = scores[i] or 0,
        match_indices = positions[i] or {},
      }
    end
  end
  return { items = out, total_matched = #matched_texts, total_items = #items }
end

---@param git_root string
---@param query string
---@param items { section?: string, code?: string, rel_path?: string, match_text?: string }[]
---@param opts? { limit?: integer, current_file?: string }
---@return { items: { idx: integer, score: integer, match_indices: integer[] }[], total_matched: integer, total_items: integer }
function M.search_git_status(git_root, query, items, opts)
  opts = opts or {}
  items = items or {}
  local limit = opts.limit
  if limit == nil then
    limit = 500
  end

  M.init({ quiet = true })
  local mod = load_native()
  if mod and type(mod.search_git_status) == 'function' then
    local ok, res = pcall(mod.search_git_status, git_root or '', query or '', items, {
      limit = limit,
      current_file = opts.current_file,
    })
    if ok and type(res) == 'table' then
      return res
    end
  end

  -- Fallback when native core is not yet compiled or lacks search_git_status:
  -- preserve staged before unstaged grouping via per-group fuzzy matching.
  local staged_indices = {}
  local staged_texts = {}
  local unstaged_indices = {}
  local unstaged_texts = {}

  for i, it in ipairs(items) do
    local text = it.match_text or it.rel_path or ''
    if it.section == 'staged' then
      staged_indices[#staged_indices + 1] = i
      staged_texts[#staged_texts + 1] = text
    else
      unstaged_indices[#unstaged_indices + 1] = i
      unstaged_texts[#unstaged_texts + 1] = text
    end
  end

  local group_limit = (limit > 0) and limit or math.max(1, #items)
  local staged_res = (#staged_texts > 0)
    and M.fuzzy_match_list(query or '', staged_texts, { limit = group_limit })
    or { items = {}, total_matched = 0 }
  local unstaged_res = (#unstaged_texts > 0)
    and M.fuzzy_match_list(query or '', unstaged_texts, { limit = group_limit })
    or { items = {}, total_matched = 0 }

  local out = {}
  for _, m in ipairs(staged_res.items or {}) do
    if limit > 0 and #out >= limit then
      break
    end
    out[#out + 1] = {
      idx = staged_indices[m.idx],
      score = m.score or 0,
      match_indices = m.match_indices or {},
    }
  end
  for _, m in ipairs(unstaged_res.items or {}) do
    if limit > 0 and #out >= limit then
      break
    end
    out[#out + 1] = {
      idx = unstaged_indices[m.idx],
      score = m.score or 0,
      match_indices = m.match_indices or {},
    }
  end

  local total_matched = (staged_res.total_matched or 0) + (unstaged_res.total_matched or 0)
  return {
    items = out,
    total_matched = total_matched,
    total_items = #items,
  }
end

---@param opts table
---@return table|nil, string|nil
function M.git_log_open(opts)
  if not M.init({ quiet = true }) then
    return nil, load_error or 'native core not loaded'
  end
  local mod = load_native()
  if not mod then
    return nil, load_error
  end
  local ok, res = pcall(mod.git_log_open, opts)
  if not ok then
    return nil, tostring(res)
  end
  return res, nil
end

---@param session_id integer
---@return table|nil, string|nil
function M.git_log_status(session_id)
  if not session_id then
    return nil, 'missing session_id'
  end
  local mod = load_native()
  if not mod then
    return nil, load_error or 'native core not loaded'
  end
  local ok, res = pcall(mod.git_log_status, session_id)
  if not ok then
    return nil, tostring(res)
  end
  return res, nil
end

---@param session_id integer
---@param query string
---@param opts? { limit?: integer, offset?: integer }
---@return table|nil, string|nil
function M.git_log_search(session_id, query, opts)
  if not session_id then
    return nil, 'missing session_id'
  end
  local mod = load_native()
  if not mod then
    return nil, load_error or 'native core not loaded'
  end
  local ok, res = pcall(mod.git_log_search, session_id, query or '', opts or {})
  if not ok then
    return nil, tostring(res)
  end
  return res, nil
end

---@param session_id integer
---@param add_count? integer
---@return table|nil, string|nil
function M.git_log_load_more(session_id, add_count)
  if not session_id then
    return nil, 'missing session_id'
  end
  local mod = load_native()
  if not mod then
    return nil, load_error or 'native core not loaded'
  end
  local ok, res = pcall(mod.git_log_load_more, session_id, add_count)
  if not ok then
    return nil, tostring(res)
  end
  return res, nil
end

---@param session_id integer|nil
---@param opts? { only_if_scanning?: boolean }
---@return boolean
function M.git_log_cancel(session_id, opts)
  if not session_id then
    return false
  end
  local mod = load_native()
  if not mod then
    return false
  end
  local ok, res = pcall(mod.git_log_cancel, session_id, opts)
  return ok and res == true
end

---@param lines string[]
---@param query string
---@param mode 'plain'|'fuzzy'
---@param opts table
---@return table
local function fallback_blines_search(lines, query, mode, opts)
  local total_lines = #lines
  local origin_lnum = math.max(1, math.min(opts.origin_lnum or 1, math.max(1, total_lines)))
  local origin_col = opts.origin_col or 0
  local limit = math.max(1, opts.limit or 500)
  local empty_limit = math.max(1, opts.empty_limit or 5000)

  if total_lines == 0 then
    return {
      exists = true,
      items = {},
      total_matched = 0,
      total_items = 0,
      has_more = false,
      nearest_idx = 0,
    }
  end

  if vim.trim(query or '') == '' then
    local start_idx, end_idx
    if total_lines <= empty_limit then
      start_idx, end_idx = 1, total_lines
    else
      start_idx = math.max(1, math.min(origin_lnum - math.floor(empty_limit / 2), total_lines - empty_limit + 1))
      end_idx = start_idx + empty_limit - 1
    end
    local items = {}
    for l = start_idx, end_idx do
      local txt = lines[l]
      items[#items + 1] = {
        lnum = l,
        col = (l == origin_lnum) and math.min(origin_col, #txt) or 0,
        text = txt,
        score = 0,
        match_ranges = {},
      }
    end
    return {
      exists = true,
      items = items,
      total_matched = total_lines,
      total_items = total_lines,
      has_more = start_idx > 1 or end_idx < total_lines,
      nearest_idx = origin_lnum - start_idx + 1,
    }
  end

  if mode == 'fuzzy' then
    local fz = M.fuzzy_match_list(query, lines, { limit = total_lines })
    local scored = {}
    for _, m in ipairs(fz.items or {}) do
      scored[#scored + 1] = m
    end
    table.sort(scored, function(a, b)
      if (a.score or 0) ~= (b.score or 0) then
        return (a.score or 0) > (b.score or 0)
      end
      local da = math.abs(a.idx - origin_lnum)
      local db = math.abs(b.idx - origin_lnum)
      if da ~= db then
        return da < db
      end
      return a.idx < b.idx
    end)
    local out = {}
    local cap = math.min(limit, #scored)
    for i = 1, cap do
      local m = scored[i]
      local txt = lines[m.idx]
      local ranges = {}
      for _, bidx in ipairs(m.match_indices or {}) do
        if bidx < #txt then
          ranges[#ranges + 1] = { bidx, bidx + 1 }
        end
      end
      out[#out + 1] = {
        lnum = m.idx,
        col = ranges[1] and ranges[1][1] or 0,
        text = txt,
        score = m.score or 0,
        match_ranges = ranges,
      }
    end
    return {
      exists = true,
      items = out,
      total_matched = fz.total_matched or #scored,
      total_items = total_lines,
      has_more = (fz.total_matched or #scored) > #out,
      nearest_idx = #out > 0 and 1 or 0,
    }
  end

  local raw_tokens = vim.split(vim.trim(query), '%s+', { trimempty = true })
  local matched = {}
  for l, txt in ipairs(lines) do
    local lower_txt = txt:lower()
    local all_ok = true
    local ranges = {}
    for _, tok in ipairs(raw_tokens) do
      local ci = tok:match('%u') == nil
      local hay = ci and lower_txt or txt
      local pat = ci and tok:lower() or tok
      local pos = hay:find(pat, 1, true)
      if not pos then
        all_ok = false
        break
      end
      while pos do
        ranges[#ranges + 1] = { pos - 1, pos - 1 + #pat }
        pos = hay:find(pat, pos + 1, true)
      end
    end
    if all_ok then
      table.sort(ranges, function(a, b)
        return a[1] < b[1]
      end)
      matched[#matched + 1] = {
        lnum = l,
        col = ranges[1] and ranges[1][1] or 0,
        text = txt,
        score = 0,
        match_ranges = ranges,
      }
    end
  end

  local total_matched = #matched
  if total_matched == 0 then
    return {
      exists = true,
      items = {},
      total_matched = 0,
      total_items = total_lines,
      has_more = false,
      nearest_idx = 0,
    }
  end

  local nearest_global = total_matched
  for i, m in ipairs(matched) do
    if m.lnum >= origin_lnum then
      nearest_global = i
      break
    end
  end

  if total_matched <= limit then
    return {
      exists = true,
      items = matched,
      total_matched = total_matched,
      total_items = total_lines,
      has_more = false,
      nearest_idx = nearest_global,
    }
  end

  local win_start = math.max(1, math.min(nearest_global - math.floor(limit / 2), total_matched - limit + 1))
  local sliced = {}
  for i = win_start, win_start + limit - 1 do
    sliced[#sliced + 1] = matched[i]
  end
  return {
    exists = true,
    items = sliced,
    total_matched = total_matched,
    total_items = total_lines,
    has_more = true,
    nearest_idx = nearest_global - win_start + 1,
  }
end

---@param bufnr integer
---@param changedtick integer
---@param get_lines_fn fun(): string[]
---@return table|nil, string|nil
function M.blines_open(bufnr, changedtick, get_lines_fn)
  local mod = load_native()
  if mod and type(mod.blines_check_cache) == 'function' and type(mod.blines_open) == 'function' then
    local hit_ok, hit_res = pcall(mod.blines_check_cache, bufnr, changedtick or 0)
    if hit_ok and type(hit_res) == 'table' and hit_res.session_id then
      return hit_res, nil
    end

    local lines = get_lines_fn() or {}
    local ok, res = pcall(mod.blines_open, bufnr, changedtick or 0, lines)
    if not ok then
      return nil, tostring(res)
    end
    return res, nil
  end

  fallback_blines.use_clock = fallback_blines.use_clock + 1
  if (changedtick or 0) > 0 then
    for _, s in pairs(fallback_blines.sessions) do
      if s.bufnr == bufnr and s.changedtick == changedtick then
        s.last_used = fallback_blines.use_clock
        return { session_id = s.id, total_lines = #s.lines, cached = true }, nil
      end
    end
  end

  for id, s in pairs(fallback_blines.sessions) do
    if s.bufnr == bufnr then
      fallback_blines.sessions[id] = nil
    end
  end

  local count = 0
  local lru_id, lru_time = nil, math.huge
  for id, s in pairs(fallback_blines.sessions) do
    count = count + 1
    if s.last_used < lru_time then
      lru_id = id
      lru_time = s.last_used
    end
  end
  if count >= MAX_FALLBACK_BLINES_SESSIONS and lru_id ~= nil then
    fallback_blines.sessions[lru_id] = nil
  end

  local lines = get_lines_fn() or {}
  fallback_blines.next_id = fallback_blines.next_id + 1
  local sid = -fallback_blines.next_id
  fallback_blines.sessions[sid] = {
    id = sid,
    bufnr = bufnr,
    changedtick = changedtick or 0,
    lines = lines,
    last_used = fallback_blines.use_clock,
  }
  return { session_id = sid, total_lines = #lines, cached = false }, nil
end

---@param session_id integer
---@param query string
---@param opts? { mode?: 'plain'|'fuzzy', limit?: integer, empty_limit?: integer, origin_lnum?: integer, origin_col?: integer }
---@return table|nil, string|nil
function M.blines_search(session_id, query, opts)
  if not session_id then
    return nil, 'missing session_id'
  end
  opts = opts or {}

  if session_id < 0 then
    local s = fallback_blines.sessions[session_id]
    if not s then
      return {
        exists = false,
        items = {},
        total_matched = 0,
        total_items = 0,
        has_more = false,
        nearest_idx = 0,
      }, nil
    end
    fallback_blines.use_clock = fallback_blines.use_clock + 1
    s.last_used = fallback_blines.use_clock
    return fallback_blines_search(s.lines, query or '', opts.mode == 'fuzzy' and 'fuzzy' or 'plain', opts), nil
  end

  local mod = load_native()
  if not mod or type(mod.blines_search) ~= 'function' then
    return nil, load_error or 'native core not loaded'
  end
  local ok, res = pcall(mod.blines_search, session_id, query or '', opts)
  if not ok then
    return nil, tostring(res)
  end
  return res, nil
end

return M
