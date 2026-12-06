vim.api.nvim_create_user_command('GitStatus', function()
  require('my.finder').git_status()
end, { desc = 'Open Git status finder' })

vim.api.nvim_create_user_command('GitLog', function()
  require('my.finder').git_log()
end, { desc = 'Open Git log finder' })

vim.keymap.set('n', 'gs', function()
  require('my.finder').git_status()
end, { desc = 'GitStatus: open' })

vim.keymap.set('n', 'gnl', function()
  require('my.finder').git_log()
end, { desc = 'GitLog: open' })

vim.keymap.set('x', 'gnl', function()
  local l1 = vim.fn.line('v')
  local l2 = vim.fn.line('.')
  if l1 > l2 then
    l1, l2 = l2, l1
  end
  local file = vim.api.nvim_buf_get_name(0)
  local esc = vim.api.nvim_replace_termcodes('<Esc>', true, false, true)
  vim.api.nvim_feedkeys(esc, 'nx', false)
  require('my.finder').git_log({ file = file, line_range = { l1, l2 } })
end, { desc = 'GitLog: line history' })

return {
  -- lewis6991/gitsigns.nvim
  {
    'lewis6991/gitsigns.nvim',
    cmd = 'Gitsigns',
    event = { 'BufReadPre', 'BufNewFile' },
    config = function()
      vim.api.nvim_set_hl(0, 'GitSignsAdd', { link = 'DiffAdd' })
      vim.api.nvim_set_hl(0, 'GitSignsChange', { link = 'DiffChange' })
      vim.api.nvim_set_hl(0, 'GitSignsDelete', { link = 'DiffDelete' })

      require('gitsigns').setup({
        signs = {
          change = { text = '!' },
        },
        on_attach = function(bufnr)
          local gs = package.loaded.gitsigns

          local function map(mode, l, r, opts)
            opts = opts or {}
            opts.buffer = bufnr
            vim.keymap.set(mode, l, r, opts)
          end

          -- Navigation
          map('n', ']c', function()
            if vim.wo.diff then return ']c' end
            vim.schedule(function() gs.next_hunk() end)
            return '<Ignore>'
          end, { expr = true, desc = 'Next hunk' })

          map('n', '[c', function()
            if vim.wo.diff then return '[c' end
            vim.schedule(function() gs.prev_hunk() end)
            return '<Ignore>'
          end, { expr = true, desc = 'Prev hunk' })

          -- Actions
          map({ 'n', 'v' }, '<leader>hs', ':Gitsigns stage_hunk<CR>', { desc = 'Stage hunk' })
          map({ 'n', 'v' }, '<leader>hr', ':Gitsigns reset_hunk<CR>', { desc = 'Reset hunk' })
          map('n', '<leader>hS', gs.stage_buffer, { desc = 'Stage buffer' })
          map('n', '<leader>hu', gs.undo_stage_hunk, { desc = 'Undo stage hunk' })
          map('n', '<leader>hR', gs.reset_buffer, { desc = 'Reset buffer' })
          map('n', '<leader>hp', gs.preview_hunk, { desc = 'Preview hunk' })
          map('n', '<leader>hb', function() gs.blame_line({ full = true }) end, { desc = 'Blame line full' })
          map('n', '<leader>tb', gs.toggle_current_line_blame, { desc = 'Toggle line blame' })
          map('n', '<leader>hd', gs.diffthis, { desc = 'Diff this' })
          map('n', '<leader>hD', function() gs.diffthis('~') end, { desc = 'Diff this ~' })
          map('n', '<leader>td', gs.toggle_deleted, { desc = 'Toggle deleted' })

          -- Text object
          map({ 'o', 'x' }, 'ih', ':<C-U>Gitsigns select_hunk<CR>', { desc = 'Select hunk' })
        end,
      })
    end,
  },

  -- lambdalisue/vim-guise
  {
    'lambdalisue/vim-guise',
    lazy = false,
    init = function()
      local function is_zsh_edit_cmdline(fargs)
        for _, arg in ipairs(fargs or {}) do
          if arg ~= '--' and not vim.startswith(arg, '+') then
            local p = vim.fs.normalize(arg)
            if p:match('/zsh[^/]+%.zsh$') or p:match('^zsh[^/]+%.zsh$') then
              return true
            end
          end
        end
        return false
      end

      local function ensure_non_floating_win()
        local cfg = vim.api.nvim_win_get_config(0)
        if not cfg or not cfg.relative or cfg.relative == '' then
          return
        end
        for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
          local wcfg = vim.api.nvim_win_get_config(w)
          if not wcfg or not wcfg.relative or wcfg.relative == '' then
            pcall(vim.api.nvim_set_current_win, w)
            return
          end
        end
      end

      vim.api.nvim_create_user_command('GuiseOpen', function(opts)
        ensure_non_floating_win()
        local mods = (opts.mods and opts.mods ~= '') and (opts.mods .. ' ') or ''
        local bang = opts.bang and '!' or ''
        local args = (opts.args and opts.args ~= '') and (' ' .. opts.args) or ''
        if is_zsh_edit_cmdline(opts.fargs) then
          local h = math.min(6, math.max(3, math.floor(vim.api.nvim_win_get_height(0) / 2)))
          vim.cmd(mods .. 'aboveleft ' .. h .. 'split' .. bang .. args)
        else
          vim.cmd(mods .. 'vsplit' .. bang .. args)
        end
      end, { nargs = '*', bang = true, complete = 'file', desc = 'Open file from vim-guise' })

      -- 新規インスタンスを起動せず親 Neovim に開く (zsh C-x C-e は上に数行、それ以外は vsplit)
      vim.g.guise_edit_opener = 'GuiseOpen'
    end,
    config = function()
      -- guise.server を確実に起動
      pcall(function()
        require('guise.server').start()
      end)

      -- Git は git config core.editor を EDITOR より優先するため、
      -- 最優先される GIT_EDITOR に guise の EDITOR を設定する
      if vim.env.EDITOR then
        vim.env.GIT_EDITOR = vim.env.EDITOR
      end

      -- 非同期ジョブで git commit を起動するコマンド (:Commit)
      vim.api.nvim_create_user_command('Commit', function(opts)
        local args = { 'git', 'commit' }
        if opts.args and opts.args ~= '' then
          vim.list_extend(args, vim.split(opts.args, '%s+'))
        end

        local editor = vim.env.GIT_EDITOR or vim.env.EDITOR
        local env = {}
        if editor then
          env.GIT_EDITOR = editor
        end

        local job_id = vim.fn.jobstart(args, {
          env = env,
          on_exit = function(_, code)
            if code == 0 then
              vim.notify('Git commit: Done', vim.log.levels.INFO)
            end
          end,
        })
        if job_id <= 0 then
          vim.notify('Git commit: Fail', vim.log.levels.ERROR)
        end
      end, { nargs = '*', desc = 'Run non-blocking git commit via guise' })
    end,
  },
}
