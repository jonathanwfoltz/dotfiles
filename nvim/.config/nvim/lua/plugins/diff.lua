local safely = require('mini.misc').safely

safely('later', function()
  local diff = require('mini.diff')
  diff.setup()

  -- The git source diffs against the index (`git show :0:<file>`), and an
  -- unmerged path has no stage 0: mid merge or rebase the reference is unset,
  -- so a conflicted buffer has no hunks and [h/]h do nothing. Fall back to
  -- stage 2, the side checked out as HEAD, so hunks show everything the merge
  -- brought in -- conflict blocks and the parts git merged cleanly alike.
  -- The git source looks set_ref_text up on each call, so wrapping it here
  -- catches every reset, including the ones its index watcher makes.
  -- NOTE: `gh` (apply) still fails on such a buffer: git cannot stage a patch
  -- onto an unmerged path. Resolve the file and `git add` it instead.
  local set_ref_text = diff.set_ref_text
  diff.set_ref_text = function(buf_id, text)
    if text == nil and vim.api.nvim_buf_is_valid(buf_id) and vim.bo[buf_id].buftype == '' then
      local path = vim.api.nvim_buf_get_name(buf_id)
      if path ~= '' then
        -- pcall: vim.system throws when the file's directory is gone.
        local ok, res = pcall(function()
          return vim
            .system(
              { 'git', 'show', ':2:./' .. vim.fs.basename(path) },
              { cwd = vim.fs.dirname(path), text = true }
            )
            :wait()
        end)
        if ok and res.code == 0 then
          text = res.stdout:gsub('\r\n', '\n')
        end
      end
    end
    return set_ref_text(buf_id, text)
  end

  -- The overlay is the one feature with no default mapping.
  vim.keymap.set('n', '<Leader>vd', function()
    diff.toggle_overlay(0)
  end, { desc = 'View diff overlay' })
end)
