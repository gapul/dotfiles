-- T-Code with the helpers the dedicated T-Code environments have (tc2 on Emacs): mazegaki
-- conversion, bushu composition, and the stroke-help table. The system-wide fcitx5 T-Code on the
-- NixOS laptop is only the bare stroke table (nix/pkgs/fcitx5-tcode-table.nix).
--
-- Insert mode:
--   <C-^>         T-Code on/off (Vim's standard keymap toggle; turns skkeleton off first)
--   fj ... Space  prefix mazegaki: fj marks where the reading starts, Space converts
--   18 28 38 48   postfix mazegaki of the last 1-4 characters (as in tc2)
--   29 39 49 59   the same for inflected words (the okurigana is not counted)
--   jf            postfix bushu composition of the last two characters (木口 jf → 杏)
-- Normal mode (<leader>T…):
--   ?  stroke help for the character under the cursor   b  bushu composition before the cursor
--   t  kanji table
-- Candidates are picked with <C-n>/<C-p> and <C-y>; the stroke help opens after a conversion.
--
-- tcvime's own default mappings sit under mapleader, which LazyVim sets to <Space>, so they are
-- turned off and the T-Code ones above are defined instead.
return {
  {
    "deton/tcvime",
    event = "VeryLazy",
    init = function()
      vim.g.tcvime_keymap = "tcode"
      vim.g.tcvime_no_default_key_mappings = 1
    end,
    config = function()
      vim.cmd([[
        " The keymap's own lmaps are buffer-local and win over global ones, so these are <buffer>
        " too. tcvime calls this only when a buffer's 'keymap' changes, but a new buffer copies
        " 'keymap' and 'iminsert' from the current one without that, so TcvimeEnsureMaps() also
        " runs on every InsertEnter.
        function! TcvimeCustomKeymap()
          lmap <buffer> <silent> fj <C-R>=tcvime#InputStart()<CR>
          lmap <buffer> <silent> jf <C-G>u<C-R>=tcvime#InputConvertBushu(col('.'))<CR>
          lmap <buffer> <silent> 18 <C-R>=tcvime#InputPostConvert(1, 0)<CR>
          lmap <buffer> <silent> 28 <C-R>=tcvime#InputPostConvert(2, 0)<CR>
          lmap <buffer> <silent> 38 <C-R>=tcvime#InputPostConvert(3, 0)<CR>
          lmap <buffer> <silent> 48 <C-R>=tcvime#InputPostConvert(4, 0)<CR>
          lmap <buffer> <silent> 29 <C-R>=tcvime#InputPostConvert(2, 1)<CR>
          lmap <buffer> <silent> 39 <C-R>=tcvime#InputPostConvert(3, 1)<CR>
          lmap <buffer> <silent> 49 <C-R>=tcvime#InputPostConvert(4, 1)<CR>
          lmap <buffer> <silent> 59 <C-R>=tcvime#InputPostConvert(5, 1)<CR>
        endfunction

        " Space converts the reading marked with fj, or inserts a space when nothing is marked.
        function! OnTcvimeEnableKeymap()
          call TcvimeCustomKeymap()
          imap <buffer> <silent> <Space> <C-G>u<Plug>TcvimeIConvOrSpace
        endfunction

        function! OnTcvimeDisableKeymap()
          silent! iunmap <buffer> <Space>
          TcvimeCloseHelp
        endfunction

        function! TcvimeEnsureMaps()
          if &l:keymap !=# 'tcode'
            return
          endif
          call TcvimeCustomKeymap()
          if &iminsert
            imap <buffer> <silent> <Space> <C-G>u<Plug>TcvimeIConvOrSpace
          else
            silent! iunmap <buffer> <Space>
          endif
        endfunction
      ]])

      vim.keymap.set("i", "<C-^>", function()
        if vim.bo.iminsert ~= 0 then
          return "<Plug>TcvimeIDisableKeymap"
        end
        local ok, skk_on = pcall(vim.fn["skkeleton#is_enabled"])
        if ok and skk_on then
          return "<Plug>(skkeleton-disable)<Plug>TcvimeIEnableKeymap"
        end
        return "<Plug>TcvimeIEnableKeymap"
      end, { expr = true, remap = true, desc = "T-Code on/off" })

      local group = vim.api.nvim_create_augroup("tcvime", { clear = true })
      vim.api.nvim_create_autocmd("InsertEnter", {
        group = group,
        callback = function()
          vim.fn.TcvimeEnsureMaps()
        end,
      })

      -- A new buffer copies 'iminsert' from the one it was opened from; start every buffer with
      -- T-Code off instead.
      vim.api.nvim_create_autocmd("BufEnter", {
        group = group,
        callback = function()
          if not vim.b.tcvime_seen then
            vim.b.tcvime_seen = true
            vim.bo.iminsert = 0
          end
        end,
      })

      -- skkeleton (<C-j>) and the T-Code lmap must not both be on.
      vim.api.nvim_create_autocmd("User", {
        pattern = "skkeleton-enable-pre",
        group = group,
        callback = function()
          if vim.bo.iminsert ~= 0 then
            vim.bo.iminsert = 0
            vim.fn.OnTcvimeDisableKeymap()
          end
        end,
      })

      vim.keymap.set("n", "<leader>T?", "<Plug>TcvimeNHelp", { desc = "T-Code stroke help" })
      vim.keymap.set("x", "<leader>T?", "<Plug>TcvimeVHelp", { desc = "T-Code stroke help" })
      vim.keymap.set("n", "<leader>Tb", "<Plug>TcvimeNBushu", { desc = "T-Code bushu composition" })
      vim.keymap.set("n", "<leader>Tt", "<Plug>TcvimeNKanjiTable", { desc = "T-Code kanji table" })
    end,
  },
}
