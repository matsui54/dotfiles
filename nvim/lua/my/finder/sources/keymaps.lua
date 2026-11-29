local actions = require('my.finder.actions')
local backend = require('my.finder.backend')

local uv = vim.uv or vim.loop

local M = {}

local COLLECT_MODES = { 'n', 'i', 'v', 'x', 's', 'o', 'c', 't' }
local MODE_FILTER_ORDER = { 'all', 'n', 'i', 'v', 'c', 't', 'o', 'buf' }
local NEXT_MODE_FILTER = {
  all = 'n',
  n = 'i',
  i = 'v',
  v = 'c',
  c = 't',
  t = 'o',
  o = 'buf',
  buf = 'all',
}

local MODE_META = {
  n = { tag = 'n ', label = 'Normal', order = 1, hl = 'Function' },
  i = { tag = 'i ', label = 'Insert', order = 2, hl = 'String' },
  v = { tag = 'v ', label = 'Visual+Select', order = 3, hl = 'DiagnosticWarn' },
  x = { tag = 'x ', label = 'Visual', order = 4, hl = 'DiagnosticWarn' },
  s = { tag = 's ', label = 'Select', order = 5, hl = 'Constant' },
  o = { tag = 'o ', label = 'Operator-pending', order = 6, hl = 'Number' },
  c = { tag = 'c ', label = 'Command-line', order = 7, hl = 'Keyword' },
  t = { tag = 't ', label = 'Terminal', order = 8, hl = 'Type' },
  [' '] = { tag = '* ', label = 'Normal+Visual+Op', order = 9, hl = 'Special' },
  ['!'] = { tag = 'ic', label = 'Insert+Cmdline', order = 10, hl = 'Special' },
}

---@param m string|nil
---@return string
local function normalize_mode_filter(m)
  if NEXT_MODE_FILTER[m] then
    return m
  end
  return 'all'
end

---@param str string|nil
---@return string
local function sanitize_inline(str)
  if not str or str == '' then
    return ''
  end
  local s = str:gsub('\r', '<CR>'):gsub('\n', '<NL>'):gsub('\t', '<Tab>'):gsub('%z', '')
  return s
end

---@param lhs string|nil
---@return string
local function format_lhs(lhs)
  return sanitize_inline(lhs):gsub(' ', '<Space>')
end

---@param path string|nil
---@return string
local function format_short_path(path)
  if not path or path == '' then
    return ''
  end
  local cwd = vim.fs.normalize(vim.fn.getcwd())
  local norm = vim.fs.normalize(path)
  if norm:sub(1, #cwd + 1) == cwd .. '/' then
    return norm:sub(#cwd + 2)
  end
  return vim.fn.fnamemodify(path, ':~')
end

---@param rel_mod string
---@return string|nil
local function resolve_runtime_lua(rel_mod)
  if not rel_mod or rel_mod == '' then
    return nil
  end
  local clean = rel_mod:gsub('^/+', '')
  local candidates = {
    'lua/' .. clean .. '.lua',
    'lua/' .. clean .. '/init.lua',
  }
  for _, pat in ipairs(candidates) do
    local found = vim.api.nvim_get_runtime_file(pat, false)[1]
    if found then
      local st = uv.fs_stat(found)
      if st and st.type == 'file' then
        return found
      end
    end
  end
  return nil
end

---@param km table
---@return string|nil, integer|nil, string|nil
local function resolve_source_location(km)
  if type(km.callback) == 'function' then
    local info = debug.getinfo(km.callback, 'Sl')
    if info then
      local lnum = (info.linedefined and info.linedefined > 0) and info.linedefined or 1
      local src = info.source or ''
      if src:sub(1, 1) == '@' then
        local raw = src:sub(2)
        local st = uv.fs_stat(raw)
        if st and st.type == 'file' then
          return raw, lnum, raw
        end
        local rt_path = resolve_runtime_lua(raw)
        if rt_path then
          return rt_path, lnum, rt_path
        end
      end
      local short = (info.short_src and info.short_src ~= '') and info.short_src or src
      if short ~= '' then
        return nil, lnum, short
      end
    end
    return nil, nil, nil
  end

  if km.sid and km.sid > 0 then
    local sinfo = vim.fn.getscriptinfo({ sid = km.sid })[1]
    if sinfo and sinfo.name and sinfo.name ~= '' then
      local st = uv.fs_stat(sinfo.name)
      if st and st.type == 'file' then
        return sinfo.name, (km.lnum and km.lnum > 0 and km.lnum or 1), sinfo.name
      end
      return nil, (km.lnum and km.lnum > 0 and km.lnum or nil), sinfo.name
    end
  end

  return nil, nil, nil
end

---@param title string
---@param count integer
---@param hl_group string
---@return table
local function build_section_header(title, count, hl_group)
  local count_str = string.format(' (%d) ', count)
  local rule_len = math.max(4, 48 - #title - #count_str)
  return {
    { '── ', 'MyFinderSectionRule' },
    { title, hl_group },
    { count_str, 'MyFinderCounter' },
    { string.rep('─', rule_len), 'MyFinderSectionRule' },
  }
end

---@param km table
---@param is_buf boolean
---@return table
local function build_entry(km, is_buf)
  local raw_mode = km.mode or ' '
  local mmeta = MODE_META[raw_mode] or { tag = raw_mode .. ' ', label = raw_mode, order = 99, hl = 'Normal' }
  local lhs_display = format_lhs(km.lhs or '')
  local rhs_clean = sanitize_inline(km.rhs or '')
  local desc = sanitize_inline(km.desc or '')
  local is_plug = vim.startswith(lhs_display, '<Plug>') or vim.startswith(lhs_display, '<SNR>')
  local path, lnum, short_src = resolve_source_location(km)

  local scope_ch = is_buf and 'B' or ' '
  local lhs_w = vim.fn.strdisplaywidth(lhs_display)
  local pad_spaces = math.max(0, 16 - lhs_w)
  local lhs_padded = lhs_display .. string.rep(' ', pad_spaces) .. '  '

  local prefix = mmeta.tag .. ' ' .. scope_ch .. ' ' .. lhs_padded
  local hls = {
    { 0, #mmeta.tag, mmeta.hl },
  }
  local scope_start = #mmeta.tag + 1
  local scope_end = scope_start + #scope_ch
  if is_buf then
    table.insert(hls, { scope_start, scope_end, 'DiagnosticInfo' })
  end
  local lhs_start = scope_end + 1
  local lhs_end = lhs_start + #lhs_display
  if lhs_end > lhs_start then
    table.insert(hls, { lhs_start, lhs_end, 'Special' })
  end

  local body
  if desc ~= '' then
    body = desc
    if rhs_clean ~= '' and rhs_clean ~= desc then
      local sec_start = #prefix + #body + 2
      body = body .. '  ' .. rhs_clean
      local sec_end = #prefix + #body
      table.insert(hls, { sec_start, sec_end, 'Comment' })
    end
  elseif rhs_clean ~= '' then
    body = rhs_clean
    table.insert(hls, { #prefix, #prefix + #body, 'Comment' })
  else
    if path then
      body = string.format('<Lua: %s:%d>', format_short_path(path), lnum or 1)
    elseif short_src and short_src ~= '' then
      body = lnum and string.format('<Lua: %s:%d>', short_src, lnum) or ('<Lua: ' .. short_src .. '>')
    else
      body = '<Lua function>'
    end
    table.insert(hls, { #prefix, #prefix + #body, 'Comment' })
  end

  local display = prefix .. body
  return {
    id = string.format('%s:%s:%s', is_buf and 'buf' or 'glb', raw_mode, km.lhs or ''),
    mode = raw_mode,
    mode_order = mmeta.order,
    mode_label = mmeta.label,
    is_buf = is_buf,
    is_plug = is_plug,
    lhs_raw = km.lhs or '',
    lhsraw = km.lhsraw,
    lhs_display = lhs_display,
    rhs = rhs_clean,
    desc = desc,
    callback = km.callback,
    expr = km.expr == 1,
    silent = km.silent == 1,
    noremap = km.noremap == 1,
    nowait = km.nowait == 1,
    path = path,
    lnum = lnum,
    short_src = short_src,
    display = display,
    highlights = hls,
    match_text = display,
    match_offset = 0,
  }
end

---@param origin_buf integer|nil
---@return table[]
local function collect_keymaps(origin_buf)
  local entries = {}

  if origin_buf and vim.api.nvim_buf_is_valid(origin_buf) then
    local seen_buf = {}
    for _, m in ipairs(COLLECT_MODES) do
      for _, km in ipairs(vim.api.nvim_buf_get_keymap(origin_buf, m)) do
        local key = (km.mode or '') .. '\0' .. (km.lhs or '')
        if not seen_buf[key] then
          seen_buf[key] = true
          entries[#entries + 1] = build_entry(km, true)
        end
      end
    end
  end

  local seen_global = {}
  for _, m in ipairs(COLLECT_MODES) do
    for _, km in ipairs(vim.api.nvim_get_keymap(m)) do
      local key = (km.mode or '') .. '\0' .. (km.lhs or '')
      if not seen_global[key] then
        seen_global[key] = true
        entries[#entries + 1] = build_entry(km, false)
      end
    end
  end

  table.sort(entries, function(a, b)
    if a.is_buf ~= b.is_buf then
      return a.is_buf
    end
    if a.mode_order ~= b.mode_order then
      return a.mode_order < b.mode_order
    end
    local al = a.lhs_display:lower()
    local bl = b.lhs_display:lower()
    if al ~= bl then
      return al < bl
    end
    if a.lhs_display ~= b.lhs_display then
      return a.lhs_display < b.lhs_display
    end
    return a.id < b.id
  end)

  return entries
end

---@param entry table
---@param filter string
---@return boolean
local function matches_mode_filter(entry, filter)
  if filter == 'all' then
    return true
  elseif filter == 'buf' then
    return entry.is_buf
  elseif filter == 'n' then
    return entry.mode == 'n' or entry.mode == ' '
  elseif filter == 'i' then
    return entry.mode == 'i' or entry.mode == '!'
  elseif filter == 'v' then
    return entry.mode == 'v' or entry.mode == 'x' or entry.mode == 's' or entry.mode == ' '
  elseif filter == 'c' then
    return entry.mode == 'c' or entry.mode == '!'
  elseif filter == 't' then
    return entry.mode == 't'
  elseif filter == 'o' then
    return entry.mode == 'o' or entry.mode == ' '
  end
  return true
end

---@param mode_filter string
---@param show_plug boolean
---@return string
local function prompt_for_state(mode_filter, show_plug)
  local tags = {}
  if mode_filter ~= 'all' then
    tags[#tags + 1] = mode_filter
  end
  if show_plug then
    tags[#tags + 1] = '+plug'
  end
  if #tags == 0 then
    return 'keymaps> '
  end
  return string.format('keymaps [%s]> ', table.concat(tags, ' '))
end

---@param ctx table
local function rebuild_filtered(ctx)
  local entries = {}
  local match_texts = {}
  for _, entry in ipairs(ctx.all_entries or {}) do
    if (ctx.show_plug or not entry.is_plug) and matches_mode_filter(entry, ctx.mode_filter) then
      entries[#entries + 1] = entry
      match_texts[#match_texts + 1] = entry.match_text
    end
  end
  ctx.entries = entries
  ctx.match_texts = match_texts
  ctx.prompt = prompt_for_state(ctx.mode_filter, ctx.show_plug)
  if type(ctx.opts) == 'table' then
    ctx.opts.mode = ctx.mode_filter
    ctx.opts.show_plug = ctx.show_plug
  end
end

---@param it table|nil
---@param cmd string|nil
---@param ctx table
local function open_definition(it, cmd, ctx)
  if not it or not it.path or it.path == '' then
    vim.notify('Definition location unavailable for keymap: ' .. ((it and it.lhs_display) or ''), vim.log.levels.INFO)
    return
  end
  actions.open_files({
    {
      path = it.path,
      lnum = it.lnum or 1,
      col = 0,
    },
  }, cmd or 'edit', ctx)
end

---@param it table|nil
---@param ctx table
local function execute_keymap(it, ctx)
  if not it then
    return
  end
  local origin_win = ctx and ctx.origin_win
  vim.schedule(function()
    if origin_win and vim.api.nvim_win_is_valid(origin_win) then
      pcall(vim.api.nvim_set_current_win, origin_win)
    end
    if type(it.callback) == 'function' and not it.expr then
      local ok, err = pcall(it.callback)
      if not ok then
        vim.notify('Keymap callback error: ' .. tostring(err), vim.log.levels.ERROR)
      end
      return
    end
    local seq = it.lhsraw
    if not seq or seq == '' then
      seq = vim.api.nvim_replace_termcodes(it.lhs_raw or '', true, false, true)
    end
    if seq and seq ~= '' then
      vim.api.nvim_feedkeys(seq, 'm', false)
    end
  end)
end

---@param item table
---@return string[], table[]
local function build_metadata_preview(item)
  local lines = {}
  local hls = {}

  local function add_line(text)
    local row = #lines
    lines[row + 1] = text
    return row
  end

  local title = 'Keymap Details'
  local r0 = add_line(title)
  table.insert(hls, { row = r0, col_start = 0, col_end = #title, hl_group = 'Title' })

  local rule = string.rep('─', 44)
  local r1 = add_line(rule)
  table.insert(hls, { row = r1, col_start = 0, col_end = #rule, hl_group = 'MyFinderSectionRule' })

  local function add_field(label, value, val_hl)
    local prefix = string.format('%-8s: ', label)
    local line = prefix .. value
    local r = add_line(line)
    table.insert(hls, { row = r, col_start = 0, col_end = #prefix, hl_group = 'Identifier' })
    if val_hl and #value > 0 then
      table.insert(hls, { row = r, col_start = #prefix, col_end = #line, hl_group = val_hl })
    end
  end

  add_field('Mode', string.format('%s (%s)', item.mode_label or item.mode, item.mode))
  add_field('Scope', item.is_buf and 'Buffer-local' or 'Global', item.is_buf and 'DiagnosticInfo' or nil)
  add_field('LHS', item.lhs_display or '', 'Special')
  if item.desc and item.desc ~= '' then
    add_field('Desc', item.desc)
  end
  if item.rhs and item.rhs ~= '' then
    add_field('RHS', item.rhs, 'String')
  end
  if item.path then
    add_field('Source', string.format('%s:%d', item.path, item.lnum or 1), 'Comment')
  elseif item.short_src and item.short_src ~= '' then
    local src_str = item.lnum and string.format('%s:%d', item.short_src, item.lnum) or item.short_src
    add_field('Source', src_str, 'Comment')
  elseif type(item.callback) == 'function' then
    add_field('Source', '<Lua callback>', 'Comment')
  end

  local flags = {}
  if item.noremap then
    flags[#flags + 1] = 'noremap'
  end
  if item.silent then
    flags[#flags + 1] = 'silent'
  end
  if item.expr then
    flags[#flags + 1] = 'expr'
  end
  if item.nowait then
    flags[#flags + 1] = 'nowait'
  end
  add_field('Flags', #flags > 0 and table.concat(flags, ', ') or '(none)', 'Comment')

  return lines, hls
end

---@param source_opts? table
---@return table
function M.new(source_opts)
  local init_mode = normalize_mode_filter(source_opts and source_opts.mode)
  local init_plug = (source_opts and source_opts.show_plug == true) or false

  local function switch_mode_action(target_mode)
    return {
      allow_empty = true,
      desc = 'Filter keymaps by mode: ' .. target_mode,
      fn = function(_, ctx)
        ctx.mode_filter = normalize_mode_filter(target_mode)
        rebuild_filtered(ctx)
        ctx.refresh({ preserve_cursor = false, force_preview = true })
        return 'keep_open'
      end,
    }
  end

  return {
    name = 'keymaps',
    title = 'Keymaps',
    prompt = prompt_for_state(init_mode, init_plug),
    show_preview = true,
    allow_preview = true,
    builtin_actions = { 'open', 'vsplit', 'split', 'tabedit' },
    empty_hint = '  (no keymaps)',
    no_match_hint = '  (no matching keymaps)',

    prepare = function(base_ctx, opts)
      local mode_filter = normalize_mode_filter((opts and opts.mode) or init_mode)
      local show_plug = init_plug
      if opts and opts.show_plug ~= nil then
        show_plug = opts.show_plug == true
      end
      local ctx_extra = {
        all_entries = collect_keymaps(base_ctx.origin_buf),
        mode_filter = mode_filter,
        show_plug = show_plug,
        opts = base_ctx.opts,
      }
      rebuild_filtered(ctx_extra)
      return ctx_extra
    end,

    search = function(query, ctx)
      local res = backend.fuzzy_match_list(query, ctx.match_texts or {}, { limit = 300 })
      local items = {}
      local is_empty = vim.trim(query or '') == ''

      local buf_count = 0
      local glb_count = 0
      if is_empty then
        for _, m in ipairs(res.items or {}) do
          local src = ctx.entries[m.idx]
          if src then
            if src.is_buf then
              buf_count = buf_count + 1
            else
              glb_count = glb_count + 1
            end
          end
        end
      end

      local seen_buf_hdr = false
      local seen_glb_hdr = false
      for _, m in ipairs(res.items or {}) do
        local src = ctx.entries[m.idx]
        if src then
          local virt_lines_above = nil
          if is_empty then
            if src.is_buf and not seen_buf_hdr then
              seen_buf_hdr = true
              virt_lines_above = { build_section_header('Buffer-local', buf_count, 'DiagnosticInfo') }
            elseif not src.is_buf and not seen_glb_hdr then
              seen_glb_hdr = true
              virt_lines_above = { build_section_header('Global', glb_count, 'MyFinderFileHeader') }
            end
          end
          items[#items + 1] = vim.tbl_extend('force', src, {
            match_indices = m.match_indices,
            virt_lines_above = virt_lines_above,
          })
        end
      end

      return {
        items = items,
        total_matched = res.total_matched or #items,
        total_items = res.total_items or #ctx.entries,
        scanning = false,
      }
    end,

    preview = function(item, pctx, cb)
      if item.path and item.path ~= '' then
        pctx.preview_file(item.path, item.lnum or 1)
        return
      end
      local lines, hls = build_metadata_preview(item)
      cb(lines, {
        skip_ts = true,
        highlights = hls,
      })
    end,

    on_select = function(targets, cmd, ctx)
      local it = targets[1]
      if not it then
        return
      end
      if cmd ~= 'edit' then
        open_definition(it, cmd, ctx)
        return
      end
      if (it.mode == 'n' or it.mode == ' ') and not it.is_plug then
        execute_keymap(it, ctx)
      elseif it.path and it.path ~= '' then
        open_definition(it, 'edit', ctx)
      else
        vim.notify('Keymap is not executable directly in Normal mode: ' .. (it.lhs_display or ''), vim.log.levels.INFO)
      end
    end,

    keymaps = {
      ['<C-g>'] = {
        action = 'cycle_mode',
        desc = 'Finder keymaps: cycle mode/scope',
      },
      m = {
        action = 'cycle_mode',
        desc = 'Finder keymaps: cycle mode/scope',
      },
      P = {
        action = 'toggle_plug',
        desc = 'Finder keymaps: toggle <Plug>/<SNR> mappings',
      },
      g = {
        action = 'goto_def',
        desc = 'Finder keymaps: go to Lua definition',
      },
      ['<C-r>'] = {
        action = 'exec_now',
        desc = 'Finder keymaps: execute mapping',
      },
      y = {
        action = 'yank_lhs',
        desc = 'Finder keymaps: yank LHS',
      },
    },

    filter_keymaps = {
      ['<C-g>'] = {
        mode = { 'i', 'n' },
        action = 'cycle_mode',
        desc = 'Finder keymaps: cycle mode/scope',
      },
    },

    actions = {
      cycle_mode = {
        allow_empty = true,
        desc = 'Cycle keymap mode filter (' .. table.concat(MODE_FILTER_ORDER, ' -> ') .. ')',
        fn = function(_, ctx)
          ctx.mode_filter = NEXT_MODE_FILTER[normalize_mode_filter(ctx.mode_filter)] or 'all'
          rebuild_filtered(ctx)
          ctx.refresh({ preserve_cursor = false, force_preview = true })
          return 'keep_open'
        end,
      },
      mode_all = switch_mode_action('all'),
      mode_n = switch_mode_action('n'),
      mode_i = switch_mode_action('i'),
      mode_v = switch_mode_action('v'),
      mode_c = switch_mode_action('c'),
      mode_t = switch_mode_action('t'),
      mode_o = switch_mode_action('o'),
      mode_buf = switch_mode_action('buf'),
      toggle_plug = {
        allow_empty = true,
        desc = 'Toggle <Plug>/<SNR> mappings visibility',
        fn = function(_, ctx)
          ctx.show_plug = not ctx.show_plug
          rebuild_filtered(ctx)
          ctx.refresh({ preserve_cursor = true, force_preview = true })
          return 'keep_open'
        end,
      },
      goto_def = function(targets, ctx)
        local it = targets[1]
        if not it or not it.path or it.path == '' then
          vim.notify('Definition location unavailable for keymap: ' .. ((it and it.lhs_display) or ''), vim.log.levels.INFO)
          return 'keep_open'
        end
        ctx.close()
        open_definition(it, 'edit', ctx)
      end,
      exec_now = function(targets, ctx)
        local it = targets[1]
        if not it then
          return 'keep_open'
        end
        ctx.close()
        execute_keymap(it, ctx)
      end,
      yank_lhs = function(targets)
        local it = targets[1]
        if it and it.lhs_display then
          pcall(vim.fn.setreg, '"', it.lhs_display)
          pcall(vim.fn.setreg, '+', it.lhs_display)
          vim.notify('Yanked keymap: ' .. it.lhs_display, vim.log.levels.INFO)
        end
        return 'keep_open'
      end,
    },
  }
end

return M
