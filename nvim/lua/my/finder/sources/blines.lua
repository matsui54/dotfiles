local backend = require('my.finder.backend')

local M = {}

local MAX_DISPLAY_BYTES = 500
local QUERY_LIMIT = 500
local EMPTY_LIMIT = 5000

local MODE_ORDER = { 'plain', 'fuzzy' }
local NEXT_MODE = {
  plain = 'fuzzy',
  fuzzy = 'plain',
}

---@param m string|nil
---@return 'plain'|'fuzzy'
local function normalize_mode(m)
  if m == 'fuzzy' then
    return 'fuzzy'
  end
  return 'plain'
end

---@param mode 'plain'|'fuzzy'
---@return string
local function prompt_for_mode(mode)
  return string.format('lines [%s]> ', mode)
end

---@param path string|nil
---@return string
local function format_buf_label(path)
  if not path or path == '' then
    return '[No Name]'
  end
  local cwd = vim.fs.normalize(vim.fn.getcwd())
  local norm = vim.fs.normalize(path)
  if norm:sub(1, #cwd + 1) == cwd .. '/' then
    return norm:sub(#cwd + 2)
  end
  return vim.fn.fnamemodify(path, ':~')
end

---@param buf_label string
---@param count_str string
---@return table
local function build_buf_header(buf_label, count_str)
  local rule_len = math.max(4, 48 - #buf_label - #count_str)
  return {
    { '── ', 'MyFinderSectionRule' },
    { buf_label, 'MyFinderFileHeader' },
    { count_str, 'MyFinderCounter' },
    { string.rep('─', rule_len), 'MyFinderSectionRule' },
  }
end

---@param str string
---@param max_bytes integer
---@return string, integer
local function truncate_utf8(str, max_bytes)
  if #str <= max_bytes then
    return str, #str
  end
  local cut = max_bytes
  while cut > 0 do
    local b = str:byte(cut + 1)
    if not b or b < 0x80 or b >= 0xC0 then
      break
    end
    cut = cut - 1
  end
  return str:sub(1, cut) .. '…', cut
end

---@param ctx table
---@param mode string|nil
local function apply_mode(ctx, mode)
  local m = normalize_mode(mode)
  ctx.blines_mode = m
  ctx.prompt = prompt_for_mode(m)
  if type(ctx.opts) == 'table' then
    ctx.opts.mode = m
  end
end

---@param ctx table
---@return boolean
local function ensure_session(ctx)
  if not ctx.bufnr or not vim.api.nvim_buf_is_valid(ctx.bufnr) then
    return false
  end
  local changedtick = vim.api.nvim_buf_get_changedtick(ctx.bufnr)
  local res, err = backend.blines_open(ctx.bufnr, changedtick, function()
    if not vim.api.nvim_buf_is_valid(ctx.bufnr) then
      return {}
    end
    return vim.api.nvim_buf_get_lines(ctx.bufnr, 0, -1, false)
  end)
  if not res then
    ctx.session_error = err
    return false
  end
  ctx.session_id = res.session_id
  ctx.changedtick = changedtick
  ctx.session_error = nil
  return true
end

---@param source_opts? table
---@return table
function M.new(source_opts)
  local initial_mode = normalize_mode(source_opts and source_opts.mode)

  local function switch_mode_action(target_mode)
    return {
      allow_empty = true,
      desc = 'Switch blines mode to ' .. target_mode,
      fn = function(_, ctx)
        apply_mode(ctx, target_mode)
        ctx.refresh({ preserve_cursor = false, force_preview = true })
        return 'keep_open'
      end,
    }
  end

  return {
    name = 'blines',
    title = 'Buffer Lines',
    prompt = prompt_for_mode(initial_mode),
    show_preview = true,
    allow_preview = true,
    track_query = false,
    empty_hint = '  (empty buffer)',
    no_match_hint = '  (no matching lines)',

    prepare = function(base_ctx, opts)
      local target_buf = (opts and opts.bufnr and vim.api.nvim_buf_is_valid(opts.bufnr))
        and opts.bufnr
        or base_ctx.origin_buf

      local path = (target_buf and vim.api.nvim_buf_is_valid(target_buf))
        and vim.api.nvim_buf_get_name(target_buf)
        or ''
      local buf_label = format_buf_label(path)

      local origin_lnum = 1
      local origin_col = 0
      if opts and opts.origin_lnum and target_buf ~= base_ctx.origin_buf then
        origin_lnum = opts.origin_lnum
        origin_col = opts.origin_col or 0
      elseif target_buf == base_ctx.origin_buf
        and base_ctx.origin_win
        and vim.api.nvim_win_is_valid(base_ctx.origin_win) then
        local cursor = vim.api.nvim_win_get_cursor(base_ctx.origin_win)
        origin_lnum = cursor[1] or 1
        origin_col = cursor[2] or 0
      elseif opts and opts.origin_lnum then
        origin_lnum = opts.origin_lnum
        origin_col = opts.origin_col or 0
      end

      local mode = normalize_mode((opts and opts.mode) or initial_mode)
      if type(base_ctx.opts) == 'table' then
        base_ctx.opts.bufnr = target_buf
        base_ctx.opts.origin_lnum = origin_lnum
        base_ctx.opts.origin_col = origin_col
        base_ctx.opts.mode = mode
      end

      local ctx_extra = {
        bufnr = target_buf,
        path = path,
        buf_label = buf_label,
        origin_lnum = origin_lnum,
        origin_col = origin_col,
        blines_mode = mode,
        prompt = prompt_for_mode(mode),
      }
      ensure_session(ctx_extra)
      return ctx_extra
    end,

    search = function(query, ctx, _, search_opts)
      if not ctx.bufnr or not vim.api.nvim_buf_is_valid(ctx.bufnr) then
        return {
          items = {},
          total_matched = 0,
          total_items = 0,
          scanning = false,
          has_more = false,
        }
      end

      local cur_tick = vim.api.nvim_buf_get_changedtick(ctx.bufnr)
      if not ctx.session_id or cur_tick ~= ctx.changedtick then
        ctx.path = vim.api.nvim_buf_get_name(ctx.bufnr)
        ctx.buf_label = format_buf_label(ctx.path)
        if not ensure_session(ctx) then
          return {
            items = {},
            total_matched = 0,
            total_items = 0,
            scanning = false,
            has_more = false,
          }
        end
      end

      local mode = normalize_mode(ctx.blines_mode)
      ctx.prompt = prompt_for_mode(mode)

      local search_params = {
        mode = mode,
        limit = QUERY_LIMIT,
        empty_limit = EMPTY_LIMIT,
        origin_lnum = ctx.origin_lnum,
        origin_col = ctx.origin_col,
      }
      local res = backend.blines_search(ctx.session_id, query or '', search_params)
      if res and res.exists == false then
        if ensure_session(ctx) then
          res = backend.blines_search(ctx.session_id, query or '', search_params)
        end
      end

      if not res then
        return {
          items = {},
          total_matched = 0,
          total_items = 0,
          scanning = false,
          has_more = false,
        }
      end

      local raw_items = res.items or {}
      local total_items = res.total_items or #raw_items
      local total_matched = res.total_matched or #raw_items
      local lnum_w = math.max(3, #tostring(math.max(1, total_items)))

      local count_str
      local is_empty_query = vim.trim(query or '') == ''
      if is_empty_query then
        if res.has_more then
          count_str = string.format(' (%d / %d lines) ', #raw_items, total_items)
        else
          count_str = string.format(' (%d lines) ', total_items)
        end
      elseif res.has_more then
        count_str = string.format(' (%d / %d) ', #raw_items, total_matched)
      else
        count_str = string.format(' (%d) ', total_matched)
      end

      local items = {}
      for idx, it in ipairs(raw_items) do
        local num_str = string.format('%' .. lnum_w .. 'd', it.lnum)
        local sep = ' │ '
        local prefix = num_str .. sep
        local raw_text = it.text or ''
        local body, body_limit = truncate_utf8(raw_text, MAX_DISPLAY_BYTES)
        local display = prefix .. body

        local num_hl = (it.lnum == ctx.origin_lnum) and 'CursorLineNr' or 'LineNr'
        local hls = {
          { 0, #num_str, num_hl },
          { #num_str, #prefix, 'MyFinderSectionRule' },
        }

        if it.match_ranges then
          for _, r in ipairs(it.match_ranges) do
            local rs = r[1] or 0
            local re = math.min(r[2] or 0, body_limit)
            local s = #prefix + rs
            local e = #prefix + re
            if e > s and e <= #display then
              table.insert(hls, { s, e, 'MyFinderMatch' })
            end
          end
        end

        local virt_lines_above = nil
        if idx == 1 then
          virt_lines_above = { build_buf_header(ctx.buf_label or '[No Name]', count_str) }
        end

        items[idx] = {
          id = 'line:' .. tostring(it.lnum),
          bufnr = ctx.bufnr,
          path = (ctx.path and ctx.path ~= '') and ctx.path or nil,
          lnum = it.lnum,
          col = it.col or 0,
          text = raw_text,
          match_ranges = it.match_ranges,
          display = display,
          highlights = hls,
          virt_lines_above = virt_lines_above,
        }
      end

      local out = {
        items = items,
        total_matched = total_matched,
        total_items = total_items,
        scanning = false,
        has_more = res.has_more == true,
      }

      local preserve = search_opts and search_opts.preserve_cursor
      local nidx = res.nearest_idx or 0
      if not preserve and (is_empty_query or mode == 'plain') and nidx >= 1 and items[nidx] then
        out.restore_cursor_id = items[nidx].id
        out.restore_cursor_line = nidx
      end

      return out
    end,

    keymaps = {
      ['<C-g>'] = {
        action = 'cycle_mode',
        desc = 'Finder blines: cycle mode (plain/fuzzy)',
      },
      m = {
        action = 'cycle_mode',
        desc = 'Finder blines: cycle mode (plain/fuzzy)',
      },
    },

    filter_keymaps = {
      ['<C-g>'] = {
        mode = { 'i', 'n' },
        action = 'cycle_mode',
        desc = 'Finder blines: cycle mode (plain/fuzzy)',
      },
    },

    actions = {
      cycle_mode = {
        allow_empty = true,
        desc = 'Cycle blines mode (' .. table.concat(MODE_ORDER, ' -> ') .. ')',
        fn = function(_, ctx)
          local next_mode = NEXT_MODE[normalize_mode(ctx.blines_mode)] or 'plain'
          apply_mode(ctx, next_mode)
          ctx.refresh({ preserve_cursor = false, force_preview = true })
          return 'keep_open'
        end,
      },
      mode_plain = switch_mode_action('plain'),
      mode_fuzzy = switch_mode_action('fuzzy'),
    },
  }
end

return M
