local backend = require('my.finder.backend')
local store = require('my.term.store')
local term = require('my.term')

local M = {}

local function collect_terminals()
  local list = store.list()
  local cur_term = store.get_current()
  local entries = {}
  local match_texts = {}

  for _, entry in ipairs(list) do
    local is_cur = (cur_term and cur_term.id == entry.id)
    local cur_mark = is_cur and '*' or ' '
    local status_icon = entry.running and '●' or ((entry.exit_code == 0) and '✓' or '✗')
    local prefix = string.format('%3d %s %s ', entry.id, cur_mark, status_icon)

    local name = store.display_name(entry)
    local cwd_short = entry.cwd and vim.fn.fnamemodify(entry.cwd, ':~') or ''
    local label = cwd_short ~= '' and string.format('%s  %s', name, cwd_short) or name

    local tabs = store.find_tabs_for_buf(entry.buf)
    local tabs_suffix = (#tabs > 0) and ('  [T' .. table.concat(tabs, ',') .. ']') or ''

    local display = prefix .. label .. tabs_suffix

    local hls = {
      { 0, 3, 'Number' },
    }
    if is_cur then
      hls[#hls + 1] = { 4, 5, 'Special' }
    end
    local icon_start = 6
    local icon_end = icon_start + #status_icon
    local icon_hl = entry.running and 'DiagnosticOk' or ((entry.exit_code == 0) and 'DiagnosticOk' or 'DiagnosticError')
    hls[#hls + 1] = { icon_start, icon_end, icon_hl }

    if tabs_suffix ~= '' then
      local tab_start = #prefix + #label
      hls[#hls + 1] = { tab_start, #display, 'Comment' }
    end

    entries[#entries + 1] = {
      id = 'term:' .. tostring(entry.id),
      term_id = entry.id,
      bufnr = entry.buf,
      display = display,
      highlights = hls,
      match_offset = #prefix,
    }
    match_texts[#match_texts + 1] = label
  end

  return entries, match_texts
end

function M.new()
  return {
    name = 'terminals',
    title = 'Terminals',
    prompt = 'term> ',
    show_preview = true,
    allow_preview = true,
    no_resume = true,
    builtin_actions = { 'open', 'vsplit', 'split', 'tabedit' },
    empty_hint = '  (no terminals — press n to create)',

    prepare = function(_ctx)
      local entries, match_texts = collect_terminals()
      return {
        entries = entries,
        match_texts = match_texts,
      }
    end,

    search = function(query, ctx)
      local res = backend.fuzzy_match_list(query, ctx.match_texts or {}, { limit = 200 })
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
        scanning = false,
      }
    end,

    preview = function(item, _pctx, cb)
      if not item or not item.bufnr or not vim.api.nvim_buf_is_valid(item.bufnr) then
        cb('(terminal closed)')
        return
      end
      local total = vim.api.nvim_buf_line_count(item.bufnr)
      local start_0 = math.max(0, total - 300)
      local lines = vim.api.nvim_buf_get_lines(item.bufnr, start_0, total, false)
      while #lines > 0 and lines[#lines] == '' do
        table.remove(lines, #lines)
      end
      if #lines == 0 then
        lines = { '(empty terminal)' }
      end
      cb(lines, {
        lnum = #lines,
        skip_ts = true,
      })
    end,

    on_select = function(targets, cmd, _ctx)
      local open_opts
      if cmd == 'vsplit' then
        open_opts = { layout = 'vertical', force_new_win = true, allow_current_if_empty = false }
      elseif cmd == 'split' then
        open_opts = { layout = 'horizontal', force_new_win = true, allow_current_if_empty = false }
      elseif cmd == 'tabedit' then
        open_opts = { layout = 'tab' }
      else
        open_opts = { layout = 'auto' }
      end

      for _, it in ipairs(targets) do
        if it.term_id then
          term.open(it.term_id, open_opts)
        end
      end
    end,

    keymaps = {
      f = {
        action = 'open_float',
        desc = 'Finder terminals: open in float',
      },
      d = {
        action = 'delete_term',
        desc = 'Finder terminals: kill terminal',
      },
      r = {
        action = 'rename_term',
        desc = 'Finder terminals: rename terminal',
      },
      n = {
        action = 'new_term',
        desc = 'Finder terminals: new terminal',
      },
    },

    actions = {
      open_float = function(targets, ctx)
        local target = targets[1]
        if not target or not target.term_id then
          return
        end
        ctx.close()
        term.open(target.term_id, { layout = 'float' })
      end,

      delete_term = function(targets, ctx)
        local deleted_ids = {}
        for _, it in ipairs(targets) do
          if it.term_id then
            term.kill(it.term_id)
            deleted_ids[#deleted_ids + 1] = it.id
          end
        end
        if #deleted_ids > 0 then
          ctx.clear_marks(deleted_ids)
        end
        local entries, match_texts = collect_terminals()
        ctx.entries = entries
        ctx.match_texts = match_texts
        ctx.refresh(true)
        return 'keep_open'
      end,

      rename_term = function(targets, ctx)
        local target = targets[1]
        if not target or not target.term_id then
          return 'keep_open'
        end
        local entry = store.get(target.term_id)
        if not entry then
          return 'keep_open'
        end
        ctx.with_prompt(function(restore)
          vim.ui.input({
            prompt = 'Terminal name: ',
            default = entry.name or '',
          }, function(input)
            restore()
            if input ~= nil then
              term.rename(entry.id, input)
              local entries, match_texts = collect_terminals()
              ctx.entries = entries
              ctx.match_texts = match_texts
              ctx.refresh(true)
            end
          end)
        end, true)
        return 'keep_open'
      end,

      new_term = {
        allow_empty = true,
        desc = 'Create and open a new terminal',
        fn = function(_targets, ctx)
          ctx.close()
          term.new()
        end,
      },
    },
  }
end

return M
