local backend = require('my.finder.backend')
local dirs_source = require('my.finder.sources.dirs')

local M = {}

local LIMIT = 200

---@param stdout string|nil
---@return table[], string[]
local function parse_query_output(stdout)
  local entries = {}
  local match_texts = {}
  if not stdout or stdout == '' then
    return entries, match_texts
  end

  for line in stdout:gmatch('[^\r\n]+') do
    local score_s, raw_path = line:match('^%s*([%d%.]+)%s+(.+)$')
    if raw_path then
      local path = raw_path:gsub('\r+$', '')
      local score = tonumber(score_s) or 0
      local score_str = string.format('%6.1f ', score)
      local label = vim.fn.fnamemodify(path, ':~')
      if label ~= '/' and not vim.endswith(label, '/') then
        label = label .. '/'
      end
      local display = score_str .. label
      local hls = {
        { 0, #score_str - 1, 'Number' },
        { #score_str, #display, 'MyFinderTreeDir' },
      }
      entries[#entries + 1] = {
        id = path,
        path = path,
        score = score,
        display = display,
        highlights = hls,
        match_offset = #score_str,
      }
      match_texts[#match_texts + 1] = label
    end
  end

  return entries, match_texts
end

---@param ctx table
local function load_entries(ctx)
  if ctx.scan_proc then
    pcall(function()
      ctx.scan_proc:kill('sigterm')
    end)
    ctx.scan_proc = nil
  end

  if vim.fn.executable('zoxide') ~= 1 then
    ctx.entries = {}
    ctx.match_texts = {}
    ctx.scanning = false
    ctx.empty_hint = '  (zoxide not found in PATH)'
    ctx.refresh({ preserve_cursor = true, force_preview = true })
    return
  end

  ctx.scanning = true
  local ok, proc = pcall(vim.system, { 'zoxide', 'query', '-ls' }, { text = true }, function(res)
    vim.schedule(function()
      ctx.scan_proc = nil
      if ctx.cancelled then
        return
      end
      if res.code == 0 then
        local entries, match_texts = parse_query_output(res.stdout)
        ctx.entries = entries
        ctx.match_texts = match_texts
      else
        ctx.entries = {}
        ctx.match_texts = {}
      end
      ctx.scanning = false
      ctx.refresh({ preserve_cursor = true, force_preview = true })
    end)
  end)

  if ok and proc then
    ctx.scan_proc = proc
  else
    ctx.entries = {}
    ctx.match_texts = {}
    ctx.scanning = false
    ctx.refresh({ preserve_cursor = true, force_preview = true })
  end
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
  if open_cmd == 'tabedit' then
    vim.api.nvim_cmd({
      cmd = 'tcd',
      args = { path },
      magic = { file = false, bar = false },
    }, {})
  end
end

---@param source_opts? table
---@return table
function M.new(source_opts)
  source_opts = source_opts or {}

  return {
    name = source_opts.name or 'zoxide',
    title = source_opts.title or 'Zoxide',
    prompt = 'z> ',
    show_preview = true,
    allow_preview = true,
    poll_scan = true,
    builtin_actions = { 'open', 'vsplit', 'split', 'tabedit' },
    empty_hint = '  (no zoxide entries)',

    prepare = function()
      return {
        entries = {},
        match_texts = {},
        scanning = true,
        scan_started = false,
        cancelled = false,
        scan_proc = nil,
      }
    end,

    search = function(query, ctx)
      if not ctx.scan_started then
        ctx.scan_started = true
        load_entries(ctx)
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

    preview = dirs_source.preview_dir,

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

    keymaps = {
      C = {
        action = 'tcd',
        desc = 'Finder zoxide: tcd to directory',
      },
      f = {
        action = 'find_files',
        desc = 'Finder zoxide: find files in directory',
      },
      g = {
        action = 'live_grep',
        desc = 'Finder zoxide: live grep in directory',
      },
      d = {
        action = 'remove_entry',
        desc = 'Finder zoxide: remove from database',
      },
    },

    actions = {
      tcd = function(targets, ctx)
        local target = targets[1]
        if not target or not target.path or target.path == '' then
          return
        end
        ctx.close()
        if ctx.origin_win and vim.api.nvim_win_is_valid(ctx.origin_win) then
          pcall(vim.api.nvim_set_current_win, ctx.origin_win)
        end
        vim.api.nvim_cmd({
          cmd = 'tcd',
          args = { target.path },
          magic = { file = false, bar = false },
        }, {})
        vim.notify('Zoxide: tcd ' .. vim.fn.fnamemodify(target.path, ':~'), vim.log.levels.INFO)
      end,

      find_files = function(targets, ctx)
        local target = targets[1]
        if not target or not target.path or target.path == '' then
          return
        end
        ctx.close()
        vim.schedule(function()
          require('my.finder').files_in_dir(target.path)
        end)
      end,

      live_grep = function(targets, ctx)
        local target = targets[1]
        if not target or not target.path or target.path == '' then
          return
        end
        ctx.close()
        vim.schedule(function()
          require('my.finder').live_grep({ dir = target.path })
        end)
      end,

      remove_entry = function(targets, ctx)
        local removed = {}
        local removed_ids = {}
        for _, it in ipairs(targets) do
          if it.path and it.path ~= '' then
            local ok, res = pcall(function()
              return vim.system({ 'zoxide', 'remove', '--', it.path }, { text = true }):wait()
            end)
            if ok and res and res.code == 0 then
              removed[it.id] = true
              removed_ids[#removed_ids + 1] = it.id
            end
          end
        end

        if #removed_ids > 0 then
          ctx.clear_marks(removed_ids)
          local new_entries = {}
          local new_match_texts = {}
          for i, entry in ipairs(ctx.entries or {}) do
            if not removed[entry.id] then
              new_entries[#new_entries + 1] = entry
              new_match_texts[#new_match_texts + 1] = ctx.match_texts[i]
            end
          end
          ctx.entries = new_entries
          ctx.match_texts = new_match_texts
          ctx.refresh(true)
        end
        return 'keep_open'
      end,
    },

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
