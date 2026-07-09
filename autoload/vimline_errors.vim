vim9script

# vimline-errors
# Inline error diagnostics for native Vim, drawn as Vim 9 text-property virtual
# text. Self-contained by default: it runs each language's own compiler/
# interpreter in check-only mode (see autoload/vimline_errors/checkers.vim), so
# no linters or language servers need installing. Optionally reads from ALE
# instead (let g:vimline_errors_config = {'source': 'ale'}).

import autoload 'vimline_errors/config.vim' as Cfg
import autoload 'vimline_errors/checkers.vim' as Checkers

const PROP_TYPES: list<string> = [
  'VimlineError',
  'VimlineWarn',
  'VimlineInfo',
]

var config: dict<any> = Cfg.GetDefaults()
var savedUserConfig: dict<any> = {}
var enabled: bool = true
var cursorTimer: number = -1
var lastPos: list<number> = [-1, -1, -1]
var aleVtOverridden: bool = false
var hadAleVtCursor: bool = false
var savedAleVtCursor: any = null
var warnedNoAle: bool = false

# Built-in-source state: diagnostics collected per buffer, and the running
# checker job / debounce timer per buffer (so a new edit supersedes an old run).
var diagnostics: dict<list<dict<any>>> = {}
var checkJobs: dict<job> = {}
var checkTimers: dict<number> = {}
# The buffer's changedtick at the moment its lines were snapshotted for the
# in-flight check (checkTick), and the tick the currently-published diagnostics
# were computed against (diagTick). Fix-it columns are only valid against that
# snapshot, so ApplyFix refuses when the buffer has changed since.
var checkTick: dict<number> = {}
var diagTick: dict<number> = {}

# ---------------------------------------------------------------------------
# Config / setup
# ---------------------------------------------------------------------------

def ApplyConfig(userConfig: dict<any>): void
  var merged = Cfg.GetDefaults()
  if has_key(userConfig, 'preset')
    merged.signs = Cfg.GetPreset(userConfig.preset)
  endif
  merged = Cfg.Merge(merged, userConfig)
  config = merged
  enabled = merged.enabled
  DefineHighlights()
  DefinePropTypes()
enddef

export def Setup(userConfig: dict<any> = {}): void
  savedUserConfig = deepcopy(userConfig)
  ApplyConfig(userConfig)
  if enabled
    Enable()
  endif
enddef

export def Reset(): void
  ApplyConfig(savedUserConfig)
  if enabled
    RenderAll()
  endif
enddef

export def GetConfig(): dict<any>
  return deepcopy(config)
enddef

# ---------------------------------------------------------------------------
# Highlights / text-property types
# ---------------------------------------------------------------------------

export def OnColorScheme(): void
  DefineHighlights()
enddef

def DefineHighlights(): void
  highlight default VimlineError guifg=#e06c75 ctermfg=204
  highlight default VimlineWarn  guifg=#e5c07b ctermfg=180
  highlight default VimlineInfo  guifg=#61afef ctermfg=39
  highlight default link VimlineArrow Comment
enddef

def DefinePropTypes(): void
  var byType: dict<string> = {
    VimlineError: config.hi.error,
    VimlineWarn: config.hi.warn,
    VimlineInfo: config.hi.info,
  }
  for [name, hlName] in items(byType)
    if empty(prop_type_get(name))
      prop_type_add(name, {highlight: hlName})
    else
      prop_type_change(name, {highlight: hlName})
    endif
  endfor
enddef

# ---------------------------------------------------------------------------
# Diagnostic sources
# ---------------------------------------------------------------------------

def ShouldSkipBuffer(bufnr: number): bool
  var ft = getbufvar(bufnr, '&filetype')
  return index(config.disabled_ft, ft) >= 0
enddef

def SeverityRank(type: string): number
  var idx = index(config.severity, type)
  return idx >= 0 ? idx : 99
enddef

def ComparePriority(a: dict<any>, b: dict<any>): number
  var ra = SeverityRank(get(a, 'type', 'E'))
  var rb = SeverityRank(get(b, 'type', 'E'))
  if ra != rb
    return ra - rb
  endif
  return get(a, 'col', 0) - get(b, 'col', 0)
enddef

def SeverityFilter(items: list<dict<any>>): list<dict<any>>
  return filter(copy(items), (_, v) => index(config.severity, get(v, 'type', 'E')) >= 0)
enddef

def GetAleDiagnostics(bufnr: number): list<dict<any>>
  # Call ALE directly rather than gating on exists('*ale#engine#GetLoclist'):
  # that returns 0 until ALE's autoload script has actually been sourced, which
  # would make us falsely report ALE missing on early cursor/buffer events.
  # Invoking the name triggers the autoload; a genuine absence throws E117.
  var items: list<any>
  try
    items = call('ale#engine#GetLoclist', [bufnr])
  catch /E117:/
    if !warnedNoAle
      warnedNoAle = true
      echomsg 'vimline-errors: source is "ale" but ALE is not installed.'
    endif
    return []
  endtry
  return SeverityFilter(filter(copy(items), (_, v) => get(v, 'bufnr', bufnr) == bufnr))
enddef

# Returns the diagnostics to render for a buffer, from whichever source is
# configured. The built-in source reads the store populated by RunCheck().
def GetDiagnostics(bufnr: number): list<dict<any>>
  if config.source ==# 'ale'
    return GetAleDiagnostics(bufnr)
  endif
  return SeverityFilter(get(diagnostics, string(bufnr), []))
enddef

# ---------------------------------------------------------------------------
# Built-in checker source (runs the language's own compiler/interpreter)
# ---------------------------------------------------------------------------

def FinishCheck(bufnr: number, thisJob: job, tmpfile: string, parser: string, output: list<string>): void
  delete(tmpfile)
  var key = string(bufnr)
  # A superseded check's exit callback still fires after job_stop(), carrying
  # stale output. Only the buffer's current job may publish results, otherwise
  # an old run (with a since-fixed error) would clobber the fresh one -- and a
  # blind remove() would throw E716 on the second callback, aborting the render
  # that clears the error. Ignore anything that is not the current job.
  if !has_key(checkJobs, key) || checkJobs[key] != thisJob
    return
  endif
  checkJobs->remove(key)
  if !bufexists(bufnr)
    return
  endif
  diagnostics[key] = Checkers.Parse(parser, output, tmpfile)
  diagTick[key] = get(checkTick, key, -1)
  if enabled
    RenderBuffer(bufnr)
  endif
enddef

# Run the built-in checker for a buffer asynchronously and render on completion.
export def RunCheck(bufnr: number): void
  if config.source !=# 'builtin' || !enabled || !bufexists(bufnr) || !bufloaded(bufnr)
    return
  endif
  if ShouldSkipBuffer(bufnr)
    return
  endif
  var ft = getbufvar(bufnr, '&filetype')
  var checker = Checkers.Get(ft)
  if empty(checker) || !executable(checker.exe)
    return
  endif

  # Supersede any in-flight check for this buffer.
  var key = string(bufnr)
  if has_key(checkJobs, key) && job_status(checkJobs[key]) ==# 'run'
    job_stop(checkJobs[key])
  endif

  var tmpfile = tempname() .. checker.ext
  writefile(getbufline(bufnr, 1, '$'), tmpfile)
  checkTick[key] = getbufvar(bufnr, 'changedtick')
  var cmd = Checkers.Command(ft, tmpfile)
  var parser: string = checker.parser
  var output: list<string> = []

  var newJob = job_start(cmd, {
    out_cb: (_, msg) => add(output, msg),
    err_cb: (_, msg) => add(output, msg),
    exit_cb: (j, _) => FinishCheck(bufnr, j, tmpfile, parser, output),
  })
  checkJobs[key] = newJob
enddef

# Debounced check, for the "as you type" path.
def ScheduleCheck(bufnr: number): void
  var key = string(bufnr)
  if has_key(checkTimers, key)
    timer_stop(checkTimers[key])
  endif
  var delay = get(config, 'check_delay', 300)
  if delay <= 0
    RunCheck(bufnr)
  else
    checkTimers[key] = timer_start(delay, (_) => RunCheck(bufnr))
  endif
enddef

def GroupByLine(items: list<dict<any>>): dict<list<dict<any>>>
  var grouped: dict<list<dict<any>>> = {}
  for it in items
    var key = string(get(it, 'lnum', 1))
    if !has_key(grouped, key)
      grouped[key] = []
    endif
    add(grouped[key], it)
  endfor
  for key in keys(grouped)
    sort(grouped[key], ComparePriority)
  endfor
  return grouped
enddef

export def GetDiagnosticUnderCursor(): dict<any>
  var bufnr = bufnr('%')
  var ln = line('.')
  var matches = filter(GetDiagnostics(bufnr), (_, v) => get(v, 'lnum', -1) == ln)
  if empty(matches)
    return {}
  endif
  sort(matches, ComparePriority)
  return matches[0]
enddef

# The highest-priority diagnostic on the cursor line that carries an applicable
# fix-it, or {} if none.
def FixableDiagUnderCursor(): dict<any>
  var bufnr = bufnr('%')
  var ln = line('.')
  var matches = filter(GetDiagnostics(bufnr),
    (_, v) => get(v, 'lnum', -1) == ln && has_key(v, 'fix'))
  if empty(matches)
    return {}
  endif
  sort(matches, ComparePriority)
  return matches[0]
enddef

# Apply the fix-it for the diagnostic under the cursor, in one keystroke.
# Fix columns are only valid against the buffer snapshot the checker ran on, so
# we refuse (and re-check) if the buffer has changed since that snapshot.
export def ApplyFix(): void
  var bufnr = bufnr('%')
  if config.source !=# 'builtin'
    echomsg 'vimline-errors: fix-its are only available with the built-in source'
    return
  endif
  var diag = FixableDiagUnderCursor()
  if empty(diag)
    echomsg 'vimline-errors: no fix available on this line'
    return
  endif
  var key = string(bufnr)
  if get(diagTick, key, -1) != getbufvar(bufnr, 'changedtick')
    echomsg 'vimline-errors: buffer changed since last check; re-checking'
    RunCheck(bufnr)
    return
  endif
  var fix = diag.fix
  if fix.lnum != fix.end_lnum
    echomsg 'vimline-errors: multi-line fixes are not supported yet'
    return
  endif
  var line = get(getbufline(bufnr, fix.lnum), 0, '')
  # gcc ranges are byte columns, 1-based, [col, end_col) (end is one past).
  # An insertion has col == end_col.
  var newline = strpart(line, 0, fix.col - 1)
    .. fix.replacement
    .. strpart(line, fix.end_col - 1)
  setbufline(bufnr, fix.lnum, newline)
  echomsg 'vimline-errors: applied fix — ' .. get(fix, 'label', '')
  RunCheck(bufnr)
enddef

# ---------------------------------------------------------------------------
# Rendering
# ---------------------------------------------------------------------------

def IconFor(type: string): string
  var icon = type ==# 'E' ? config.signs.error
    : type ==# 'W' ? config.signs.warn
    : config.signs.info
  return empty(icon) ? '' : icon .. ' '
enddef

def PropTypeFor(type: string): string
  return type ==# 'E' ? 'VimlineError'
    : type ==# 'W' ? 'VimlineWarn'
    : 'VimlineInfo'
enddef

def TrimMessage(text: string): string
  return substitute(text, '\n\+', ' ', 'g')
enddef

def TruncateForWindow(bufnr: number, lnum: number, text: string): string
  if config.overflow.mode ==# 'none'
    return text
  endif
  var wins = win_findbuf(bufnr)
  var winw = !empty(wins) ? winwidth(wins[0]) : &columns
  var lineText = get(getbufline(bufnr, lnum), 0, '')
  var lineW = strdisplaywidth(lineText)
  var available = winw - lineW - config.overflow.padding
  if available <= 1 || strdisplaywidth(text) <= available
    return text
  endif
  var truncated = ''
  var w = 0
  for ch in split(text, '\zs')
    var cw = strdisplaywidth(ch)
    if w + cw > available - 1
      break
    endif
    truncated ..= ch
    w += cw
  endfor
  return truncated .. '…'
enddef

def BufLineCount(bufnr: number): number
  var info = getbufinfo(bufnr)
  return empty(info) ? 0 : info[0].linecount
enddef

def RenderLine(bufnr: number, lnum: number, lineItems: list<dict<any>>): void
  if empty(lineItems)
    return
  endif
  # Diagnostics can outlive the lines they point at (ALE lints asynchronously,
  # so after deleting lines the loclist is briefly stale). prop_add() throws
  # E966 on an out-of-range line, which would spam errors on every cursor move,
  # so skip anything past the current end of the buffer.
  if lnum < 1 || lnum > BufLineCount(bufnr)
    return
  endif
  var primary = lineItems[0]
  var extraCount = len(lineItems) - 1
  var stackExtras = extraCount > 0 && config.multilines.enabled && config.show_all_diags_on_cursorline

  var suffix = ''
  if extraCount > 0 && !stackExtras && config.add_messages.display_count
    suffix = $' (+{extraCount})'
  endif

  var arrow = config.signs.arrow
  var arrowPart = empty(arrow) ? '' : arrow .. ' '
  # When gcc offers a machine-applicable fix, advertise it inline. The hint is
  # part of the same virtual text (so it truncates last, with the message).
  var fixHint = ''
  var fixGlyph = get(config.signs, 'fix', '')
  if has_key(primary, 'fix') && !empty(fixGlyph)
    fixHint = '  ' .. fixGlyph .. ' ' .. get(primary.fix, 'label', 'fix available')
  endif
  var text = ' ' .. arrowPart .. IconFor(get(primary, 'type', 'E'))
    .. TrimMessage(get(primary, 'text', '')) .. suffix .. fixHint
  text = TruncateForWindow(bufnr, lnum, text)

  # Belt-and-suspenders: even with the line guard above, tolerate any prop_add
  # failure (e.g. a concurrent buffer change) rather than surfacing it on a
  # render that fires on every cursor move.
  try
    prop_add(lnum, 0, {
      type: PropTypeFor(get(primary, 'type', 'E')),
      text: text,
      bufnr: bufnr,
    })

    if stackExtras
      for i in range(1, len(lineItems) - 1)
        var it = lineItems[i]
        var connector = i == len(lineItems) - 1 ? config.signs.vertical_end : config.signs.vertical
        var subText = ' ' .. connector .. ' ' .. IconFor(get(it, 'type', 'E')) .. TrimMessage(get(it, 'text', ''))
        subText = TruncateForWindow(bufnr, lnum, subText)
        prop_add(lnum, 0, {
          type: PropTypeFor(get(it, 'type', 'E')),
          text: subText,
          bufnr: bufnr,
          text_align: 'below',
        })
      endfor
    endif
  catch
    # swallow: a stale render is better than an error on every keystroke
  endtry
enddef

def ClearBuffer(bufnr: number): void
  if !bufexists(bufnr) || !bufloaded(bufnr)
    return
  endif
  prop_remove({types: PROP_TYPES, all: true, bufnr: bufnr})
enddef

export def RenderBuffer(bufnr: number): void
  if !enabled || !bufexists(bufnr) || !bufloaded(bufnr)
    return
  endif
  ClearBuffer(bufnr)
  if ShouldSkipBuffer(bufnr)
    return
  endif
  var items = GetDiagnostics(bufnr)
  if empty(items)
    return
  endif
  var grouped = GroupByLine(items)

  if config.cursor_only
    var cursorLines: dict<bool> = {}
    for w in win_findbuf(bufnr)
      cursorLines[string(line('.', w))] = true
    endfor
    for key in keys(cursorLines)
      if has_key(grouped, key)
        RenderLine(bufnr, str2nr(key), grouped[key])
      endif
    endfor
  else
    for [key, lineItems] in items(grouped)
      RenderLine(bufnr, str2nr(key), lineItems)
    endfor
  endif
enddef

def RenderAll(): void
  for b in getbufinfo({buflisted: 1})
    if bufloaded(b.bufnr)
      RenderBuffer(b.bufnr)
    endif
  endfor
enddef

def ClearAll(): void
  for b in getbufinfo({buflisted: 1})
    if bufloaded(b.bufnr)
      ClearBuffer(b.bufnr)
    endif
  endfor
enddef

# ---------------------------------------------------------------------------
# ALE virtualtext hand-off (avoid duplicate rendering of the same info)
# ---------------------------------------------------------------------------

def SaveAndDisableAleVirtualtext(): void
  if config.source !=# 'ale' || !config.manage_ale_virtualtext
    return
  endif
  # Only capture the user's value on the first override. Without this guard a
  # redundant Enable() (e.g. Setup() already enables, then :VimlineErrors
  # enable) would save our own 'disabled' sentinel over their real setting and
  # never restore it on Disable().
  if aleVtOverridden
    return
  endif
  hadAleVtCursor = exists('g:ale_virtualtext_cursor')
  savedAleVtCursor = hadAleVtCursor ? g:ale_virtualtext_cursor : null
  g:ale_virtualtext_cursor = 'disabled'
  aleVtOverridden = true
enddef

def RestoreAleVirtualtext(): void
  if !aleVtOverridden
    return
  endif
  if hadAleVtCursor
    g:ale_virtualtext_cursor = savedAleVtCursor
  elseif exists('g:ale_virtualtext_cursor')
    unlet g:ale_virtualtext_cursor
  endif
  aleVtOverridden = false
enddef

# ---------------------------------------------------------------------------
# Public control API
# ---------------------------------------------------------------------------

def CheckAll(): void
  if config.source !=# 'builtin'
    return
  endif
  for b in getbufinfo({buflisted: 1})
    if bufloaded(b.bufnr)
      RunCheck(b.bufnr)
    endif
  endfor
enddef

export def Enable(): void
  enabled = true
  config.enabled = true
  SaveAndDisableAleVirtualtext()
  CheckAll()
  RenderAll()
enddef

export def Disable(): void
  enabled = false
  config.enabled = false
  ClearAll()
  RestoreAleVirtualtext()
enddef

export def Toggle(): void
  if enabled
    Disable()
  else
    Enable()
  endif
enddef

export def ToggleCursorOnly(): void
  config.cursor_only = !config.cursor_only
  RenderAll()
enddef

export def ToggleAllDiagsOnCursorline(): void
  config.show_all_diags_on_cursorline = !config.show_all_diags_on_cursorline
  RenderAll()
enddef

export def CompleteCommand(_arglead: string, _cmdline: string, _cursorpos: number): list<string>
  return ['enable', 'disable', 'toggle', 'toggle_cursor_only', 'toggle_all_diags_on_cursorline', 'fix', 'reset']
enddef

export def Command(action: string): void
  if action ==# 'enable'
    Enable()
  elseif action ==# 'disable'
    Disable()
  elseif action ==# 'toggle'
    Toggle()
  elseif action ==# 'toggle_cursor_only'
    ToggleCursorOnly()
  elseif action ==# 'toggle_all_diags_on_cursorline'
    ToggleAllDiagsOnCursorline()
  elseif action ==# 'fix'
    ApplyFix()
  elseif action ==# 'reset'
    Reset()
  else
    echoerr $'vimline-errors: unknown action "{action}"'
  endif
enddef

# ---------------------------------------------------------------------------
# Autocmd entry points
# ---------------------------------------------------------------------------

export def OnAleLintPost(): void
  if enabled && config.source ==# 'ale'
    RenderBuffer(bufnr('%'))
  endif
enddef

export def OnBufEnter(): void
  if !enabled
    return
  endif
  var b = bufnr('%')
  if config.source ==# 'builtin'
    RunCheck(b)
  endif
  RenderBuffer(b)
enddef

# Fired on save / entering a file / leaving insert -- runs a fresh check.
export def OnCheckEvent(): void
  if enabled && config.source ==# 'builtin'
    RunCheck(bufnr('%'))
  endif
enddef

# Fired on text changes (normal and insert mode) -- debounced check so errors
# appear/clear as you type.
export def OnTextChanged(): void
  if enabled && config.source ==# 'builtin'
    ScheduleCheck(bufnr('%'))
  endif
enddef

export def OnCursorMoved(): void
  if !enabled
    return
  endif
  var bufnr = bufnr('%')
  if ShouldSkipBuffer(bufnr)
    return
  endif
  var pos = [bufnr, line('.'), col('.')]
  if pos == lastPos
    return
  endif
  lastPos = pos

  if cursorTimer != -1
    timer_stop(cursorTimer)
    cursorTimer = -1
  endif

  if config.throttle <= 0
    RenderBuffer(bufnr)
  else
    cursorTimer = timer_start(config.throttle, (_) => RenderBuffer(bufnr))
  endif
enddef
