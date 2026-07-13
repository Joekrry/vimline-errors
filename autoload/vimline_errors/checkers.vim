vim9script

# Built-in, dependency-light error checkers for vimline-errors.
#
# Each checker shells out to a language's own compiler/interpreter in a
# "check only, don't run" mode -- tools that are already present if you write
# that language, so no linters or language servers need to be installed.
#
# A checker is: { exe, ext, args, parser }
#   exe    - executable to probe with executable() and to run
#   ext    - temp-file extension the tool expects
#   args   - fixed args inserted before the temp filename
#   parser - key selecting the output parser below
# The command run is:  [exe] + args + [tmpfile]

# Python: compile() raises SyntaxError without writing any .pyc (unlike
# py_compile), so it leaves no __pycache__ behind.
const PY_SNIPPET = 'import sys; f = sys.argv[1]; compile(open(f).read(), f, "exec")'

const CHECKERS: dict<dict<any>> = {
  python:     {exe: 'python3', ext: '.py',  args: ['-c', PY_SNIPPET], parser: 'python'},
  c:          {exe: 'gcc',     ext: '.c',   args: ['-fsyntax-only', '-Wall', '-fdiagnostics-parseable-fixits'], parser: 'gcc'},
  cpp:        {exe: 'g++',     ext: '.cpp', args: ['-fsyntax-only', '-Wall', '-fdiagnostics-parseable-fixits'], parser: 'gcc'},
  javascript: {exe: 'node',    ext: '.js',  args: ['--check'], parser: 'node'},
  sh:         {exe: 'bash',    ext: '.sh',  args: ['-n'], parser: 'bash'},
  bash:       {exe: 'bash',    ext: '.sh',  args: ['-n'], parser: 'bash'},
  perl:       {exe: 'perl',    ext: '.pl',  args: ['-c'], parser: 'perl'},
  lua:        {exe: 'luac',    ext: '.lua', args: ['-p'], parser: 'lua'},
}

export def Get(ft: string): dict<any>
  return get(CHECKERS, ft, {})
enddef

export def SupportedFiletypes(): list<string>
  return sort(keys(CHECKERS))
enddef

# Filetypes whose runtime is actually installed on this machine.
export def AvailableFiletypes(): list<string>
  return filter(SupportedFiletypes(), (_, ft) => executable(CHECKERS[ft].exe) != 0)
enddef

export def Command(ft: string, tmpfile: string): list<string>
  var c = CHECKERS[ft]
  return [c.exe] + c.args + [tmpfile]
enddef

def StripAnsi(line: string): string
  return substitute(line, '\e\[[0-9;]*m', '', 'g')
enddef

def Diag(lnum: number, col: number, type: string, text: string): dict<any>
  return {lnum: max([1, lnum]), col: max([1, col]), type: type, text: text}
enddef

# Decode a gcc fix-it replacement string. gcc C-escapes it inside double
# quotes; we only need the handful of escapes it actually emits.
def UnescapeFixit(s: string): string
  var r = substitute(s, '\\\\', "\x01", 'g')   # protect literal backslashes
  r = substitute(r, '\\n', "\n", 'g')
  r = substitute(r, '\\t', "\t", 'g')
  r = substitute(r, '\\"', '"', 'g')
  r = substitute(r, "\x01", '\', 'g')
  return r
enddef

# Build a short, human label for a fix from its range + replacement.
def FixLabel(fix: dict<any>): string
  var shown = substitute(fix.replacement, "\n", '\\n', 'g')
  shown = substitute(shown, "\t", '\\t', 'g')
  if empty(fix.replacement)
    return 'remove'
  elseif fix.col == fix.end_col && fix.lnum == fix.end_lnum
    return $'insert "{shown}"'
  endif
  return $'replace with "{shown}"'
enddef

# Most interpreters only report syntax errors; unlike gcc they do not emit a
# machine-readable edit. Still provide a safe, explicit escape hatch for every
# supported language by offering to comment out the offending line. Native
# compiler fix-its always win, and this fallback is deliberately labelled so
# the user knows exactly what will happen before applying it.
def AddFallbackFixes(parser: string, items: list<dict<any>>, tmpfile: string): list<dict<any>>
  var comment = get({
    python: '#',
    node: '//',
    bash: '#',
    perl: '#',
    lua: '--',
    gcc: '//',
  }, parser, '')
  if empty(comment) || !filereadable(tmpfile)
    return items
  endif
  var source = readfile(tmpfile)
  for item in items
    if has_key(item, 'fix')
      continue
    endif
    var lnum = get(item, 'lnum', 0)
    if lnum < 1 || lnum > len(source)
      continue
    endif
    var original = source[lnum - 1]
    var indent = matchstr(original, '^\s*')
    var body = strpart(original, strlen(indent))
    item.fix = {
      lnum: lnum,
      col: 1,
      end_lnum: lnum,
      end_col: strlen(original) + 1,
      replacement: indent .. comment .. ' ' .. body,
      label: 'comment out line',
    }
  endfor
  return items
enddef

# gcc/g++ diagnostics, plus machine-readable fix-its emitted by
# -fdiagnostics-parseable-fixits:
#   "file.c:LINE:COL: error|warning: message"
#   fix-it:"file.c":{L:C-L:C}:"replacement"
# A fix-it belongs to the diagnostic that most recently preceded it (its range
# may sit on a different line than the message, so we attach by order, not line).
def ParseGcc(lines: list<string>): list<dict<any>>
  var out: list<dict<any>> = []
  var lastIdx = -1
  for raw in lines
    var clean = StripAnsi(raw)
    var m = matchlist(clean, '\v^.*:(\d+):(\d+): (error|warning): (.+)$')
    if !empty(m)
      out->add(Diag(str2nr(m[1]), str2nr(m[2]), m[3] ==# 'error' ? 'E' : 'W', m[4]))
      lastIdx = len(out) - 1
      continue
    endif
    var f = matchlist(clean, '\vfix-it:".*":\{(\d+):(\d+)-(\d+):(\d+)\}:"(.*)"$')
    if !empty(f) && lastIdx >= 0 && !has_key(out[lastIdx], 'fix')
      var fix = {
        lnum: str2nr(f[1]),
        col: str2nr(f[2]),
        end_lnum: str2nr(f[3]),
        end_col: str2nr(f[4]),
        replacement: UnescapeFixit(f[5]),
      }
      fix.label = FixLabel(fix)
      out[lastIdx].fix = fix
    endif
  endfor
  return out
enddef

# python compile(): a traceback ending in
#   File "<tmp>", line N
#     <source>
#          ^
#   SyntaxError: message
def ParsePython(lines: list<string>, tmpfile: string): list<dict<any>>
  var base = fnamemodify(tmpfile, ':t')
  var lnum = 0
  var text = ''
  for raw in lines
    if stridx(raw, base) >= 0 && raw =~ 'line \d\+'
      lnum = str2nr(matchstr(raw, 'line \zs\d\+'))
    endif
    var m = matchlist(raw, '\v^(\a+Error): (.+)$')
    if !empty(m)
      text = m[1] .. ': ' .. m[2]
    endif
  endfor
  return empty(text) ? [] : [Diag(lnum, 1, 'E', text)]
enddef

# node --check: "<tmp>:LINE" then later "SyntaxError: message"
def ParseNode(lines: list<string>, tmpfile: string): list<dict<any>>
  var base = fnamemodify(tmpfile, ':t')
  var lnum = 0
  var text = ''
  for raw in lines
    var line = StripAnsi(raw)
    var m = matchlist(line, '\v^.*' .. escape(base, '.') .. ':(\d+)$')
    if !empty(m)
      lnum = str2nr(m[1])
    endif
    var e = matchlist(line, '\v^(\a+Error): (.+)$')
    if !empty(e)
      text = e[1] .. ': ' .. e[2]
    endif
  endfor
  return empty(text) ? [] : [Diag(lnum, 1, 'E', text)]
enddef

# bash -n: "file: line N: message"
def ParseBash(lines: list<string>): list<dict<any>>
  var out: list<dict<any>> = []
  for raw in lines
    var m = matchlist(raw, '\v: line (\d+): (.+)$')
    if !empty(m)
      out->add(Diag(str2nr(m[1]), 1, 'E', m[2]))
    endif
  endfor
  return out
enddef

# perl -c: "message at file line N, near ..."
def ParsePerl(lines: list<string>): list<dict<any>>
  var out: list<dict<any>> = []
  for raw in lines
    if raw =~ 'had compilation errors'
      continue
    endif
    var m = matchlist(raw, '\v^(.+) at .+ line (\d+)')
    if !empty(m)
      out->add(Diag(str2nr(m[2]), 1, 'E', m[1]))
    endif
  endfor
  return out
enddef

# luac -p: "luac: file:LINE: message"
def ParseLua(lines: list<string>): list<dict<any>>
  var out: list<dict<any>> = []
  for raw in lines
    var m = matchlist(raw, '\v^luac:\s*.+:(\d+): (.+)$')
    if !empty(m)
      out->add(Diag(str2nr(m[1]), 1, 'E', m[2]))
    endif
  endfor
  return out
enddef

# Parse tool output into a list of {lnum, col, type, text} diagnostics.
# ANSI colour is stripped up front -- modern toolchains (e.g. Python 3.14, gcc)
# colourise diagnostics even when writing to a pipe.
export def Parse(parser: string, lines: list<string>, tmpfile: string): list<dict<any>>
  var clean = map(copy(lines), (_, l) => StripAnsi(l))
  var items: list<dict<any>>
  if parser ==# 'gcc'
    items = ParseGcc(clean)
  elseif parser ==# 'python'
    items = ParsePython(clean, tmpfile)
  elseif parser ==# 'node'
    items = ParseNode(clean, tmpfile)
  elseif parser ==# 'bash'
    items = ParseBash(clean)
  elseif parser ==# 'perl'
    items = ParsePerl(clean)
  elseif parser ==# 'lua'
    items = ParseLua(clean)
  else
    items = []
  endif
  return AddFallbackFixes(parser, items, tmpfile)
enddef
