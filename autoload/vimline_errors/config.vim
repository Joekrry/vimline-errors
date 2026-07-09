vim9script

# Default configuration and preset definitions for vimline-errors.
# Mirrors the shape (not every option) of rachartier/tiny-inline-diagnostic.nvim,
# adapted to what Vim's text-property virtual text can actually do.

const PRESETS: dict<dict<any>> = {
  modern: {
    arrow: '❯',
    vertical: '│',
    vertical_end: '└',
    error: '',
    warn: '',
    info: '',
    fix: '',
  },
  simple: {
    arrow: '>',
    vertical: '|',
    vertical_end: '`-',
    error: 'E:',
    warn: 'W:',
    info: 'I:',
    fix: '[fix]',
  },
  minimal: {
    arrow: '',
    vertical: ' ',
    vertical_end: ' ',
    error: '',
    warn: '',
    info: '',
    fix: '',
  },
}

export def GetPresetNames(): list<string>
  return sort(keys(PRESETS))
enddef

export def GetPreset(name: string): dict<any>
  if !has_key(PRESETS, name)
    return copy(PRESETS['modern'])
  endif
  return copy(PRESETS[name])
enddef

export def GetDefaults(): dict<any>
  return {
    preset: 'modern',
    enabled: true,
    # Where diagnostics come from:
    #   'builtin' - run each language's own compiler/interpreter in check-only
    #               mode (no linters/LSPs to install; see checkers.vim).
    #   'ale'     - read from ALE's loclist (rich linting; requires ALE).
    source: 'builtin',
    # false: render (the top) diagnostic on every line that has one, so errors
    #        stay visible until fixed (default).
    # true:  only render diagnostics for the line the cursor is on.
    cursor_only: false,
    # when cursor_only, stack every diagnostic on the cursor line (not
    # just the highest-severity one) as extra "below" virtual lines.
    show_all_diags_on_cursorline: true,
    multilines: {
      enabled: true,
    },
    add_messages: {
      display_count: true,
    },
    overflow: {
      mode: 'truncate',
      padding: 2,
    },
    # Diagnostic severity codes to render, in priority order (most severe first).
    severity: ['E', 'W', 'I'],
    signs: GetPreset('modern'),
    hi: {
      error: 'VimlineError',
      warn: 'VimlineWarn',
      info: 'VimlineInfo',
      arrow: 'VimlineArrow',
    },
    # ms of CursorMoved debounce before re-rendering.
    throttle: 20,
    # ms to debounce running the checker while typing (built-in source). Larger
    # than throttle so a compiler/interpreter isn't spawned on every keystroke;
    # it runs once you pause.
    check_delay: 300,
    disabled_ft: [],
    # take over g:ale_virtualtext_cursor while enabled, restore on disable.
    manage_ale_virtualtext: true,
  }
enddef

# Recursive dict merge: values in `override` win, dicts are merged deeply,
# everything else (including lists) is replaced wholesale.
export def Merge(base: dict<any>, override: dict<any>): dict<any>
  var result = copy(base)
  for [key, value] in items(override)
    if type(value) == v:t_dict && has_key(result, key) && type(result[key]) == v:t_dict
      result[key] = Merge(result[key], value)
    else
      result[key] = value
    endif
  endfor
  return result
enddef
