local backend = require('my.finder.backend')

local M = {}

local FLAT_LIMIT = 200
local TREE_QUERY_LIMIT = 200
local TREE_EMPTY_LIMIT = 500

local GIT_BADGES = {
  modified = { 'M ', 'MyFinderGitDirty' },
  staged_modified = { 'M ', 'MyFinderGitDirty' },
  untracked = { '? ', 'MyFinderGitNew' },
  staged_new = { 'A ', 'MyFinderGitNew' },
  deleted = { 'D ', 'Removed' },
  staged_deleted = { 'D ', 'Removed' },
  renamed = { 'R ', 'MyFinderGitDirty' },
}

local function normalize_dir(dir)
  local p = vim.fn.fnamemodify(dir or vim.fn.getcwd(), ':p')
  if #p > 1 and p:sub(-1) == '/' then
    p = p:sub(1, -2)
  end
  return p
end

---@param v string|nil
---@return 'flat'|'tree'
local function normalize_view(v)
  if v == 'tree' then
    return 'tree'
  end
  return 'flat'
end

---@param view 'flat'|'tree'
---@return string
local function prompt_for_view(view)
  return (view == 'tree') and 'tree> ' or '> '
end

---@param ctx table
---@param view string|nil
local function apply_view(ctx, view)
  local v = normalize_view(view)
  ctx.files_view = v
  ctx.prompt = prompt_for_view(v)
  if type(ctx.opts) == 'table' then
    ctx.opts.view = v
  end
end

---@param s string
---@param pos integer
---@return integer
local function utf8_char_len(s, pos)
  local b = s:byte(pos)
  if not b then
    return 1
  elseif b < 0x80 then
    return 1
  elseif b < 0xE0 then
    return 2
  elseif b < 0xF0 then
    return 3
  end
  return 4
end

---@param rel_path string
---@return { name: string, start_byte: integer, end_byte: integer, slash_byte: integer|nil }[]
local function split_path_segments(rel_path)
  local segs = {}
  local len = #rel_path
  local pos = 1
  while pos <= len do
    local s = rel_path:find('/', pos, true)
    if s then
      if s > pos then
        segs[#segs + 1] = {
          name = rel_path:sub(pos, s - 1),
          start_byte = pos - 1,
          end_byte = s - 1,
          slash_byte = s - 1,
        }
      end
      pos = s + 1
    else
      segs[#segs + 1] = {
        name = rel_path:sub(pos),
        start_byte = pos - 1,
        end_byte = len,
        slash_byte = nil,
      }
      break
    end
  end
  return segs
end

---@param node table
---@param is_root boolean
---@return table
local function compact_node(node, is_root)
  if node.kind ~= 'dir' then
    return node
  end

  for i, child in ipairs(node.children) do
    node.children[i] = compact_node(child, false)
  end

  if not is_root and #node.children == 1 then
    local only = node.children[1]
    if only.kind == 'dir' then
      for _, s in ipairs(only.segs) do
        node.segs[#node.segs + 1] = s
      end
      node.children = only.children
      node.best_rank = math.min(node.best_rank, only.best_rank)
    elseif only.kind == 'file' then
      only.rel_start_byte = node.start_byte
      only.name = (only.item.rel_path or ''):sub(only.rel_start_byte + 1)
      return only
    end
  end

  local names = {}
  for i, s in ipairs(node.segs) do
    names[i] = s.name
  end
  node.sort_name = table.concat(names, '/')
  return node
end

---@param node table
---@param has_query boolean
local function sort_node(node, has_query)
  if node.kind ~= 'dir' then
    return
  end

  table.sort(node.children, function(a, b)
    if has_query then
      if a.best_rank ~= b.best_rank then
        return a.best_rank < b.best_rank
      end
      return (a.sort_name or a.name) < (b.sort_name or b.name)
    end
    if a.kind ~= b.kind then
      return a.kind == 'dir'
    end
    return (a.sort_name or a.name) < (b.sort_name or b.name)
  end)

  for _, child in ipairs(node.children) do
    if child.kind == 'dir' then
      sort_node(child, has_query)
    end
  end
end

---@param guide_prefix string
---@param segs { name: string, matched: table<integer, boolean>, slash_matched: boolean }[]
---@return { [1]: string, [2]?: string }[]
local function build_dir_virt_line(guide_prefix, segs)
  -- Pad 4 columns to align with ui.lua mark prefix (2) + git status prefix (2).
  local chunks = { { '    ' } }
  if guide_prefix ~= '' then
    chunks[#chunks + 1] = { guide_prefix, 'MyFinderTreeGuide' }
  end

  local cur_text = {}
  local cur_hl = nil
  local function flush()
    if #cur_text > 0 then
      chunks[#chunks + 1] = { table.concat(cur_text), cur_hl }
      cur_text = {}
      cur_hl = nil
    end
  end
  local function push_chunk(text, hl)
    if text == '' then
      return
    end
    if hl ~= cur_hl then
      flush()
      cur_hl = hl
    end
    cur_text[#cur_text + 1] = text
  end

  for _, seg in ipairs(segs) do
    local name = seg.name
    local pos = 1
    while pos <= #name do
      local clen = math.min(utf8_char_len(name, pos), #name - pos + 1)
      local is_match = false
      for b = pos - 1, pos + clen - 2 do
        if seg.matched[b] then
          is_match = true
          break
        end
      end
      push_chunk(name:sub(pos, pos + clen - 1), is_match and 'MyFinderMatch' or 'MyFinderTreeDir')
      pos = pos + clen
    end
    push_chunk('/', seg.slash_matched and 'MyFinderMatch' or 'MyFinderTreeDir')
  end
  flush()

  return chunks
end

---@param raw_items table[]
---@param opts? { has_query?: boolean, loc_lnum?: integer|nil, loc_col?: integer|nil }
---@return table[]
function M.build_tree_items(raw_items, opts)
  opts = opts or {}
  local has_query = opts.has_query == true
  local loc_lnum = opts.loc_lnum
  local loc_col = opts.loc_col and math.max(0, opts.loc_col - 1) or nil

  local root = {
    kind = 'dir',
    segs = {},
    dir_map = {},
    children = {},
    best_rank = math.huge,
  }

  for rank, it in ipairs(raw_items or {}) do
    local rel_path = it.rel_path or ''
    local segs = split_path_segments(rel_path)

    local matched_set = nil
    if has_query and it.match_indices and #it.match_indices > 0 then
      matched_set = {}
      for _, b in ipairs(it.match_indices) do
        matched_set[b] = true
      end
    end

    if #segs == 0 then
      root.children[#root.children + 1] = {
        kind = 'file',
        name = rel_path,
        rel_start_byte = 0,
        file_start_byte = 0,
        item = it,
        rank = rank,
        best_rank = rank,
      }
    else
      local cur = root
      for i = 1, #segs - 1 do
        local seg = segs[i]
        local dnode = cur.dir_map[seg.name]
        if not dnode then
          dnode = {
            kind = 'dir',
            segs = { { name = seg.name, matched = {}, slash_matched = false } },
            start_byte = seg.start_byte,
            dir_map = {},
            children = {},
            best_rank = rank,
          }
          cur.dir_map[seg.name] = dnode
          cur.children[#cur.children + 1] = dnode
        elseif rank < dnode.best_rank then
          dnode.best_rank = rank
        end

        if matched_set then
          local seg_info = dnode.segs[1]
          for b = seg.start_byte, seg.end_byte - 1 do
            if matched_set[b] then
              seg_info.matched[b - seg.start_byte] = true
            end
          end
          if seg.slash_byte and matched_set[seg.slash_byte] then
            seg_info.slash_matched = true
          end
        end

        cur = dnode
      end

      local last_seg = segs[#segs]
      cur.children[#cur.children + 1] = {
        kind = 'file',
        name = last_seg.name,
        rel_start_byte = last_seg.start_byte,
        file_start_byte = last_seg.start_byte,
        item = it,
        rank = rank,
        best_rank = rank,
      }
    end
  end

  compact_node(root, true)
  sort_node(root, has_query)

  local items = {}
  local pending_vlines = {}
  local ancestors = {}

  local function walk(children, depth)
    for i, child in ipairs(children) do
      local is_last = (i == #children)
      local guide_prefix = ''
      if depth >= 1 then
        local parts = {}
        for _, has_next in ipairs(ancestors) do
          parts[#parts + 1] = has_next and '│ ' or '  '
        end
        parts[#parts + 1] = is_last and '└ ' or '├ '
        guide_prefix = table.concat(parts)
      end

      if child.kind == 'dir' then
        pending_vlines[#pending_vlines + 1] = build_dir_virt_line(guide_prefix, child.segs)
        if depth >= 1 then
          ancestors[#ancestors + 1] = not is_last
        end
        walk(child.children, depth + 1)
        if depth >= 1 then
          ancestors[#ancestors] = nil
        end
      else
        local it = child.item
        local rel_path = it.rel_path or ''
        local badge = GIT_BADGES[it.git_status]
        local git_prefix = badge and badge[1] or '  '
        local body = rel_path:sub(child.rel_start_byte + 1)
        local display = git_prefix .. guide_prefix .. body

        local hls = {}
        if badge then
          hls[#hls + 1] = { 0, 1, badge[2] }
        end
        local guide_end = #git_prefix + #guide_prefix
        if #guide_prefix > 0 then
          hls[#hls + 1] = { #git_prefix, guide_end, 'MyFinderTreeGuide' }
        end
        local dir_prefix_len = math.max(0, child.file_start_byte - child.rel_start_byte)
        if dir_prefix_len > 0 then
          hls[#hls + 1] = { guide_end, guide_end + dir_prefix_len, 'MyFinderTreeDir' }
        end

        local file_match_indices = nil
        if it.match_indices and #it.match_indices > 0 then
          local shifted = {}
          for _, b in ipairs(it.match_indices) do
            if b >= child.rel_start_byte then
              shifted[#shifted + 1] = b - child.rel_start_byte
            end
          end
          if #shifted > 0 then
            file_match_indices = shifted
          end
        end

        local vlines = (#pending_vlines > 0) and pending_vlines or nil
        pending_vlines = {}

        items[#items + 1] = {
          id = it.path,
          path = it.path,
          rel_path = rel_path,
          text = rel_path,
          display = display,
          highlights = (#hls > 0) and hls or nil,
          match_indices = file_match_indices,
          match_offset = guide_end,
          virt_lines_above = vlines,
          show_all_top_virt_lines = vlines ~= nil,
          lnum = loc_lnum,
          col = loc_col,
        }
      end
    end
  end

  walk(root.children, 0)
  return items
end

---@param source_opts? table
---@return table
function M.new(source_opts)
  source_opts = source_opts or {}
  local initial_view = normalize_view(source_opts.view)

  local function switch_view_action(target_view)
    return {
      allow_empty = true,
      desc = 'Switch files view to ' .. target_view,
      fn = function(_, ctx)
        apply_view(ctx, target_view)
        ctx.refresh({ preserve_cursor = true, force_preview = true })
        return 'keep_open'
      end,
    }
  end

  return {
    name = source_opts.name or 'files',
    title = source_opts.title or 'Files',
    prompt = prompt_for_view(initial_view),
    show_preview = true,
    allow_preview = true,
    poll_scan = true,
    track_query = true,

    prepare = function(ctx, opts)
      local raw_dir = (opts and opts.dir) or source_opts.dir or vim.fn.getcwd()
      local target_dir = normalize_dir(raw_dir)
      local canon, err = backend.ensure_dir(target_dir)
      local dir = canon or target_dir

      local current_file = nil
      if ctx.origin_path and ctx.origin_path ~= '' then
        local norm_origin = vim.fs.normalize(ctx.origin_path)
        local norm_dir = vim.fs.normalize(dir)
        if norm_origin:sub(1, #norm_dir + 1) == norm_dir .. '/' then
          current_file = norm_origin:sub(#norm_dir + 2)
        end
      end

      local view = normalize_view((opts and opts.view) or initial_view)
      if type(ctx.opts) == 'table' then
        ctx.opts.view = view
      end

      return {
        dir = dir,
        current_file = current_file,
        dir_error = err,
        files_view = view,
        prompt = prompt_for_view(view),
        explicit_limit = (opts and opts.limit) or source_opts.limit,
      }
    end,

    search = function(query, ctx)
      local view = normalize_view(ctx.files_view)
      ctx.prompt = prompt_for_view(view)

      if ctx.dir_error then
        return {
          items = {},
          total_matched = 0,
          total_items = 0,
          scanning = false,
        }
      end

      local has_query = query ~= nil and vim.trim(query) ~= ''
      local limit = ctx.explicit_limit
      if not limit then
        if view == 'tree' then
          limit = has_query and TREE_QUERY_LIMIT or TREE_EMPTY_LIMIT
        else
          limit = FLAT_LIMIT
        end
      end

      local res, err = backend.search_files(ctx.dir, query, {
        limit = limit,
        current_file = ctx.current_file,
      })
      if not res then
        return {
          items = {},
          total_matched = 0,
          total_items = 0,
          scanning = false,
          error = err,
        }
      end

      local items
      if view == 'tree' then
        items = M.build_tree_items(res.items or {}, {
          has_query = has_query,
          loc_lnum = res.loc_lnum,
          loc_col = res.loc_col,
        })
      else
        items = {}
        local loc_lnum = res.loc_lnum
        local loc_col = res.loc_col and math.max(0, res.loc_col - 1) or nil

        for _, it in ipairs(res.items or {}) do
          local badge = GIT_BADGES[it.git_status]
          local prefix = badge and badge[1] or '  '
          local hl_list = nil
          if badge then
            hl_list = { { 0, 1, badge[2] } }
          end

          items[#items + 1] = {
            id = it.path,
            path = it.path,
            rel_path = it.rel_path,
            text = it.rel_path,
            display = prefix .. it.rel_path,
            highlights = hl_list,
            match_indices = it.match_indices,
            match_offset = #prefix,
            lnum = loc_lnum,
            col = loc_col,
          }
        end
      end

      return {
        items = items,
        total_matched = res.total_matched or #items,
        total_items = res.total_files or #items,
        scanning = res.scanning == true,
      }
    end,

    keymaps = {
      ['<C-g>'] = {
        action = 'toggle_view',
        desc = 'Finder files: toggle flat/tree view',
      },
      m = {
        action = 'toggle_view',
        desc = 'Finder files: toggle flat/tree view',
      },
    },

    filter_keymaps = {
      ['<C-g>'] = {
        mode = { 'i', 'n' },
        action = 'toggle_view',
        desc = 'Finder files: toggle flat/tree view',
      },
    },

    actions = {
      toggle_view = {
        allow_empty = true,
        desc = 'Toggle files view (flat <-> tree)',
        fn = function(_, ctx)
          local next_view = (normalize_view(ctx.files_view) == 'tree') and 'flat' or 'tree'
          apply_view(ctx, next_view)
          ctx.refresh({ preserve_cursor = true, force_preview = true })
          return 'keep_open'
        end,
      },
      view_flat = switch_view_action('flat'),
      view_tree = switch_view_action('tree'),
    },
  }
end

return M
