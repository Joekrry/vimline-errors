vim9script
# vimline-errors - plugin bootstrap

if exists('g:loaded_vimline_errors')
  finish
endif
g:loaded_vimline_errors = 1

if !has('patch-9.0.0297') || !has('textprop')
  echom 'vimline-errors: requires Vim 9.0.0297+ with +textprop (virtual text support); plugin disabled.'
  finish
endif

command -nargs=1 -complete=customlist,vimline_errors#CompleteCommand
  \ VimlineErrors call vimline_errors#Command(<q-args>)

# Apply the fix-it under the cursor. No default keymap (so we don't steal a key);
# bind it yourself, e.g.  nmap <leader>f <Plug>(vimline-errors-fix)
nnoremap <silent> <Plug>(vimline-errors-fix) <Cmd>call vimline_errors#ApplyFix()<CR>

augroup vimline_errors
  autocmd!
  # Re-render when the cursor moves (cursor-only mode) or colours change.
  autocmd CursorMoved,CursorMovedI * call vimline_errors#OnCursorMoved()
  autocmd BufEnter,BufWinEnter * call vimline_errors#OnBufEnter()
  autocmd ColorScheme * call vimline_errors#OnColorScheme()
  # Built-in source: run a fresh check on open / save / leaving insert, and
  # (debounced) on normal-mode edits.
  autocmd BufReadPost,BufWritePost * call vimline_errors#OnCheckEvent()
  autocmd InsertLeave * call vimline_errors#OnCheckEvent()
  # Re-check (debounced) on every edit, including while typing new code in
  # insert mode, so errors appear/clear as you go.
  autocmd TextChanged,TextChangedI,TextChangedP * call vimline_errors#OnTextChanged()
  # ALE source: re-render after ALE finishes a lint pass.
  autocmd User ALELintPost call vimline_errors#OnAleLintPost()
augroup END

if !exists('g:vimline_errors_config')
  g:vimline_errors_config = {}
endif

call vimline_errors#Setup(g:vimline_errors_config)
