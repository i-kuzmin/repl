" autoload/repl.vim -- talk to a `repl` kernel from the buffer.
"
" Two ways of sending a region:
"   * filter -- the region is replaced by `repl notebook`, which echoes the
"     code back with every '#=>' output block filled in with a fresh answer;
"   * post   -- the region is written to `repl post`, nothing comes back and
"     the buffer is left alone.

let s:fence = '^\s*```'
let s:blank = '^\s*$'
" <plugin>/autoload/repl.vim -> <plugin> -> the repo holding the `repl` script.
let s:bundled = expand('<sfile>:p:h:h:h') . '/repl'

" The `repl` script: g:repl_command, then ./repl, then the copy shipped next
" to this plugin, then whatever is on $PATH.
function! repl#executable() abort
  if !empty(get(g:, 'repl_command', ''))
    return g:repl_command
  endif
  let l:bundled = s:bundled
  if executable(l:bundled)
    return l:bundled
  endif
  return 'repl'
endfunction

" `socket` picks the kernel; when empty, b:repl_socket / g:repl_socket / the
" only running kernel are used.
function! s:command(subcommand, socket) abort
  let l:parts = [repl#executable()]
  let l:socket = !empty(a:socket) ? a:socket
        \ : get(b:, 'repl_socket', get(g:, 'repl_socket', ''))
  if !empty(l:socket)
    let l:parts += ['--socket', shellescape(l:socket)]
  endif
  return join(l:parts + [a:subcommand], ' ')
endfunction

function! s:error(message) abort
  echohl ErrorMsg
  echomsg 'repl: ' . a:message
  echohl None
endfunction

" Run the command with the lines on its standard input. Returns the output, or
" v:null when the command failed (its message is reported).
function! s:run(command, lines) abort
  let l:out = system(a:command, join(a:lines, "\n") . "\n")
  if v:shell_error != 0
    call s:error(substitute(l:out, '\n\+$', '', ''))
    return v:null
  endif
  return l:out
endfunction

" --- kernel selection -------------------------------------------------------
"
" The fence opening a block may say which kernel runs it:
"     ```python {name:some_name, cmd:.venv/bin/python -i}
" `name` is compared with the names of the running kernels, `cmd` (the fence
" type when absent) with their commands. A name that no kernel has, or a
" command that none matches, starts a kernel from `cmd`. Without a name, several
" kernels matching the command is an error.

function! s:log(message) abort
  echomsg 'repl: ' . a:message
endfunction

" The fence line opening the block that contains line `lnum`, or 0.
function! s:opening_fence(lnum) abort
  let l:open = 0
  for l:i in range(1, a:lnum)
    if getline(l:i) =~# s:fence
      let l:open = l:open == 0 ? l:i : 0
    endif
  endfor
  return l:open
endfunction

" Split a fence line into its type and the {key:value, ...} attributes; the
" kernel command is `cmd`, or the type when there is none.
function! s:parse_fence(line) abort
  let l:info = trim(substitute(a:line, s:fence, '', ''))
  let l:type = matchstr(l:info, '^[^{[:space:]]*')
  let l:attrs = {}
  let l:body = matchstr(l:info, '{\zs.*\ze}\s*$')
  for l:item in split(l:body, ',')
    let l:key = trim(matchstr(l:item, '^[^:]*'))
    if !empty(l:key)
      let l:attrs[l:key] = trim(substitute(l:item, '^[^:]*:\?', '', ''))
    endif
  endfor
  let l:cmd = get(l:attrs, 'cmd', '')
  return {'cmd': empty(l:cmd) ? l:type : l:cmd, 'name': get(l:attrs, 'name', '')}
endfunction

" The running kernels as [{socket, name, cmd}]. Kernels that don't answer
" (busy) are left out.
function! s:kernels() abort
  let l:exe = repl#executable()
  let l:out = system(l:exe . ' ls --no-header -o socket')
  if v:shell_error != 0
    return []
  endif
  let l:kernels = []
  for l:socket in split(l:out, "\n")
    let l:info = system(l:exe . ' --socket ' . shellescape(l:socket) . ' get name cmd')
    if v:shell_error != 0
      continue
    endif
    call add(l:kernels, {'socket': l:socket,
          \ 'name': matchstr(l:info, '\%(^\|\n\)name=\zs[^\n]*'),
          \ 'cmd': matchstr(l:info, '\%(^\|\n\)cmd=\zs[^\n]*')})
  endfor
  return l:kernels
endfunction

" Does the kernel command match the fence command: equal, or one is a prefix
" of the other on a word boundary ('bash' vs 'bash -sj').
function! s:cmd_matches(fence, kernel) abort
  let l:short = len(a:fence) < len(a:kernel) ? a:fence : a:kernel
  let l:long = len(a:fence) < len(a:kernel) ? a:kernel : a:fence
  return l:long[: len(l:short) - 1] ==# l:short && l:long[len(l:short)] =~# '\s'
endfunction

" Start a daemonized kernel running `cmd` (called `name` when given) and
" return its socket, or v:null.
function! s:start(cmd, name) abort
  let l:before = map(s:kernels(), 'v:val.socket')
  let l:parts = [repl#executable(), 'kernel', '-d']
  if !empty(a:name)
    let l:parts += ['--name', shellescape(a:name)]
  endif
  let l:out = system(join(l:parts, ' ') . ' ' . a:cmd)
  if v:shell_error != 0
    call s:error('cannot start "' . a:cmd . '": ' . substitute(l:out, '\n\+$', '', ''))
    return v:null
  endif
  for l:kernel in s:kernels()
    if index(l:before, l:kernel.socket) < 0
      call s:log(printf('started kernel %s for "%s"%s', l:kernel.socket, a:cmd,
            \ empty(a:name) ? '' : ' named ' . a:name))
      return l:kernel.socket
    endif
  endfor
  call s:error('started "' . a:cmd . '" but found no new kernel')
  return v:null
endfunction

" The socket of the kernel the block around line `lnum` asks for: '' when it
" asks for none (the default kernel is used), v:null when it can't be had.
" A kernel that is not running yet is started from the fence.
function! s:kernel_for(lnum) abort
  let l:fence = s:opening_fence(a:lnum)
  if l:fence == 0
    return ''
  endif
  let l:want = s:parse_fence(getline(l:fence))
  if empty(l:want.cmd) && empty(l:want.name)
    return ''
  endif
  let l:kernels = s:kernels()

  if !empty(l:want.name)
    let l:found = filter(copy(l:kernels), 'v:val.name ==# l:want.name')
    if !empty(l:found)
      return l:found[0].socket
    endif
    if empty(l:want.cmd)
      call s:error('no kernel named ' . l:want.name . ' and nothing to start')
      return v:null
    endif
    return s:start(l:want.cmd, l:want.name)
  endif

  let l:exact = filter(copy(l:kernels), 'v:val.cmd ==# l:want.cmd')
  let l:found = !empty(l:exact) ? l:exact
        \ : filter(copy(l:kernels), 's:cmd_matches(l:want.cmd, v:val.cmd)')
  if len(l:found) > 1
    call s:error(printf('"%s" matches %d kernels (%s); add name: to the fence',
          \ l:want.cmd, len(l:found), join(map(copy(l:found), 'v:val.socket'), ', ')))
    return v:null
  endif
  if empty(l:found)
    return s:start(l:want.cmd, '')
  endif
  return l:found[0].socket
endfunction

" --- regions ----------------------------------------------------------------

" The paragraph under the cursor: the run of non-blank lines around it.
function! repl#paragraph() abort
  if getline('.') =~# s:blank
    return []
  endif
  let l:first = line('.')
  while l:first > 1 && getline(l:first - 1) !~# s:blank
    let l:first -= 1
  endwhile
  let l:last = line('.')
  while l:last < line('$') && getline(l:last + 1) !~# s:blank
    let l:last += 1
  endwhile
  return [l:first, l:last]
endfunction

" The markdown code block under the cursor, fences included. `notebook`
" keeps the fences in its answer but hides them from the kernel.
function! repl#section() abort
  let l:cursor = line('.')
  let l:start = 0
  for l:lnum in range(1, line('$'))
    if getline(l:lnum) !~# s:fence
      continue
    endif
    if l:start == 0
      let l:start = l:lnum
    else
      if l:cursor >= l:start && l:cursor <= l:lnum
        return [l:start, l:lnum]
      endif
      let l:start = 0
    endif
  endfor
  " An unterminated block still counts, up to the end of the buffer.
  if l:start != 0 && l:cursor >= l:start
    return [l:start, line('$')]
  endif
  return []
endfunction

" --- actions ----------------------------------------------------------------

" Replace lines [first, last] with the answer of `repl notebook`.
function! repl#send(first, last) abort
  let l:socket = s:kernel_for(a:first)
  if l:socket is v:null
    return
  endif
  let l:out = s:run(s:command('notebook', l:socket), getline(a:first, a:last))
  if l:out is v:null
    return
  endif
  let l:lines = split(l:out, "\n", 1)
  if !empty(l:lines) && l:lines[-1] ==# ''
    call remove(l:lines, -1)
  endif
  if empty(l:lines)
    return
  endif
  let l:view = winsaveview()
  call setline(a:first, l:lines[0])
  if a:last > a:first
    call deletebufline('%', a:first + 1, a:last)
  endif
  if len(l:lines) > 1
    call append(a:first, l:lines[1:])
  endif
  call winrestview(l:view)
endfunction

" Write lines [first, last] to `repl post`; the buffer is not touched. Fences
" are dropped first: `post` sends its input to the kernel as it is, and a
" '```bash' line is three backticks to a shell - an unbalanced pair that opens
" a command substitution, swallows the block and leaves a nested shell holding
" the kernel, after which nothing answers any more.
function! repl#post(first, last) abort
  let l:socket = s:kernel_for(a:first)
  if l:socket is v:null
    return
  endif
  let l:lines = filter(getline(a:first, a:last), 'v:val !~# s:fence')
  if empty(filter(copy(l:lines), 'v:val !~# ''^\s*$'''))
    call s:error('nothing to post')
    return
  endif
  if s:run(s:command('post', l:socket), l:lines) is v:null
    return
  endif
  echo printf('repl: posted %d line%s', len(l:lines), len(l:lines) == 1 ? '' : 's')
endfunction

" --- clearing ---------------------------------------------------------------

let s:open = '^\s*#=>\s*$'
" The terminator carries the id of the answer it closes: '#==' or '#==[45]'.
let s:close = '^#==\%(\[[0-9]\+\]\)\?$'

" First line after the output block opened on the line before `start`, i.e. the
" block is [start, result - 1]. The rules are the ones `repl notebook` uses
" when it drops a stale block: comment lines up to a '#==' terminator, or up to
" the first line that is not a comment; blank lines belong to the block only
" when a '#==' still follows.
function! s:block_end(start, limit) abort
  let l:lnum = a:start
  while l:lnum <= a:limit
    let l:line = trim(getline(l:lnum))
    if l:line =~# s:close
      return l:lnum + 1
    endif
    if empty(l:line)
      let l:next = l:lnum
      while l:next <= a:limit && empty(trim(getline(l:next)))
        let l:next += 1
      endwhile
      if l:next <= a:limit && trim(getline(l:next)) =~# s:close
        return l:next + 1
      endif
      return l:lnum
    endif
    if l:line[0] !=# '#'
      return l:lnum
    endif
    let l:lnum += 1
  endwhile
  return l:lnum
endfunction

" Empty every output block in [first, last], keeping its '#=>' opener.
function! repl#clear(first, last) abort
  let l:view = winsaveview()
  let l:last = a:last
  let l:lnum = a:first
  let l:cleared = 0
  while l:lnum <= l:last
    if getline(l:lnum) =~# s:open
      " The block belongs to the '#=>' just found, so it is emptied whole even
      " when the region cuts it in half.
      let l:end = s:block_end(l:lnum + 1, line('$'))
      if l:end > l:lnum + 1
        call deletebufline('%', l:lnum + 1, l:end - 1)
        let l:last = max([l:lnum, l:last - (l:end - l:lnum - 1)])
        let l:cleared += 1
      endif
    endif
    let l:lnum += 1
  endwhile
  call winrestview(l:view)
  echo l:cleared == 0 ? 'repl: no output block to clear'
        \ : printf('repl: cleared %d block%s', l:cleared, l:cleared == 1 ? '' : 's')
endfunction

function! repl#clear_paragraph() abort
  call s:region('clear', 'paragraph')
endfunction

function! repl#clear_section() abort
  call s:region('clear', 'section')
endfunction

function! repl#clear_operator(type) abort
  call repl#clear(line("'["), line("']"))
endfunction

function! s:region(kind, what) abort
  let l:range = a:what ==# 'paragraph' ? repl#paragraph() : repl#section()
  if empty(l:range)
    call s:error(a:what ==# 'paragraph' ? 'no paragraph under the cursor'
          \ : 'no ``` block under the cursor')
    return
  endif
  call call('repl#' . a:kind, l:range)
endfunction

function! repl#send_paragraph() abort
  call s:region('send', 'paragraph')
endfunction

function! repl#send_section() abort
  call s:region('send', 'section')
endfunction

function! repl#post_paragraph() abort
  call s:region('post', 'paragraph')
endfunction

function! repl#post_section() abort
  call s:region('post', 'section')
endfunction

" --- operators (g@) ---------------------------------------------------------

function! repl#send_operator(type) abort
  call repl#send(line("'["), line("']"))
endfunction

function! repl#post_operator(type) abort
  call repl#post(line("'["), line("']"))
endfunction
