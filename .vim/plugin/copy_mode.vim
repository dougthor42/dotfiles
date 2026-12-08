" Copy mode: temporary full-screen tab with line numbers, whitespace chars,
" sign gutter, and ALE virtualtext hidden for clean terminal mouse selection.
" Implementation is lazy-loaded from ~/.vim/autoload/copy_mode.vim.

command! CopyMode call copy_mode#Toggle()
nnoremap <silent> <leader>C :CopyMode<CR>
