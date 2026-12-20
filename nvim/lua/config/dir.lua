local M = {}

local api = vim.api
local uv = vim.uv or vim.loop

local rich_enabled = false
local ns = api.nvim_create_namespace('my.dir.rich')
local ns_git = api.nvim_create_namespace('my.dir.git')
local group = api.nvim_create_augroup('my.dir', { clear = true })

---@type table<integer, { dir: string, entries: table<string, table>, git: { state: 'idle'|'loading'|'done', map: table<string, table>, has_any: boolean } }>
local buf_cache = {}
---@type table<integer, integer>
local win_col_width = {}
---@type { src_dir: string, items: { path: string, name: string, is_dir: boolean }[], regname: string, regcontents: string[] }|nil
local file_clipboard = nil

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
  api.nvim_set_hl(0, 'MyDirWinbarPath', { link = 'Directory', default = true })
  api.nvim_set_hl(0, 'MyDirWinbarHint', { link = 'Comment', default = true })
  api.nvim_set_hl(0, 'MyDirWinbarBadge', { link = 'Special', default = true })
end

setup_highlights()

---@param dir string|nil
local function zoxide_add(dir)
  if vim.fn.executable('zoxide') ~= 1 then
    return
  end
  if not dir or dir == '' or vim.fn.isdirectory(dir) ~= 1 then
    return
  end
  pcall(vim.system, { 'zoxide', 'add', '--', dir })
end

-- Global "-" mapping to open parent directory from any buffer
vim.keymap.set('n', '-', '<Plug>(nvim-dir-up)', { desc = 'Dir: Open parent directory' })

local DIR_WINBAR = "%!v:lua.require('config.dir').winbar()"

---@return string
function M.winbar()
  local win = vim.g.statusline_winid
  if not win or win == 0 or not api.nvim_win_is_valid(win) then
    win = api.nvim_get_current_win()
  end
  if not api.nvim_win_is_valid(win) then
    return ''
  end
  local buf = api.nvim_win_get_buf(win)
  if not api.nvim_buf_is_valid(buf) or vim.bo[buf].filetype ~= 'directory' then
    return ''
  end

  local raw_dir = api.nvim_buf_get_name(buf)
  local dir = raw_dir ~= '' and vim.fn.fnamemodify(raw_dir, ':~') or ''
  if dir ~= '' and dir ~= '/' and not vim.endswith(dir, '/') then
    dir = dir .. '/'
  end
  local esc_dir = dir:gsub('%%', '%%%%')

  local left = ' %#MyDirWinbarPath#%<' .. esc_dir
  local left_w = 1 + vim.fn.strdisplaywidth(dir)
  if rich_enabled then
    left = left .. ' %#MyDirWinbarBadge#[rich]'
    left_w = left_w + 7
  end

  local toggle_hint = rich_enabled and '<C-g>:simple' or '<C-g>:rich'
  local full_hint = '-:up  a/o:split  ' .. toggle_hint .. '  <Space>s:dirs  yy/p/P:copy '
  local short_hint = toggle_hint .. ' '

  local win_w = api.nvim_win_get_width(win)
  local avail = win_w - left_w - 2
  local right = ''
  if avail >= #full_hint then
    right = '%=%#MyDirWinbarHint#' .. full_hint
  elseif avail >= #short_hint then
    right = '%=%#MyDirWinbarHint#' .. short_hint
  end

  return left .. right .. '%*'
end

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
      winbar = vim.wo[win].winbar,
    }
  end
  api.nvim_set_option_value('signcolumn', 'no', { win = win, scope = 'local' })
  api.nvim_set_option_value('cursorline', true, { win = win, scope = 'local' })
  api.nvim_set_option_value('winbar', DIR_WINBAR, { win = win, scope = 'local' })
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
  api.nvim_set_option_value('cursorline', saved.cursorline, { win = win, scope = 'local' })
  api.nvim_set_option_value('winbar', saved.winbar or '', { win = win, scope = 'local' })
  if api.nvim_buf_is_valid(buf) and vim.bo[buf].buftype ~= 'terminal' then
    api.nvim_set_option_value('signcolumn', saved.signcolumn, { win = win, scope = 'local' })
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

---@param line string|nil
---@return { name: string, is_dir: boolean }|nil
local function decode_dir_line(line)
  if not line or line == '' then
    return nil
  end
  local is_dir = line:sub(-1) == '/'
  local raw = is_dir and line:sub(1, -2) or line
  local name = raw:gsub('%z', '\n')
  if name == '' then
    return nil
  end
  return { name = name, is_dir = is_dir }
end

---@param buf integer
---@param cache? table
local function apply_git_extmarks(buf, cache)
  if not api.nvim_buf_is_valid(buf) then
    return
  end
  api.nvim_buf_clear_namespace(buf, ns_git, 0, -1)
  if not rich_enabled or vim.bo[buf].filetype ~= 'directory' or not cache or not cache.git.has_any then
    return
  end

  local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
  for idx, line in ipairs(lines) do
    if line ~= '' then
      local entry = decode_dir_line(line)
      local git_entry = entry and cache.git.map[entry.name] or nil
      local badge = git_entry and git_entry.badge or { '  ', 'MyDirMeta' }
      api.nvim_buf_set_extmark(buf, ns_git, idx - 1, 0, {
        virt_text = { badge },
        virt_text_pos = 'inline',
      })
    end
  end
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
            apply_git_extmarks(buf, cache)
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
  for _, buf in ipairs(api.nvim_list_bufs()) do
    if api.nvim_buf_is_valid(buf) and api.nvim_buf_is_loaded(buf) and vim.bo[buf].filetype == 'directory' then
      if rich_enabled then
        local cache = ensure_cache(buf)
        if cache.git.state == 'done' then
          apply_git_extmarks(buf, cache)
        elseif cache.git.state == 'idle' then
          fetch_git_status(buf, cache)
        end
      else
        api.nvim_buf_clear_namespace(buf, ns_git, 0, -1)
      end
    end
  end
  if not pcall(api.nvim__redraw, { buf = 0, valid = false }) then
    vim.cmd('redraw')
  end
  pcall(vim.cmd, 'redrawstatus!')
end

---@return boolean
local function is_clipboard_valid()
  if not file_clipboard or #file_clipboard.items == 0 then
    return false
  end
  local reg = (file_clipboard.regname ~= '' and file_clipboard.regname) or '"'
  local current = vim.fn.getreg(reg, 1, true)
  if not vim.deep_equal(current, file_clipboard.regcontents) then
    file_clipboard = nil
    return false
  end
  return true
end

---@return table|nil
function M.get_clipboard()
  return is_clipboard_valid() and file_clipboard or nil
end

---@param src_path string
---@param dst_parent string
---@return boolean
local function is_descendant_or_same(src_path, dst_parent)
  local src_real = uv.fs_realpath(src_path) or vim.fs.normalize(src_path)
  local dst_real = uv.fs_realpath(dst_parent) or vim.fs.normalize(dst_parent)
  return dst_real == src_real or vim.startswith(dst_real, src_real .. '/')
end

---@param input string
---@return string|nil, string|nil
local function sanitize_target_name(input)
  local name = input:gsub('/+$', '')
  if name == '' or name == '.' or name == '..' or name:find('/', 1, true) or name:find('\0', 1, true) then
    return nil, 'Invalid entry name'
  end
  return name, nil
end

---@param buf integer
---@param target_display string
local function select_dir_line(buf, target_display)
  if not api.nvim_buf_is_valid(buf) or api.nvim_get_current_buf() ~= buf then
    return
  end
  local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
  for i, line in ipairs(lines) do
    if line == target_display then
      pcall(api.nvim_win_set_cursor, 0, { i, 0 })
      return
    end
  end
end

---@param always_rename? boolean
function M.paste(always_rename)
  if vim.bo.filetype ~= 'directory' then
    return
  end
  if not is_clipboard_valid() then
    vim.notify('Dir: Nothing to paste', vim.log.levels.INFO)
    return
  end

  local buf = api.nvim_get_current_buf()
  local dst_dir = api.nvim_buf_get_name(buf)
  if dst_dir == '' or vim.fn.isdirectory(dst_dir) ~= 1 then
    vim.notify('Dir: Invalid destination directory', vim.log.levels.ERROR)
    return
  end

  local dst_norm = vim.fs.normalize(dst_dir)
  local src_dir_norm = file_clipboard.src_dir
  local queue = vim.deepcopy(file_clipboard.items)

  local copied = {}
  local skipped = 0
  local failed = {}
  local cancelled = false

  local function finish()
    if #copied > 0 then
      if
        api.nvim_buf_is_valid(buf)
        and vim.bo[buf].filetype == 'directory'
        and vim.fs.normalize(api.nvim_buf_get_name(buf)) == dst_norm
      then
        require('nvim.dir')._reload(buf)
        select_dir_line(buf, copied[#copied])
      end
    end

    if #copied == 0 and #failed == 0 then
      if cancelled then
        vim.notify('Dir: Paste cancelled', vim.log.levels.INFO)
      elseif skipped > 0 then
        vim.notify(string.format('Dir: Skipped %d', skipped), vim.log.levels.INFO)
      end
      return
    end

    local parts = {}
    if #copied > 0 then
      parts[#parts + 1] = string.format('Copied %d', #copied)
    end
    if skipped > 0 then
      parts[#parts + 1] = string.format('skipped %d', skipped)
    end
    if cancelled then
      parts[#parts + 1] = 'cancelled'
    end
    if #failed > 0 then
      parts[#parts + 1] = string.format('failed %d (%s)', #failed, table.concat(failed, '; '))
    end

    local level = #failed > 0 and vim.log.levels.ERROR or vim.log.levels.INFO
    vim.notify('Dir: ' .. table.concat(parts, ', '), level)
  end

  local function process_next(idx)
    if cancelled or idx > #queue then
      finish()
      return
    end

    local item = queue[idx]
    if not uv.fs_lstat(item.path) then
      failed[#failed + 1] = item.name .. ': source missing'
      process_next(idx + 1)
      return
    end

    if item.is_dir and is_descendant_or_same(item.path, dst_norm) then
      failed[#failed + 1] = 'Cannot copy directory into itself: ' .. item.name
      process_next(idx + 1)
      return
    end

    local function execute_copy(target_name, overwrite)
      local dst_path = vim.fs.joinpath(dst_norm, target_name)
      if vim.fs.normalize(dst_path) == vim.fs.normalize(item.path) then
        failed[#failed + 1] = 'Source and destination are identical: ' .. target_name
        process_next(idx + 1)
        return
      end

      if overwrite and uv.fs_lstat(dst_path) then
        if vim.fn.delete(dst_path, 'rf') ~= 0 then
          failed[#failed + 1] = target_name .. ': failed to remove existing target'
          process_next(idx + 1)
          return
        end
      end

      vim.system({ 'cp', '-RP', '--', item.path, dst_path }, { text = true }, function(res)
        vim.schedule(function()
          if res.code == 0 then
            copied[#copied + 1] = target_name .. (item.is_dir and '/' or '')
          else
            local err_msg = vim.trim(res.stderr or '')
            if err_msg == '' then
              err_msg = 'exit ' .. tostring(res.code)
            end
            failed[#failed + 1] = target_name .. ': ' .. err_msg
          end
          process_next(idx + 1)
        end)
      end)
    end

    local prompt_rename, prompt_conflict

    prompt_rename = function(default_name)
      vim.ui.input({
        prompt = string.format('Copy "%s" as: ', item.name),
        default = default_name,
      }, function(input)
        if input == nil then
          skipped = skipped + 1
          process_next(idx + 1)
          return
        end

        local clean_name, err_msg = sanitize_target_name(input)
        if not clean_name then
          vim.notify('Dir: ' .. err_msg, vim.log.levels.WARN)
          prompt_rename(default_name)
          return
        end

        local dst_path = vim.fs.joinpath(dst_norm, clean_name)
        if vim.fs.normalize(dst_path) == vim.fs.normalize(item.path) then
          vim.notify('Dir: Destination matches source, choose another name', vim.log.levels.WARN)
          prompt_rename(clean_name)
          return
        end

        if uv.fs_lstat(dst_path) then
          prompt_conflict(clean_name)
          return
        end

        execute_copy(clean_name, false)
      end)
    end

    prompt_conflict = function(target_name)
      local dst_path = vim.fs.joinpath(dst_norm, target_name)
      local same_file = vim.fs.normalize(dst_path) == vim.fs.normalize(item.path)
      local choices = same_file and { 'Rename', 'Skip', 'Cancel' } or { 'Overwrite', 'Rename', 'Skip', 'Cancel' }

      vim.ui.select(choices, {
        prompt = string.format('Target exists (%s): ', target_name),
      }, function(choice)
        if choice == 'Overwrite' then
          execute_copy(target_name, true)
        elseif choice == 'Rename' then
          prompt_rename(target_name)
        elseif choice == 'Skip' then
          skipped = skipped + 1
          process_next(idx + 1)
        else
          cancelled = true
          finish()
        end
      end)
    end

    local same_dir = (src_dir_norm == dst_norm)
    if always_rename or same_dir then
      prompt_rename(item.name)
    else
      local dst_path = vim.fs.joinpath(dst_norm, item.name)
      if uv.fs_lstat(dst_path) then
        prompt_conflict(item.name)
      else
        execute_copy(item.name, false)
      end
    end
  end

  process_next(1)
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
        -- nvim.dir sets :bcd to dir, which suppresses DirChanged for :tcd to the same path
        zoxide_add(dir)
      end
    end, { buffer = buf, silent = true, desc = 'Change tab-local dir to current directory' })

    vim.keymap.set('n', '<C-g>', function()
      M.toggle_rich()
    end, { buffer = buf, silent = true, desc = 'Dir: Toggle rich display' })

    vim.keymap.set('n', '<Space>s', function()
      local cur_dir = api.nvim_buf_get_name(0)
      if cur_dir == '' then
        require('my.finder').dirs()
        return
      end

      local target = cur_dir
      local entry = decode_dir_line(api.nvim_get_current_line())
      if entry and entry.is_dir then
        local candidate = vim.fs.joinpath(cur_dir, entry.name)
        if vim.fn.isdirectory(candidate) == 1 then
          target = candidate
        end
      end

      require('my.finder').dirs_in_dir(target)
    end, { buffer = buf, silent = true, desc = 'Dir: Find subdirectories recursively' })

    vim.keymap.set('n', 'p', function()
      M.paste(false)
    end, { buffer = buf, silent = true, desc = 'Dir: Paste yanked entries' })

    vim.keymap.set('n', 'P', function()
      M.paste(true)
    end, { buffer = buf, silent = true, desc = 'Dir: Paste yanked entries with rename' })
  end,
})

api.nvim_create_autocmd('WinNew', {
  group = group,
  callback = function()
    local win = api.nvim_get_current_win()
    if not api.nvim_win_is_valid(win) or api.nvim_win_get_config(win).relative ~= '' then
      return
    end
    if vim.w[win].my_dir_saved_wo ~= nil then
      return
    end
    local prev_win = vim.fn.win_getid(vim.fn.winnr('#'))
    if prev_win ~= 0 and prev_win ~= win and api.nvim_win_is_valid(prev_win) then
      local prev_saved = vim.w[prev_win].my_dir_saved_wo
      if prev_saved ~= nil then
        vim.w[win].my_dir_saved_wo = vim.deepcopy(prev_saved)
      end
    end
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
    if api.nvim_buf_is_valid(args.buf) then
      api.nvim_buf_clear_namespace(args.buf, ns_git, 0, -1)
    end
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

api.nvim_create_autocmd('TextYankPost', {
  group = group,
  callback = function(args)
    local ev = vim.v.event or {}
    local regname = ev.regname or ''

    if
      api.nvim_buf_is_valid(args.buf)
      and vim.bo[args.buf].filetype == 'directory'
      and ev.operator == 'y'
      and ev.regtype == 'V'
    then
      local dir = api.nvim_buf_get_name(args.buf)
      if dir ~= '' then
        local items = {}
        for _, line in ipairs(ev.regcontents or {}) do
          local entry = decode_dir_line(line)
          if entry then
            local full = vim.fs.joinpath(dir, entry.name)
            if uv.fs_lstat(full) ~= nil then
              items[#items + 1] = {
                path = full,
                name = entry.name,
                is_dir = entry.is_dir,
              }
            end
          end
        end

        if #items > 0 then
          file_clipboard = {
            src_dir = vim.fs.normalize(dir),
            items = items,
            regname = regname,
            regcontents = vim.deepcopy(ev.regcontents),
          }
          if #items == 1 then
            vim.notify('Dir: Yanked ' .. items[1].name .. (items[1].is_dir and '/' or ''), vim.log.levels.INFO)
          else
            vim.notify(string.format('Dir: Yanked %d items', #items), vim.log.levels.INFO)
          end
          return
        end
      end
    end

    if file_clipboard and file_clipboard.regname == regname then
      file_clipboard = nil
    end
  end,
})

api.nvim_create_autocmd('DirChanged', {
  group = group,
  pattern = { 'global', 'tabpage' },
  callback = function(args)
    local dir = (vim.v.event and vim.v.event.cwd) or args.file
    zoxide_add(dir)
  end,
})

api.nvim_create_autocmd('ColorScheme', {
  group = group,
  callback = setup_highlights,
})

return M
