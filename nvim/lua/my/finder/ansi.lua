local M = {}

local augroup = vim.api.nvim_create_augroup('my_finder_ansi', { clear = true })

local PALETTES = {
  light = {
    [0] = '#333333',
    [1] = '#c92a2a',
    [2] = '#15732a',
    [3] = '#b85300',
    [4] = '#1b4f9c',
    [5] = '#862e9c',
    [6] = '#0b7285',
    [7] = '#555555',
    [8] = '#777777',
    [9] = '#e03131',
    [10] = '#2b8a3e',
    [11] = '#d9480f',
    [12] = '#1971c2',
    [13] = '#ae3ec9',
    [14] = '#0c8599',
    [15] = '#888888',
    dim_fg = '#888888',
  },
  dark = {
    [0] = '#666666',
    [1] = '#ff6b6b',
    [2] = '#8ce99a',
    [3] = '#ffa94d',
    [4] = '#74c0fc',
    [5] = '#da77f2',
    [6] = '#66d9e8',
    [7] = '#e9ecef',
    [8] = '#868e96',
    [9] = '#ff8787',
    [10] = '#b2f2bb',
    [11] = '#ffd43b',
    [12] = '#a5d8ff',
    [13] = '#eebefa',
    [14] = '#99e9f2',
    [15] = '#ffffff',
    dim_fg = '#868e96',
  },
}

local CUBE_LEVELS = { 0, 95, 135, 175, 215, 255 }

local hl_cache = {}
local cached_bg = nil

vim.api.nvim_create_autocmd('ColorScheme', {
  group = augroup,
  callback = function()
    hl_cache = {}
    cached_bg = nil
  end,
})

---@param n integer
---@param pal table
---@return string|nil
local function xterm_to_hex(n, pal)
  if n < 0 or n > 255 then
    return nil
  end
  if n <= 15 then
    return pal[n]
  end
  if n <= 231 then
    local idx = n - 16
    local r = CUBE_LEVELS[math.floor(idx / 36) + 1]
    local g = CUBE_LEVELS[math.floor((idx % 36) / 6) + 1]
    local b = CUBE_LEVELS[(idx % 6) + 1]
    return string.format('#%02x%02x%02x', r, g, b)
  end
  local gray = 8 + (n - 232) * 10
  return string.format('#%02x%02x%02x', gray, gray, gray)
end

---@return string, table
local function active_palette()
  local bg_mode = (vim.o.background == 'light') and 'light' or 'dark'
  if cached_bg ~= bg_mode then
    hl_cache = {}
    cached_bg = bg_mode
  end
  return bg_mode, PALETTES[bg_mode]
end

---@param style table
---@return boolean
local function has_active_style(style)
  return style.fg ~= nil
    or style.bg ~= nil
    or style.bold
    or style.dim
    or style.italic
    or style.underline
    or style.reverse
end

---@param style table
local function reset_style(style)
  style.fg = nil
  style.bg = nil
  style.bold = false
  style.dim = false
  style.italic = false
  style.underline = false
  style.reverse = false
end

---@param style table
---@param params_str string
---@param pal table
local function apply_sgr(style, params_str, pal)
  local nums
  if params_str == '' then
    nums = { 0 }
  else
    nums = {}
    local start = 1
    while true do
      local semi = params_str:find(';', start, true)
      local tok = semi and params_str:sub(start, semi - 1) or params_str:sub(start)
      nums[#nums + 1] = tonumber(tok) or 0
      if not semi then
        break
      end
      start = semi + 1
    end
  end

  local k = 1
  local n = #nums
  while k <= n do
    local code = nums[k]
    if code == 0 then
      reset_style(style)
    elseif code == 1 then
      style.bold = true
      style.dim = false
    elseif code == 2 then
      style.dim = true
      style.bold = false
    elseif code == 3 then
      style.italic = true
    elseif code == 4 then
      style.underline = true
    elseif code == 7 then
      style.reverse = true
    elseif code == 22 then
      style.bold = false
      style.dim = false
    elseif code == 23 then
      style.italic = false
    elseif code == 24 then
      style.underline = false
    elseif code == 27 then
      style.reverse = false
    elseif code >= 30 and code <= 37 then
      style.fg = pal[code - 30]
    elseif code == 39 then
      style.fg = nil
    elseif code >= 40 and code <= 47 then
      style.bg = pal[code - 40]
    elseif code == 49 then
      style.bg = nil
    elseif code >= 90 and code <= 97 then
      style.fg = pal[code - 90 + 8]
    elseif code >= 100 and code <= 107 then
      style.bg = pal[code - 100 + 8]
    elseif code == 38 or code == 48 then
      local mode = nums[k + 1]
      if mode == 5 and nums[k + 2] ~= nil then
        local color = xterm_to_hex(nums[k + 2], pal)
        if code == 38 then
          style.fg = color
        else
          style.bg = color
        end
        k = k + 2
      elseif mode == 2 and nums[k + 4] ~= nil then
        local r = math.max(0, math.min(255, nums[k + 2]))
        local g = math.max(0, math.min(255, nums[k + 3]))
        local b = math.max(0, math.min(255, nums[k + 4]))
        local color = string.format('#%02x%02x%02x', r, g, b)
        if code == 38 then
          style.fg = color
        else
          style.bg = color
        end
        k = k + 4
      end
    end
    k = k + 1
  end
end

---@param style table
---@param bg_mode string
---@param pal table
---@return string|nil
local function get_hl_group(style, bg_mode, pal)
  if not has_active_style(style) then
    return nil
  end
  local fg = style.dim and pal.dim_fg or style.fg
  local key = string.format(
    '%s_%s_%s_%s%s%s%s%s',
    bg_mode,
    fg and fg:sub(2) or 'n',
    style.bg and style.bg:sub(2) or 'n',
    style.bold and 'b' or '',
    style.dim and 'd' or '',
    style.italic and 'i' or '',
    style.underline and 'u' or '',
    style.reverse and 'r' or ''
  )
  local group = hl_cache[key]
  if group then
    return group
  end

  group = 'MyFinderAnsi_' .. key
  local attrs = {}
  if fg then
    attrs.fg = fg
  end
  if style.bg then
    attrs.bg = style.bg
  end
  if style.bold then
    attrs.bold = true
  end
  if style.italic then
    attrs.italic = true
  end
  if style.underline then
    attrs.underline = true
  end
  if style.reverse then
    attrs.reverse = true
  end
  vim.api.nvim_set_hl(0, group, attrs)
  hl_cache[key] = group
  return group
end

---Strip ANSI CSI escape sequences and convert SGR codes into preview highlight descriptors.
---@param lines string[]
---@return string[] plain_lines
---@return table[] highlights
---@return table<integer, boolean> ansi_rows
function M.parse_lines(lines)
  local has_esc = false
  for _, line in ipairs(lines) do
    if line:find('\027', 1, true) then
      has_esc = true
      break
    end
  end
  if not has_esc then
    return lines, {}, {}
  end

  local bg_mode, pal = active_palette()
  local plain_lines = {}
  local highlights = {}
  local ansi_rows = {}
  local style = {
    fg = nil,
    bg = nil,
    bold = false,
    dim = false,
    italic = false,
    underline = false,
    reverse = false,
  }

  for i, line in ipairs(lines) do
    local line_has_esc = line:find('\027', 1, true) ~= nil
    local inherited = has_active_style(style)
    if not line_has_esc and not inherited then
      plain_lines[i] = line
    else
      ansi_rows[i] = true
      if not line_has_esc then
        plain_lines[i] = line
        if #line > 0 then
          local hl = get_hl_group(style, bg_mode, pal)
          if hl then
            highlights[#highlights + 1] = {
              row = i - 1,
              col_start = 0,
              col_end = #line,
              hl_group = hl,
            }
          end
        end
      else
        local parts = {}
        local col = 0
        local pos = 1
        local len = #line

        while pos <= len do
          local esc_idx = line:find('\027', pos, true)
          if not esc_idx then
            local seg = line:sub(pos)
            if #seg > 0 then
              parts[#parts + 1] = seg
              local hl = get_hl_group(style, bg_mode, pal)
              if hl then
                highlights[#highlights + 1] = {
                  row = i - 1,
                  col_start = col,
                  col_end = col + #seg,
                  hl_group = hl,
                }
              end
              col = col + #seg
            end
            break
          end

          if esc_idx > pos then
            local seg = line:sub(pos, esc_idx - 1)
            parts[#parts + 1] = seg
            local hl = get_hl_group(style, bg_mode, pal)
            if hl then
              highlights[#highlights + 1] = {
                row = i - 1,
                col_start = col,
                col_end = col + #seg,
                hl_group = hl,
              }
            end
            col = col + #seg
          end

          if line:byte(esc_idx + 1) == 91 then
            local m_start, m_end, params_str, final_char = line:find('\027%[([0-9;?]*)[ -/]*([@-~])', esc_idx)
            if m_start == esc_idx then
              if final_char == 'm' then
                apply_sgr(style, params_str, pal)
              end
              pos = m_end + 1
            else
              pos = esc_idx + 1
            end
          else
            pos = esc_idx + 1
          end
        end

        plain_lines[i] = table.concat(parts)
      end
    end
  end

  return plain_lines, highlights, ansi_rows
end

return M
