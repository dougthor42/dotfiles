" Implementation for :CopyMode (entrypoint in ~/.vim/plugin/copy_mode.vim).
" Opens the current buffer in a temporary full-screen tab with line numbers,
" whitespace characters, sign gutter, and ALE virtualtext hidden, while leaving
" the original tab's split layout and options untouched.

let s:copy_mode_sessions = get(s:, 'copy_mode_sessions', {})
let s:copy_mode_pending_restore = get(s:, 'copy_mode_pending_restore', [])

function! s:HasAleLock(buffer_number) abort
	for l:active_session in values(s:copy_mode_sessions)
		if l:active_session.ale_disabled && l:active_session.buffer_number == a:buffer_number
			return 1
		endif
	endfor
	return 0
endfunction

function! s:RestoreAleIfUnused(buffer_number) abort
	" Only re-enable ALE if it is still enabled globally, the buffer exists,
	" and no other copy-mode tab is still suppressing ALE for this buffer.
	if !bufexists(a:buffer_number) || !get(g:, 'ale_enabled', 0)
		return
	endif

	if s:HasAleLock(a:buffer_number)
		return
	endif

	" Use ALEEnableBuffer when the buffer is active so ALE immediately re-lints
	" and redraws virtualtext; otherwise re-enable it for the next visit.
	if bufnr('') == a:buffer_number && exists(':ALEEnableBuffer') == 2
		call ale#toggle#EnableBuffer(a:buffer_number)
	else
		call setbufvar(a:buffer_number, 'ale_enabled', 1)
	endif
endfunction

function! s:FinishRestore(session) abort
	" Return focus to the originating tab/window before restoring ALE so
	" ALE's immediate re-lint targets the restored buffer.
	call win_gotoid(a:session.origin_winid)

	if a:session.ale_disabled
		call s:RestoreAleIfUnused(a:session.buffer_number)
	endif
endfunction

function! s:Enter() abort
	let l:origin_winid = win_getid()
	let l:buffer_number = bufnr('')
	let l:saved_view = winsaveview()

	" Save window-local options as a fallback in case all other tabs are
	" closed before exiting copy mode (when :tabclose is not allowed).
	let l:saved_options = {
		\ 'number': &l:number,
		\ 'relativenumber': &l:relativenumber,
		\ 'wrap': &l:wrap,
		\ 'list': &l:list,
		\ 'signcolumn': &l:signcolumn,
		\ 'foldcolumn': &l:foldcolumn,
		\ }

	" Open the buffer in a temporary full-screen tab so sibling splits
	" (e.g. NERDTree or vsplits) cannot leak borders into mouse selections.
	tab split
	setlocal nonumber norelativenumber wrap nolist signcolumn=no foldcolumn=0
	call winrestview(l:saved_view)

	" Disable ALE for this buffer so inline virtualtext is cleared and
	" async linter runs do not redraw it while selecting text.
	" Explicitly call ale#virtualtext#Clear() because ALE's DisableBuffer
	" checks `g:ale_virtualtext_cursor != 0`, which is false for 'all'.
	let l:ale_disabled = 0
	if s:HasAleLock(l:buffer_number)
		let l:ale_disabled = 1
	elseif exists(':ALEDisableBuffer') == 2
		\ && get(g:, 'ale_enabled', 0)
		\ && getbufvar(l:buffer_number, 'ale_enabled', 1)
		call ale#toggle#DisableBuffer(l:buffer_number)
		if exists('*ale#virtualtext#Clear')
			call ale#virtualtext#Clear(l:buffer_number)
		endif
		let l:ale_disabled = 1
	endif

	let l:copy_winid = string(win_getid())
	let t:copy_mode_winid = l:copy_winid
	let s:copy_mode_sessions[l:copy_winid] = {
		\ 'origin_winid': l:origin_winid,
		\ 'buffer_number': l:buffer_number,
		\ 'ale_disabled': l:ale_disabled,
		\ 'saved_options': l:saved_options,
		\ }

	echo 'Copy mode ON'
endfunction

function! s:Exit() abort
	let l:copy_winid = t:copy_mode_winid
	unlet t:copy_mode_winid

	if !has_key(s:copy_mode_sessions, l:copy_winid)
		return
	endif

	let l:session = remove(s:copy_mode_sessions, l:copy_winid)

	if tabpagenr('$') > 1
		tabclose
	else
		" Last remaining tab cannot be closed; restore saved options in place.
		let &l:number = l:session.saved_options.number
		let &l:relativenumber = l:session.saved_options.relativenumber
		let &l:wrap = l:session.saved_options.wrap
		let &l:list = l:session.saved_options.list
		let &l:signcolumn = l:session.saved_options.signcolumn
		let &l:foldcolumn = l:session.saved_options.foldcolumn
	endif

	call s:FinishRestore(l:session)
	echo 'Copy mode OFF'
endfunction

function! s:OnWinClosed(closed_winid) abort
	" Clean up if the user manually closes a copy-mode window (e.g. :q)
	" instead of toggling :CopyMode off.
	if v:exiting isnot v:null || !has_key(s:copy_mode_sessions, a:closed_winid)
		return
	endif

	let l:session = remove(s:copy_mode_sessions, a:closed_winid)

	if get(t:, 'copy_mode_winid', '') ==# a:closed_winid
		unlet t:copy_mode_winid
	endif

	if winnr('$') == 1 && tabpagenr('$') > 1
		" Defer focus/ALE restore until TabClosed finishes closing this tab.
		call add(s:copy_mode_pending_restore, l:session)
	elseif l:session.ale_disabled
		call s:RestoreAleIfUnused(l:session.buffer_number)
	endif
endfunction

function! s:OnTabClosed() abort
	if v:exiting isnot v:null || empty(s:copy_mode_pending_restore)
		return
	endif

	let l:pending_sessions = copy(s:copy_mode_pending_restore)
	let s:copy_mode_pending_restore = []

	for l:session in l:pending_sessions
		call s:FinishRestore(l:session)
	endfor
endfunction

function! copy_mode#Toggle() abort
	if exists('t:copy_mode_winid') && has_key(s:copy_mode_sessions, t:copy_mode_winid)
		call s:Exit()
	else
		call s:Enter()
	endif
endfunction

augroup CopyModeCleanup
	autocmd!
	autocmd WinClosed * call s:OnWinClosed(expand('<amatch>'))
	autocmd TabClosed * call s:OnTabClosed()
augroup END
