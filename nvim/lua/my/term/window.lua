local store = require('my.term.store')
local yank = require('my.term.yank')

local M = {
  opening = false,
}

local sizes = {
  vertical = nil, ---@type integer|nil
  horizontal = nil, ---@type integer|nil
}

local zoom_by_tab = {} ---@type table<integer, { win: integer, cmd: string }>

---@param win integer
---@return boolean
local function is_floating(win)
  if not win or not vim.api.nvim_win_is_valid(win) then
    return false
  end
  local cfg = vim.api.nvim_win_get_config(win)
  return cfg ~= nil and cfg.relative ~= nil and cfg.relative ~= ''
end

---@param tab? integer
---@return integer[]
local function non_floating_wins(tab)
  tab = tab or vim.api.nvim_get_current_tabpage()
  local out = {}
  if not vim.api.nvim_tabpage_is_valid(tab) then
    return out
  end
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
    if vim.api.nvim_win_is_valid(w) and not is_floating(w) then
      out[#out + 1] = w
    end
  end
  return out
end

---@return integer
local function resolve_vertical_width()
  local max_w = math.max(20, vim.o.columns - 10)
  local w = sizes.vertical or math.floor(vim.o.columns / 2)
  return math.max(20, math.min(max_w, w))
end

---@return integer
local function resolve_horizontal_height()
  local usable = math.max(8, vim.o.lines - vim.o.cmdheight - 2)
  local max_h = math.max(5, usable - 4)
  local h = sizes.horizontal or math.floor(vim.o.lines * 0.3)
  return math.max(5, math.min(max_h, h))
end

---@param entry? MyTermEntry
---@return string
local function format_float_title(entry)
  if not entry then
    return ' Terminal '
  end
  local label = store.display_name(entry)
  local cwd = entry.cwd and vim.fn.fnamemodify(entry.cwd, ':~') or ''
  local status = ''
  if not entry.running then
    status = string.format(' [exit:%s]', tostring(entry.exit_code or '?'))
  end
  if cwd ~= '' then
    return string.format(' #%d %s (%s)%s ', entry.id, label, cwd, status)
  end
  return string.format(' #%d %s%s ', entry.id, label, status)
end

---@param entry? MyTermEntry
---@param zoomed? boolean
---@return vim.api.keyset.win_config
local function build_float_config(entry, zoomed)
  local ratio_w = zoomed and 0.96 or 0.85
  local ratio_h = zoomed and 0.94 or 0.85
  local avail_h = math.max(10, vim.o.lines - vim.o.cmdheight - 2)
  local width = math.max(40, math.min(vim.o.columns - 2, math.floor(vim.o.columns * ratio_w)))
  local height = math.max(10, math.min(avail_h, math.floor(avail_h * ratio_h)))
  local col = math.max(0, math.floor((vim.o.columns - width) / 2))
  local row = math.max(0, math.floor((avail_h - height) / 2))

  return {
    relative = 'editor',
    row = row,
    col = col,
    width = width,
    height = height,
    style = 'minimal',
    border = 'rounded',
    title = format_float_title(entry),
    title_pos = 'center',
    zindex = 45,
  }
end

---@param win integer
local function apply_term_win_opts(win)
  if not win or not vim.api.nvim_win_is_valid(win) then
    return
  end
  vim.wo[win].number = false
  vim.wo[win].relativenumber = false
  vim.wo[win].foldcolumn = '0'
  vim.wo[win].foldenable = false
  vim.wo[win].spell = false
  vim.wo[win].list = false
  vim.wo[win].wrap = false
  vim.wo[win].signcolumn = 'yes:1'
  vim.wo[win].winfixbuf = false
end

---@return boolean
function M.is_empty_single_window()
  if vim.fn.winnr('$') ~= 1 then
    return false
  end
  local win = vim.api.nvim_get_current_win()
  if is_floating(win) then
    return false
  end
  local buf = vim.api.nvim_win_get_buf(win)
  if not vim.api.nvim_buf_is_valid(buf) then
    return false
  end
  if vim.bo[buf].buftype ~= '' or vim.bo[buf].modified then
    return false
  end
  if vim.api.nvim_buf_get_name(buf) ~= '' then
    return false
  end
  if vim.api.nvim_buf_line_count(buf) > 1 then
    return false
  end
  local first = vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] or ''
  return first == ''
end

---@param win integer
function M.record_size(win)
  if not win or not vim.api.nvim_win_is_valid(win) or is_floating(win) then
    return
  end
  local tab = vim.api.nvim_win_get_tabpage(win)
  local z = zoom_by_tab[tab]
  if z and z.win == win then
    return
  end
  local layout = vim.w[win].my_term_layout
  if layout == 'vertical' then
    sizes.vertical = vim.api.nvim_win_get_width(win)
  elseif layout == 'horizontal' then
    sizes.horizontal = vim.api.nvim_win_get_height(win)
  end
end

local function ensure_non_floating_focus()
  local cur = vim.api.nvim_get_current_win()
  if not is_floating(cur) then
    return
  end
  local tab = vim.api.nvim_get_current_tabpage()
  local fallback = store.get_last_normal_win(tab)
  if fallback and vim.api.nvim_win_is_valid(fallback) then
    pcall(vim.api.nvim_set_current_win, fallback)
    return
  end
  local wins = non_floating_wins(tab)
  if wins[1] then
    pcall(vim.api.nvim_set_current_win, wins[1])
  end
end

---@param buf integer
---@param entry? MyTermEntry
---@param layout? 'vertical'|'horizontal'|'float'|'tab'|'current'
---@param opts? { allow_current_if_empty?: boolean }
---@return integer win
function M.open_buf(buf, entry, layout, opts)
  M.opening = true
  local ok_open, res_or_err = pcall(function()
    opts = opts or {}
    local effective_layout = layout or 'vertical'

    if effective_layout == 'vertical' and opts.allow_current_if_empty ~= false and M.is_empty_single_window() then
      effective_layout = 'current'
    end

    local win
    if effective_layout == 'float' then
      win = vim.api.nvim_open_win(buf, true, build_float_config(entry, false))
      vim.w[win].my_term_float_zoomed = false
    elseif effective_layout == 'tab' then
      vim.cmd('tabnew')
      win = vim.api.nvim_get_current_win()
      vim.api.nvim_win_set_buf(win, buf)
    elseif effective_layout == 'current' then
      ensure_non_floating_focus()
      win = vim.api.nvim_get_current_win()
      vim.api.nvim_win_set_buf(win, buf)
    elseif effective_layout == 'horizontal' then
      ensure_non_floating_focus()
      vim.cmd('belowright split')
      win = vim.api.nvim_get_current_win()
      vim.api.nvim_win_set_buf(win, buf)
      pcall(vim.api.nvim_win_set_height, win, resolve_horizontal_height())
    else
      effective_layout = 'vertical'
      ensure_non_floating_focus()
      vim.cmd('belowright vsplit')
      win = vim.api.nvim_get_current_win()
      vim.api.nvim_win_set_buf(win, buf)
      pcall(vim.api.nvim_win_set_width, win, resolve_vertical_width())
    end

    apply_term_win_opts(win)
    vim.w[win].my_term_layout = effective_layout
    if entry then
      entry.last_layout = (effective_layout == 'current') and 'vertical' or effective_layout
      local tw = yank.get_term_text_width(win)
      if tw then
        entry.pty_cols = tw
      end
    end

    return win
  end)
  M.opening = false
  if not ok_open then
    error(res_or_err, 2)
  end
  return res_or_err
end

---@return integer|nil
local function find_alternate_non_term_buf()
  local alt = vim.fn.bufnr('#')
  if alt > 0 and vim.api.nvim_buf_is_valid(alt) and vim.fn.buflisted(alt) == 1 and not store.is_term_buf(alt) then
    return alt
  end
  return nil
end

---@param win integer
---@param _entry? MyTermEntry
function M.hide_win(win, _entry)
  if not win or not vim.api.nvim_win_is_valid(win) then
    return
  end

  if is_floating(win) then
    pcall(vim.api.nvim_win_close, win, true)
    return
  end

  M.record_size(win)

  local tab = vim.api.nvim_win_get_tabpage(win)
  local split_wins = non_floating_wins(tab)

  local z = zoom_by_tab[tab]
  if z and z.win == win then
    zoom_by_tab[tab] = nil
    if #split_wins > 1 and z.cmd and z.cmd ~= '' then
      pcall(vim.api.nvim_win_call, win, function()
        pcall(vim.cmd, z.cmd)
      end)
    end
  end

  if #split_wins <= 1 then
    local alt = find_alternate_non_term_buf()
    vim.api.nvim_win_call(win, function()
      vim.w[win].my_term_layout = nil
      vim.wo[win].number = vim.go.number
      vim.wo[win].relativenumber = vim.go.relativenumber
      vim.wo[win].foldcolumn = vim.go.foldcolumn
      vim.wo[win].foldenable = vim.go.foldenable
      vim.wo[win].spell = vim.go.spell
      vim.wo[win].list = vim.go.list
      vim.wo[win].wrap = vim.go.wrap
      vim.wo[win].signcolumn = vim.go.signcolumn
      if alt then
        vim.api.nvim_win_set_buf(win, alt)
      else
        vim.cmd('enew')
      end
    end)
    return
  end

  pcall(vim.api.nvim_win_close, win, true)
end

---@param win integer
---@param entry? MyTermEntry
function M.toggle_zoom(win, entry)
  if not win or not vim.api.nvim_win_is_valid(win) then
    return
  end

  if is_floating(win) then
    local zoomed = not (vim.w[win].my_term_float_zoomed == true)
    vim.w[win].my_term_float_zoomed = zoomed
    pcall(vim.api.nvim_win_set_config, win, build_float_config(entry, zoomed))
    return
  end

  local tab = vim.api.nvim_win_get_tabpage(win)
  local z = zoom_by_tab[tab]
  if z then
    zoom_by_tab[tab] = nil
    if z.cmd and z.cmd ~= '' then
      pcall(vim.api.nvim_win_call, win, function()
        pcall(vim.cmd, z.cmd)
      end)
    end
    if z.win == win then
      return
    end
  end

  M.record_size(win)
  zoom_by_tab[tab] = {
    win = win,
    cmd = vim.fn.winrestcmd(),
  }
  vim.api.nvim_win_call(win, function()
    vim.cmd('wincmd _')
    vim.cmd('wincmd |')
  end)
end

---@param win integer
---@param entry MyTermEntry
---@return integer new_win
function M.rotate(win, entry)
  local cur_layout = vim.w[win].my_term_layout
  if not cur_layout then
    cur_layout = is_floating(win) and 'float' or (entry.last_layout or 'vertical')
  end

  local next_map = {
    vertical = 'horizontal',
    horizontal = 'float',
    float = 'vertical',
    current = 'float',
    tab = 'vertical',
  }
  local next_layout = next_map[cur_layout] or 'vertical'

  M.hide_win(win, entry)
  return M.open_buf(entry.buf, entry, next_layout, { allow_current_if_empty = false })
end

---@param entry MyTermEntry
function M.update_float_title(entry)
  if not entry or not entry.buf or not vim.api.nvim_buf_is_valid(entry.buf) then
    return
  end
  for _, win in ipairs(vim.fn.win_findbuf(entry.buf)) do
    if is_floating(win) then
      local zoomed = vim.w[win].my_term_float_zoomed == true
      pcall(vim.api.nvim_win_set_config, win, build_float_config(entry, zoomed))
    end
  end
end

function M.on_vim_resized()
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if is_floating(win) and vim.w[win].my_term_layout == 'float' then
      local buf = vim.api.nvim_win_get_buf(win)
      local entry = store.get_by_buf(buf)
      if entry then
        local zoomed = vim.w[win].my_term_float_zoomed == true
        pcall(vim.api.nvim_win_set_config, win, build_float_config(entry, zoomed))
      end
    end
  end
end

return M
