local backend = require('my.finder.backend')

local uv = vim.uv or vim.loop

local M = {}

local MAX_DIRS = 20000
local LIMIT = 200
local PREVIEW_MAX_ENTRIES = 300

local FALLBACK_SKIP_DIRS = {
  node_modules = true,
  __pycache__ = true,
}

---@param dir string|nil
---@return string
local function normalize_dir(dir)
  local p = vim.fn.fnamemodify(dir or vim.fn.getcwd(), ':p')
  if #p > 1 and p:sub(-1) == '/' then
    p = p:sub(1, -2)
  end
  return p
end

---@param base_dir string
---@param rel_dirs string[]
---@return table[], string[]
local function build_entries(base_dir, rel_dirs)
  local seen = {}
  local unique = {}
  for _, rel in ipairs(rel_dirs) do
    if rel ~= '' and not seen[rel] then
      seen[rel] = true
      unique[#unique + 1] = rel
    end
  end
  table.sort(unique)

  local entries = {}
  local match_texts = {}
  for _, rel in ipairs(unique) do
    local full = vim.fs.joinpath(base_dir, rel)
    local display = rel .. '/'
    entries[#entries + 1] = {
      id = full,
      path = full,
      rel_path = rel,
      display = display,
      highlights = { { 0, #display, 'MyFinderTreeDir' } },
      match_offset = 0,
    }
    match_texts[#match_texts + 1] = display
  end
  return entries, match_texts
end

---@param ctx table
local function scan_lua_async(ctx)
  local queue = { '' }
  local qhead = 1
  local rel_dirs = {}

  local function step()
    if ctx.cancelled then
      return
    end

    local processed = 0
    while qhead <= #queue and processed < 100 and #rel_dirs < MAX_DIRS do
      local rel_prefix = queue[qhead]
      qhead = qhead + 1
      processed = processed + 1

      local full_dir = (rel_prefix == '') and ctx.dir or vim.fs.joinpath(ctx.dir, rel_prefix)
      local handle = uv.fs_scandir(full_dir)
      if handle then
        while #rel_dirs < MAX_DIRS do
          local name, typ = uv.fs_scandir_next(handle)
          if not name then
            break
          end
          if not vim.startswith(name, '.') and not FALLBACK_SKIP_DIRS[name] and typ == 'directory' then
            local child_full = vim.fs.joinpath(full_dir, name)
            if not uv.fs_stat(vim.fs.joinpath(child_full, 'CACHEDIR.TAG')) then
              local child_rel = (rel_prefix == '') and name or (rel_prefix .. '/' .. name)
              rel_dirs[#rel_dirs + 1] = child_rel
              queue[#queue + 1] = child_rel
            end
          end
        end
      end
    end

    if qhead > #queue or #rel_dirs >= MAX_DIRS then
      if ctx.cancelled then
        return
      end
      local entries, match_texts = build_entries(ctx.dir, rel_dirs)
      ctx.entries = entries
      ctx.match_texts = match_texts
      ctx.scanning = false
      ctx.refresh({ preserve_cursor = true, force_preview = true })
      return
    end

    vim.schedule(step)
  end

  vim.schedule(step)
end

---@param ctx table
local function start_scan(ctx)
  if vim.fn.executable('fd') == 1 then
    local ok, proc = pcall(vim.system, { 'fd', '--type', 'd', '--color', 'never' }, {
      cwd = ctx.dir,
      text = true,
    }, function(res)
      vim.schedule(function()
        ctx.scan_proc = nil
        if ctx.cancelled then
          return
        end
        if res.code == 0 then
          local rel_dirs = {}
          for line in (res.stdout or ''):gmatch('[^\r\n]+') do
            local clean = line:gsub('^%./', ''):gsub('/+$', '')
            if clean ~= '' and clean ~= '.' then
              rel_dirs[#rel_dirs + 1] = clean
              if #rel_dirs >= MAX_DIRS then
                break
              end
            end
          end
          local entries, match_texts = build_entries(ctx.dir, rel_dirs)
          ctx.entries = entries
          ctx.match_texts = match_texts
          ctx.scanning = false
          ctx.refresh({ preserve_cursor = true, force_preview = true })
        else
          scan_lua_async(ctx)
        end
      end)
    end)

    if ok and proc then
      ctx.scan_proc = proc
      return
    end
  end

  scan_lua_async(ctx)
end

---@param path string
---@param open_cmd 'edit'|'vsplit'|'split'|'tabedit'
local function open_dir(path, open_cmd)
  pcall(vim.cmd, "normal! m'")
  vim.api.nvim_cmd({
    cmd = open_cmd,
    args = { path },
    magic = { file = false, bar = false },
  }, {})
end

---@param source_opts? table
---@return table
function M.new(source_opts)
  source_opts = source_opts or {}

  return {
    name = source_opts.name or 'dirs',
    title = source_opts.title or 'Dirs',
    prompt = 'dir> ',
    show_preview = true,
    allow_preview = true,
    poll_scan = true,
    builtin_actions = { 'open', 'vsplit', 'split', 'tabedit' },
    empty_hint = '  (no subdirectories)',

    prepare = function(ctx, opts)
      local raw_dir = (opts and opts.dir) or source_opts.dir or vim.fn.getcwd()
      local target_dir = normalize_dir(raw_dir)
      local canon, err = backend.ensure_dir(target_dir)
      local use_fff = (err == nil and canon ~= nil and backend.is_available())
      local dir = (use_fff and canon) or target_dir

      local current_file = nil
      if ctx.origin_path and ctx.origin_path ~= '' then
        local norm_origin = vim.fs.normalize(ctx.origin_path)
        local norm_dir = vim.fs.normalize(dir)
        if norm_origin:sub(1, #norm_dir + 1) == norm_dir .. '/' then
          current_file = norm_origin:sub(#norm_dir + 2)
        end
      end

      return {
        dir = dir,
        current_file = current_file,
        use_fff = use_fff,
        entries = {},
        match_texts = {},
        scanning = true,
        scan_started = false,
        cancelled = false,
        scan_proc = nil,
      }
    end,

    search = function(query, ctx)
      if ctx.use_fff then
        local res = backend.search_dirs(ctx.dir, query, {
          limit = LIMIT,
          current_file = ctx.current_file,
        })
        if res then
          local items = {}
          for _, it in ipairs(res.items or {}) do
            local display = (it.rel_path or '') .. '/'
            items[#items + 1] = {
              id = it.path,
              path = it.path,
              rel_path = it.rel_path,
              display = display,
              highlights = { { 0, #display, 'MyFinderTreeDir' } },
              match_indices = it.match_indices,
              match_offset = 0,
            }
          end
          return {
            items = items,
            total_matched = res.total_matched or #items,
            total_items = res.total_dirs or #items,
            scanning = res.scanning == true,
          }
        end
        ctx.use_fff = false
      end

      if not ctx.scan_started then
        ctx.scan_started = true
        start_scan(ctx)
      end

      local res = backend.fuzzy_match_list(query, ctx.match_texts or {}, { limit = LIMIT })
      local items = {}
      for _, m in ipairs(res.items or {}) do
        local src = ctx.entries[m.idx]
        if src then
          items[#items + 1] = vim.tbl_extend('force', src, {
            match_indices = m.match_indices,
          })
        end
      end
      return {
        items = items,
        total_matched = res.total_matched or #items,
        total_items = res.total_items or #ctx.entries,
        scanning = ctx.scanning == true,
      }
    end,

    preview = function(item, _pctx, cb)
      if not item or not item.path or item.path == '' then
        cb('(no preview)')
        return
      end

      local handle = uv.fs_scandir(item.path)
      if not handle then
        cb('(cannot open directory)')
        return
      end

      local children = {}
      while true do
        local name, typ = uv.fs_scandir_next(handle)
        if not name then
          break
        end
        local is_dir = (typ == 'directory')
          or (typ == 'link' and vim.fn.isdirectory(vim.fs.joinpath(item.path, name)) == 1)
        children[#children + 1] = { name = name, is_dir = is_dir }
      end

      table.sort(children, function(a, b)
        if a.is_dir ~= b.is_dir then
          return a.is_dir
        end
        return a.name < b.name
      end)

      if #children == 0 then
        cb({ '(empty directory)' }, {
          skip_ts = true,
          highlights = { { row = 0, col_start = 0, col_end = -1, hl_group = 'Comment' } },
        })
        return
      end

      local lines = {}
      local highlights = {}
      local count = math.min(#children, PREVIEW_MAX_ENTRIES)
      for i = 1, count do
        local c = children[i]
        if c.is_dir then
          lines[i] = c.name .. '/'
          highlights[#highlights + 1] = {
            row = i - 1,
            col_start = 0,
            col_end = -1,
            hl_group = 'Directory',
          }
        else
          lines[i] = c.name
        end
      end

      if #children > PREVIEW_MAX_ENTRIES then
        lines[#lines + 1] = string.format('... (+%d more)', #children - PREVIEW_MAX_ENTRIES)
        highlights[#highlights + 1] = {
          row = #lines - 1,
          col_start = 0,
          col_end = -1,
          hl_group = 'Comment',
        }
      end

      cb(lines, {
        skip_ts = true,
        highlights = highlights,
      })
    end,

    on_select = function(targets, cmd, ctx)
      if ctx and ctx.origin_win and vim.api.nvim_win_is_valid(ctx.origin_win) then
        pcall(vim.api.nvim_set_current_win, ctx.origin_win)
      end

      if cmd == 'edit' then
        local first = targets[1]
        if first and first.path and first.path ~= '' then
          open_dir(first.path, 'edit')
        end
        return
      end

      for _, it in ipairs(targets) do
        if it.path and it.path ~= '' then
          open_dir(it.path, cmd)
        end
      end
    end,

    on_close = function(ctx)
      ctx.cancelled = true
      if ctx.scan_proc then
        pcall(function()
          ctx.scan_proc:kill('sigterm')
        end)
        ctx.scan_proc = nil
      end
    end,
  }
end

return M
