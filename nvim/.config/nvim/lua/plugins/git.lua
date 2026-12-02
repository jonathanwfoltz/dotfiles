local safely = require('mini.misc').safely

safely('later', function()
  -- Also tracks HEAD per buffer, which plugins/visits.lua reads.
  require('mini.git').setup()

  vim.keymap.set(
    'n',
    '<Leader>gb',
    '<Cmd>vert Git blame -- %<CR>',
    { desc = 'Git blame in a split' }
  )

  -- Upstream's recipe: a bare blame split scrolls independently of its source.
  vim.api.nvim_create_autocmd('User', {
    group = vim.api.nvim_create_augroup('git_blame_align', { clear = true }),
    pattern = 'MiniGitCommandSplit',
    desc = 'Align a blame split with the window it came from',
    callback = function(args)
      if args.data.git_subcommand ~= 'blame' then
        return
      end

      local win_src = args.data.win_source
      vim.wo.wrap = false
      vim.fn.winrestview({ topline = vim.fn.line('w0', win_src) })
      vim.api.nvim_win_set_cursor(0, { vim.fn.line('.', win_src), 0 })
      vim.wo[win_src].scrollbind, vim.wo.scrollbind = true, true
    end,
  })

  -- Files with unresolved merge conflicts. builtin.cli streams the output.
  local pick = require('mini.pick')
  pick.registry.conflicts = function()
    return pick.builtin.cli(
      { command = { 'git', 'diff', '--name-only', '--diff-filter=U' } },
      { source = { name = 'Conflicts' } }
    )
  end

  vim.keymap.set('n', '<Leader>pc', pick.registry.conflicts, { desc = 'Pick conflicted files' })

  -- Every uncommitted hunk in the repository, where mini.diff's [h/]h walk one
  -- buffer. An unmerged path has no stage 0, so `git diff --patch` emits a
  -- combined diff (`@@@ ... @@@`) that mini.extra's hunk parser does not match
  -- -- mid conflict the picker is always empty. Fall back to the conflict
  -- blocks themselves so the one key keeps working; `:Pick git_hunks` still
  -- reaches the raw picker.
  local function git_lines(...)
    local out = vim.fn.systemlist({ 'git', ... })
    if vim.v.shell_error ~= 0 then
      return nil
    end
    return out
  end

  -- Region items: mini.pick's default show/preview/choose handle them, where
  -- git_hunks needs custom ones because its items are diff text.
  local function conflict_items(root, paths)
    local items = {}
    for _, rel in ipairs(paths) do
      local n = #items
      local ok, lines = pcall(vim.fn.readfile, root .. '/' .. rel)
      if ok then
        local start
        for i, l in ipairs(lines) do
          if l:find('^<<<<<<< ') ~= nil then
            start = i
          elseif l:find('^>>>>>>> ') ~= nil and start ~= nil then
            items[#items + 1] = {
              path = rel,
              lnum = start,
              col = 1,
              end_lnum = i,
              end_col = 1,
              text = string.format('%s:%d %s', rel, start, lines[start]),
            }
            start = nil
          end
        end
      end

      -- Delete/modify, add/add on a binary, or markers already resolved by
      -- hand: still unmerged, so it must not drop out of the list.
      if #items == n then
        items[#items + 1] = {
          path = rel,
          lnum = 1,
          col = 1,
          text = string.format('%s:1 (unmerged, no conflict markers)', rel),
        }
      end
    end
    return items
  end

  -- Required for its return value so this file stays order-free.
  pick.registry.hunks = function()
    local root = git_lines('rev-parse', '--show-toplevel')
    if root == nil then
      return vim.notify('Not inside a git repository', vim.log.levels.WARN)
    end

    local unmerged = git_lines('diff', '--name-only', '--diff-filter=U') or {}
    if #unmerged == 0 then
      return require('mini.extra').pickers.git_hunks()
    end

    return pick.start({
      source = {
        items = conflict_items(root[1], unmerged),
        name = 'Git conflicts',
        cwd = root[1],
      },
    })
  end

  vim.keymap.set('n', '<Leader>pH', pick.registry.hunks, { desc = 'Pick git hunks' })

  -- Resolving the conflict under the cursor, zdiff3 or two-way.
  -- NOTE: sides are named by position, not ours/theirs -- pull rebases, and
  -- during a rebase git's "ours" is the upstream. The marker's own label is
  -- echoed after each keep instead.
  local function is_marker(line, ch)
    local m = ch:rep(7)
    return line:sub(1, 7) == m and (#line == 7 or line:sub(8, 8) == ' ')
  end

  -- Every complete conflict in `lines`, as marker line numbers: start (<),
  -- base (|, zdiff3 only), mid (=) and finish (>). A block that a new `<`
  -- interrupts is malformed and dropped.
  local function scan(lines)
    local found, c = {}, nil
    for i, line in ipairs(lines) do
      if is_marker(line, '<') then
        c = { start = i }
      elseif c == nil then
        -- Outside a conflict: nothing else is a marker.
      elseif is_marker(line, '|') and c.base == nil and c.mid == nil then
        c.base = i
      elseif line == '=======' and c.mid == nil then
        c.mid = i
      elseif is_marker(line, '>') and c.mid ~= nil then
        c.finish = i
        found[#found + 1] = c
        c = nil
      end
    end
    return found
  end

  local function conflict_at(lnum)
    local lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
    local c
    for _, cand in ipairs(scan(lines)) do
      if cand.start <= lnum and lnum <= cand.finish then
        c = cand
        break
      end
    end
    if c == nil then
      return nil
    end
    local function label(i)
      return vim.trim(lines[i]:sub(9))
    end
    local function slice(from, to)
      return vim.list_slice(lines, from, to)
    end
    c.upper = slice(c.start + 1, (c.base or c.mid) - 1)
    c.lower = slice(c.mid + 1, c.finish - 1)
    c.upper_label, c.lower_label = label(c.start), label(c.finish)
    if c.base ~= nil then
      c.base_lines = slice(c.base + 1, c.mid - 1)
      c.base_label = label(c.base)
    end
    return c
  end

  local function keep(side)
    local c = conflict_at(vim.fn.line('.'))
    if c == nil then
      return vim.notify('No conflict under cursor', vim.log.levels.WARN)
    end
    local chosen, from
    if side == 'upper' then
      chosen, from = c.upper, c.upper_label
    elseif side == 'lower' then
      chosen, from = c.lower, c.lower_label
    elseif side == 'base' then
      if c.base_lines == nil then
        return vim.notify('Conflict has no base section (not zdiff3)', vim.log.levels.WARN)
      end
      chosen, from = c.base_lines, c.base_label
    else
      chosen = vim.list_extend(vim.list_slice(c.upper), c.lower)
      from = c.upper_label .. ' + ' .. c.lower_label
    end
    vim.api.nvim_buf_set_lines(0, c.start - 1, c.finish, false, chosen)
    vim.api.nvim_win_set_cursor(0, { c.start, 0 })
    vim.notify(('Kept %s: %s'):format(side, from ~= '' and from or '(no label)'))
  end

  local keeps = {
    u = { 'upper', 'Keep upper side of conflict (<<<<<<<)' },
    l = { 'lower', 'Keep lower side of conflict (>>>>>>>)' },
    b = { 'base', 'Keep base of conflict (|||||||)' },
    a = { 'all', 'Keep upper then lower side of conflict' },
  }
  for key, k in pairs(keeps) do
    vim.keymap.set('n', '<Leader>k' .. key, function()
      keep(k[1])
    end, { desc = k[2] })
  end

  local function jump(flags)
    for _ = 1, vim.v.count1 do
      if vim.fn.search([[^<<<<<<<\( \|$\)]], flags) == 0 then
        return vim.notify('No more conflicts in this buffer')
      end
    end
  end
  vim.keymap.set('n', ']x', function()
    jump('sW')
  end, { desc = 'Next conflict' })
  vim.keymap.set('n', '[x', function()
    jump('sbW')
  end, { desc = 'Previous conflict' })

  -- Each side of a conflict gets its own background, its marker line a bold
  -- version of it, and the marker the key that keeps that side. Linked to the
  -- Diff* groups so any colorscheme gets matching colors.
  local sides = {
    Upper = { link = 'DiffAdd', hint = '<Leader>ku keep upper' },
    Base = { link = 'DiffDelete', hint = '<Leader>kb keep base' },
    Lower = { link = 'DiffChange', hint = '<Leader>kl keep lower' },
  }
  local function set_hl()
    for name, side in pairs(sides) do
      vim.api.nvim_set_hl(0, 'GitConflict' .. name, { link = side.link, default = true })
      local src = vim.api.nvim_get_hl(0, { name = side.link, link = false })
      vim.api.nvim_set_hl(
        0,
        'GitConflict' .. name .. 'Marker',
        { bg = src.bg, fg = src.fg, bold = true, default = true }
      )
    end
    vim.api.nvim_set_hl(0, 'GitConflictHint', { link = 'Comment', default = true })
  end
  set_hl()

  local ns = vim.api.nvim_create_namespace('git_conflict')

  local function mark(buf, row, group)
    vim.api.nvim_buf_set_extmark(buf, ns, row - 1, 0, { line_hl_group = group })
  end

  local function marker(buf, row, name, hint)
    vim.api.nvim_buf_set_extmark(buf, ns, row - 1, 0, {
      line_hl_group = 'GitConflict' .. name .. 'Marker',
      virt_text = { { '  ' .. hint, 'GitConflictHint' } },
    })
  end

  -- Markers break every parser, so while a buffer has conflicts its
  -- diagnostics are noise; they come back once the last one is resolved.
  -- Only diagnostics this hid are re-enabled.
  local function refresh(buf)
    if not vim.api.nvim_buf_is_valid(buf) or vim.bo[buf].buftype ~= '' then
      return
    end
    vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    local found = scan(vim.api.nvim_buf_get_lines(buf, 0, -1, false))

    for _, c in ipairs(found) do
      local upper_end = (c.base or c.mid) - 1
      marker(buf, c.start, 'Upper', sides.Upper.hint)
      for row = c.start + 1, upper_end do
        mark(buf, row, 'GitConflictUpper')
      end
      if c.base ~= nil then
        marker(buf, c.base, 'Base', sides.Base.hint)
        for row = c.base + 1, c.mid - 1 do
          mark(buf, row, 'GitConflictBase')
        end
      end
      marker(buf, c.mid, 'Lower', '<Leader>ka keep both')
      for row = c.mid + 1, c.finish - 1 do
        mark(buf, row, 'GitConflictLower')
      end
      marker(buf, c.finish, 'Lower', sides.Lower.hint)
    end

    if #found > 0 and vim.diagnostic.is_enabled({ bufnr = buf }) then
      vim.diagnostic.enable(false, { bufnr = buf })
      vim.b[buf].conflict_hid_diagnostics = true
    elseif #found == 0 and vim.b[buf].conflict_hid_diagnostics then
      vim.diagnostic.enable(true, { bufnr = buf })
      vim.b[buf].conflict_hid_diagnostics = nil
    end
  end

  local group = vim.api.nvim_create_augroup('git_conflict', { clear = true })
  vim.api.nvim_create_autocmd('ColorScheme', {
    group = group,
    desc = 'Redefine conflict highlights for the new colorscheme',
    callback = set_hl,
  })
  vim.api.nvim_create_autocmd({ 'BufEnter', 'BufWritePost', 'TextChanged', 'InsertLeave' }, {
    group = group,
    desc = 'Highlight conflict sides and hide diagnostics while conflicted',
    callback = function(args)
      refresh(args.buf)
    end,
  })
  -- This file loads 'later', after the first buffer's BufEnter.
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) then
      refresh(buf)
    end
  end
end)
