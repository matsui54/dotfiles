local M = {}

local api = vim.api
local uv = vim.uv or vim.loop

local rich_enabled = false
local ns = api.nvim_create_namespace('my.dir.rich')
local group = api.nvim_create_augroup('my.dir', { clear = true })

---@type table<integer, { dir: string, entries: table<string, table>, git: { state: 'idle'|'loading'|'done', map: table<string, table>, has_any: boolean } }>
local buf_cache = {}
---@type table<integer, integer>
local win_col_width = {}

local TYPE_GLYPHS = {
  fifo = '|',
  socket = '=',
  char = '%',
  block = '#',
}

local function setup_highlights()
  api.nvim_set_hl(0, 'MyDirGitDirty', { link = 'Changed', default = true })
  api.nvim_set_hl(0, 'MyDirGitNew', { link = 'Added', default = true })
  api.nvim_set_hl(0, 'MyDirGitDeleted', { link = 'Removed', default = true })
  api.nvim_set_hl(0, 'MyDirMeta', { link = 'Dimmed', default = true })
  api.nvim_set_hl(0, 'MyDirSymlink', { link = 'Dimmed', default = true })
  api.nvim_set_hl(0, 'MyDirBrokenLink', { link = 'DiagnosticError', default = true })
end

setup_highlights()

-- Global "-" mapping to open parent directory from any buffer
vim.keymap.set('n', '-', '<Plug>(nvim-dir-up)', { desc = 'Dir: Open parent directory' })

---@param win integer
local function apply_win_opts(win)
  if not api.nvim_win_is_valid(win) then
    return
  end
  if api.nvim_win_get_config(win).relative ~= '' then
    return
  end
  if vim.w[win].my_dir_saved_wo == nil then
    vim.w[win].my_dir_saved_wo = {
      signcolumn = vim.wo[win].signcolumn,
      cursorline = vim.wo[win].cursorline,
    }
  end
  vim.wo[win].signcolumn = 'no'
  vim.wo[win].cursorline = true
end

---@param win integer
---@param buf integer
local function restore_win_opts(win, buf)
  if not api.nvim_win_is_valid(win) then
    return
  end
  local saved = vim.w[win].my_dir_saved_wo
  if saved == nil then
    return
  end
  vim.w[win].my_dir_saved_wo = nil
  if api.nvim_buf_is_valid(buf) and vim.bo[buf].buftype ~= 'terminal' then
    vim.wo[win].signcolumn = saved.signcolumn
    vim.wo[win].cursorline = saved.cursorline
  end
end

---@param bytes integer
---@return string
local function format_size(bytes)
  if bytes < 1024 then
    return string.format('%4dB', bytes)
  end
  local units = { 'K', 'M', 'G', 'T' }
  local val = bytes / 1024
  local idx = 1
  while val >= 1024 and idx < #units do
    val = val / 1024
    idx = idx + 1
  end
  if val < 10 then
    return string.format('%4.1f%s', val, units[idx])
  end
  return string.format('%4.0f%s', val, units[idx])
end

---@param sec? integer
---@return string
local function format_mtime(sec)
  if not sec or sec <= 0 then
    return ''
  end
  local diff = os.time() - sec
  if diff >= -3600 and diff <= 180 * 86400 then
    return os.date('%m-%d %H:%M', sec) --[[@as string]]
  end
  return os.date('%Y-%m-%d ', sec) --[[@as string]]
end

---@param buf integer
---@return table
local function ensure_cache(buf)
  local dir = api.nvim_buf_get_name(buf)
  local cache = buf_cache[buf]
  if not cache or cache.dir ~= dir then
    cache = {
      dir = dir,
      entries = {},
      git = {
        state = 'idle',
        map = {},
        has_any = false,
      },
    }
    buf_cache[buf] = cache
  end
  return cache
end

---@param cache table
---@param line string
---@return table
local function get_entry_meta(cache, line)
  local cached = cache.entries[line]
  if cached then
    return cached
  end

  local is_dir = line:sub(-1) == '/'
  local raw = is_dir and line:sub(1, -2) or line
  local name = raw:gsub('%z', '\n')
  local fullpath = vim.fs.joinpath(cache.dir, name)
  local lstat = uv.fs_lstat(fullpath)

  local glyph = nil
  local size_str = '     '
  local mtime_str = ''
  local target = nil
  local broken = false

  if lstat then
    glyph = TYPE_GLYPHS[lstat.type]
    if not glyph and lstat.type == 'file' and bit.band(lstat.mode or 0, tonumber('111', 8)) ~= 0 then
      glyph = '*'
    end
    if lstat.type == 'file' and lstat.size then
      size_str = format_size(lstat.size)
    end
    if lstat.mtime and lstat.mtime.sec then
      mtime_str = format_mtime(lstat.mtime.sec)
    end
    if lstat.type == 'link' then
      target = uv.fs_readlink(fullpath) or '?'
      broken = uv.fs_stat(fullpath) == nil
    end
  end

  local meta = {
    name = name,
    width = vim.fn.strdisplaywidth(line),
    glyph = glyph,
    size_str = size_str,
    mtime_str = mtime_str,
    target = target,
    broken = broken,
  }
  cache.entries[line] = meta
  return meta
end

---@param xy string
---@return { [1]: string, [2]: string }, integer
local function classify_git_xy(xy)
  if xy == '??' then
    return { '? ', 'MyDirGitNew' }, 1
  elseif xy:find('D', 1, true) then
    return { 'D ', 'MyDirGitDeleted' }, 2
  elseif xy:find('R', 1, true) then
    return { 'R ', 'MyDirGitDirty' }, 3
  elseif xy:find('A', 1, true) then
    return { 'A ', 'MyDirGitNew' }, 3
  end
  return { 'M ', 'MyDirGitDirty' }, 4
end

---@param stdout string
---@param prefix string
---@return table<string, { badge: { [1]: string, [2]: string }, prio: integer }>
local function parse_git_status(stdout, prefix)
  local map = {}
  local len = #stdout
  local pos = 1
  local skip_next = false

  while pos <= len do
    local nul = stdout:find('\0', pos, true)
    local rec = nul and stdout:sub(pos, nul - 1) or stdout:sub(pos)
    pos = nul and (nul + 1) or (len + 1)

    if skip_next then
      skip_next = false
    elseif rec ~= '' and #rec >= 4 then
      local xy = rec:sub(1, 2)
      local rel_from_root = rec:sub(4)
      if xy:find('R', 1, true) or xy:find('C', 1, true) then
        skip_next = true
      end

      local rel = rel_from_root
      if prefix ~= '' then
        if vim.startswith(rel_from_root, prefix) then
          rel = rel_from_root:sub(#prefix + 1)
        else
          rel = ''
        end
      end
      rel = rel:gsub('^/+', '')

      local entry_name = rel:match('^([^/]+)')
      if entry_name and entry_name ~= '' then
        local badge, prio = classify_git_xy(xy)
        local prev = map[entry_name]
        if not prev or prio > prev.prio then
          map[entry_name] = { badge = badge, prio = prio }
        end
      end
    end
  end

  return map
end

---@param buf integer
---@param cache table
local function fetch_git_status(buf, cache)
  if cache.git.state ~= 'idle' or cache.dir == '' then
    return
  end
  cache.git.state = 'loading'

  vim.system({ 'git', '-C', cache.dir, 'rev-parse', '--show-prefix' }, { text = true }, function(res_prefix)
    if res_prefix.code ~= 0 then
      vim.schedule(function()
        if buf_cache[buf] == cache then
          cache.git.state = 'done'
        end
      end)
      return
    end

    local prefix = (res_prefix.stdout or ''):gsub('[\r\n]+$', '')
    vim.system(
      { 'git', '-C', cache.dir, 'status', '--porcelain=v1', '-z', '--untracked-files=normal', '--', '.' },
      { text = false },
      function(res_status)
        local map = {}
        if res_status.code == 0 and res_status.stdout then
          map = parse_git_status(res_status.stdout, prefix)
        end
        vim.schedule(function()
          if buf_cache[buf] == cache and api.nvim_buf_is_valid(buf) then
            cache.git = {
              state = 'done',
              map = map,
              has_any = next(map) ~= nil,
            }
            pcall(api.nvim__redraw, { buf = buf, valid = false })
          end
        end)
      end
    )
  end)
end

function M.is_rich()
  return rich_enabled
end

function M.toggle_rich()
  rich_enabled = not rich_enabled
  if not pcall(api.nvim__redraw, { buf = 0, valid = false }) then
    vim.cmd('redraw')
  end
end

api.nvim_set_decoration_provider(ns, {
  on_win = function(_, win, buf, toprow, botrow)
    if not rich_enabled or not api.nvim_buf_is_valid(buf) or vim.bo[buf].filetype ~= 'directory' then
      return false
    end

    local cache = ensure_cache(buf)
    if cache.git.state == 'idle' then
      vim.schedule(function()
        if rich_enabled and buf_cache[buf] == cache and api.nvim_buf_is_valid(buf) then
          fetch_git_status(buf, cache)
        end
      end)
    end

    local lines = api.nvim_buf_get_lines(buf, toprow, botrow + 1, false)
    local max_w = 20
    for _, line in ipairs(lines) do
      local w = vim.fn.strdisplaywidth(line)
      if w > max_w then
        max_w = w
      end
    end
    win_col_width[win] = math.min(44, max_w)
    return true
  end,

  on_range = function(_, win, buf, row)
    local line = api.nvim_buf_get_lines(buf, row, row + 1, true)[1]
    if not line or line == '' then
      return row + 1
    end

    local cache = ensure_cache(buf)
    local meta = get_entry_meta(cache, line)

    if cache.git.has_any then
      local git_entry = cache.git.map[meta.name]
      local badge = git_entry and git_entry.badge or { '  ', 'MyDirMeta' }
      api.nvim_buf_set_extmark(buf, ns, row, 0, {
        virt_text = { badge },
        virt_text_pos = 'inline',
        ephemeral = true,
      })
    end

    if meta.glyph then
      api.nvim_buf_set_extmark(buf, ns, row, #line, {
        virt_text = { { meta.glyph, 'MyDirMeta' } },
        virt_text_pos = 'overlay',
        ephemeral = true,
      })
    end

    local pad = math.max(2, (win_col_width[win] or 24) - meta.width - (meta.glyph and 1 or 0) + 2)
    local eol_chunks = {
      { string.rep(' ', pad), 'MyDirMeta' },
    }
    if meta.mtime_str ~= '' then
      eol_chunks[#eol_chunks + 1] = { meta.size_str .. '  ' .. meta.mtime_str, 'MyDirMeta' }
    end
    if meta.target then
      eol_chunks[#eol_chunks + 1] = {
        '  -> ' .. meta.target,
        meta.broken and 'MyDirBrokenLink' or 'MyDirSymlink',
      }
    end
    if #eol_chunks > 1 then
      api.nvim_buf_set_extmark(buf, ns, row, 0, {
        virt_text = eol_chunks,
        virt_text_pos = 'eol',
        ephemeral = true,
      })
    end

    return row + 1
  end,
})

api.nvim_create_autocmd('FileType', {
  group = group,
  pattern = 'directory',
  callback = function(args)
    local buf = args.buf
    vim.bo[buf].bufhidden = 'delete'

    for _, win in ipairs(vim.fn.win_findbuf(buf)) do
      apply_win_opts(win)
    end

    vim.keymap.set('n', '<Leader>cd', function()
      local dir = api.nvim_buf_get_name(0)
      if dir ~= '' and vim.fn.isdirectory(dir) == 1 then
        api.nvim_cmd({
          cmd = 'tcd',
          args = { dir },
          magic = { file = false, bar = false },
        }, {})
      end
    end, { buffer = buf, silent = true, desc = 'Change tab-local dir to current directory' })

    vim.keymap.set('n', '<C-g>', function()
      M.toggle_rich()
    end, { buffer = buf, silent = true, desc = 'Dir: Toggle rich display' })
  end,
})

api.nvim_create_autocmd({ 'BufEnter', 'BufWinEnter' }, {
  group = group,
  callback = function(args)
    local win = api.nvim_get_current_win()
    local buf = args.buf
    if api.nvim_buf_is_valid(buf) and vim.bo[buf].filetype == 'directory' then
      apply_win_opts(win)
    else
      restore_win_opts(win, buf)
    end
  end,
})

api.nvim_create_autocmd('User', {
  group = group,
  pattern = 'DirReadPost',
  callback = function(args)
    buf_cache[args.buf] = nil
  end,
})

api.nvim_create_autocmd({ 'BufDelete', 'BufWipeout' }, {
  group = group,
  callback = function(args)
    buf_cache[args.buf] = nil
  end,
})

api.nvim_create_autocmd('WinClosed', {
  group = group,
  callback = function(args)
    local win = tonumber(args.match)
    if win then
      win_col_width[win] = nil
    end
  end,
})

api.nvim_create_autocmd('ColorScheme', {
  group = group,
  callback = setup_highlights,
})

return M
