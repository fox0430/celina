## Terminal color support detection
##
## Estimates how many colors an application should use, from the environment and
## the terminfo database. This is not purely what the terminal can show:
## `NO_COLOR`, a request by the user, also gives `NoColor`. To ignore it, clear
## `noColor` in the result of `currentColorSupportEnv` and pass that on.
##
## The terminal itself is not asked, so the answer is only as good as the
## environment: callers can override it.
##
## Precedence:
## 1. A non-empty `NO_COLOR` value is `NoColor`.
## 2. A terminfo entry of `TERM` without `max_colors`, or with fewer than 8, is
##    `NoColor`, whatever `COLORTERM` and the name say.
## 3. With any other terminfo entry, the result is the highest of:
##    - its color count, rounded down to a level
##    - `TrueColor` if `COLORTERM` is `truecolor` or `24bit`
##    - what the name states: `TrueColor` for `*-direct` (also with a number, as in
##      `*-direct256`), `Color256` for a name containing `256color`, `Color16` for
##      one containing `16color` or `88color`, and for terminals known to show 16
##      colors where terminfo says 8, such as `xterm` and its variants (`xterm-*`).
##      `ansi-*` names and names with a dot, such as `screen.linux`, are not
##      variants
## 4. Without a terminfo entry, a monochrome name is `NoColor`: `dumb`, `emacs`,
##    `unknown`, `*-mono`, `*-m`, and monochrome VT terminals such as `vt100`, also
##    with a suffix as in `vt100-*`. For other names the result is the highest of
##    `COLORTERM` and the name as above, where modern terminals such as
##    `xterm-kitty` and `alacritty` are `Color256`, and an unknown name is `Color8`,
##    as is a variant such as `xterm-new`: some variants have no color.
##    An empty `TERM` is `NoColor` unless `COLORTERM` is set as above.
##
## Whether the output goes to a terminal is not checked. When it may go to a file
## or a pipe, check that first, for example with `isatty(stdout)` from
## `std/terminal`.
##
## Terminfo entries are looked up by the exact `TERM`, as ncurses does. Name
## checks ignore case.
##
## GNU screen passes on the `COLORTERM` of the terminal it was started from, so
## `TrueColor` may be reported there although screen 4.x cannot show 24-bit
## color. `TERM` alone does not reliably tell screen from tmux, which can.
##
## Supported terminfo sources are directory trees and `hex:`/`b64:` quick
## dumps in `TERMINFO` and `TERMINFO_DIRS`. Hashed terminfo databases and
## extended capabilities other than `max_colors` are not read.
##
## The terminfo parser and `detectColorSupportFrom` are lower-level test seams;
## the top-level `celina` module exports `ColorSupport`, `ColorSupportEnv`,
## `currentColorSupportEnv`, and `detectColorSupport`. Each detection reads
## terminfo from disk; cache the result when calling it frequently.

import std/[os, strutils]

import terminfo

type
  ColorSupport* = enum
    ## How many colors to use, from fewest to most.
    NoColor
    Color8
    Color16
    Color256
    TrueColor ## 24-bit RGB

  ColorSupportEnv* = object ## Environment values used by `detectColorSupport`.
    term*: string
    colorTerm*: string
    terminfo*: string
    terminfoDirs*: string
    home*: string
    noColor*: string ## Non-empty when `NO_COLOR` disables color.

const
  DirectColors = 1 shl 24

  # Terminals that show the bright colors even where terminfo says 8, or where
  # there is no entry to tell.
  Color16Terminals = [
    "xterm", "xterm-color", "screen", "tmux", "rxvt", "rxvt-unicode", "linux", "cygwin",
    "ansi", "konsole", "putty",
  ]

  # Modern terminals, for when there is no terminfo entry to tell, as is common
  # over SSH. They show 24-bit color, but their entries say 256.
  Color256Terminals = [
    "alacritty", "contour", "foot", "foot-extra", "ghostty", "iterm2", "kitty",
    "mintty", "rio", "vscode", "wezterm", "xterm-ghostty", "xterm-kitty",
  ]

  # Terminals without color, for when there is no terminfo entry to tell.
  ColorlessTerminals = ["dumb", "emacs", "unknown"]
  # vt525 is left out: it has color.
  ColorlessVtTerminals = [
    "vt52", "vt100", "vt102", "vt125", "vt132", "vt200", "vt220", "vt300", "vt320",
    "vt400", "vt420", "vt510", "vt520",
  ]

proc isColorlessTerminal(term: string): bool =
  if term in ColorlessTerminals or term.endsWith("-mono") or term.endsWith("-m"):
    return true
  for name in ColorlessVtTerminals:
    if term == name or term.startsWith(name & "-"):
      return true

proc isDirectColorTerminal(term: string): bool =
  ## `*-direct`, or a variant with a number such as `xterm-direct256`.
  term.strip(leading = false, chars = Digits).endsWith("-direct")

proc levelFromColorTerm(colorTerm: string): ColorSupport =
  ## `NoColor` when `COLORTERM` states nothing.
  if colorTerm.toLowerAscii in ["truecolor", "24bit"]: TrueColor else: NoColor

proc levelFromName(term: string): ColorSupport =
  ## The colors that the name states. `NoColor` when it states nothing.
  if isDirectColorTerminal(term):
    TrueColor
  elif "256color" in term:
    Color256
  elif "16color" in term or "88color" in term or term in Color16Terminals:
    Color16
  else:
    NoColor

proc isColor16Variant(term: string): bool =
  ## A variant of a known terminal, such as `screen-w` or `linux-c`. Only for a
  ## name whose entry has color: some variants, such as `xterm-r6`, have none.
  if isColorlessTerminal(term):
    # `xterm-mono` and `linux-m` do not claim the bright colors
    return false
  if '.' in term:
    # `screen.linux` and `screen-bce.linux` name the outer terminal
    return false
  for name in Color16Terminals:
    # `ansi-*` names, such as `ansi-emx`, are separate terminals
    if name != "ansi" and term.startsWith(name & "-"):
      return true

proc levelFromCount(colors: int): ColorSupport =
  if colors >= DirectColors:
    TrueColor
  elif colors >= 256:
    Color256
  elif colors >= 16:
    Color16
  elif colors >= 8:
    Color8
  else:
    NoColor

proc guessFromName(term: string): ColorSupport =
  ## The level for a terminal without a terminfo entry.
  if term.len == 0:
    NoColor
  elif term in Color256Terminals:
    Color256
  else:
    max(Color8, levelFromName(term))

proc detectColorSupportFrom*(
    env: ColorSupportEnv, sources: openArray[string]
): ColorSupport =
  ## `detectColorSupport` with the terminfo sources to search given by the caller.
  ## Lower-level helper; not re-exported from `celina`.
  if env.noColor.len > 0:
    return NoColor
  let
    term = env.term.toLowerAscii
    colorTermLevel = levelFromColorTerm(env.colorTerm)
    # File names are case-sensitive, so the lookup needs `TERM` as it was given
    terminfo = resolveTerminfoColors(env.term, sources)
  case terminfo.status
  of tcsMissing:
    if isColorlessTerminal(term):
      NoColor
    else:
      max(colorTermLevel, guessFromName(term))
  of tcsUndefined:
    # The entry is there and claims no color
    NoColor
  of tcsDefined:
    let countLevel = levelFromCount(terminfo.colors)
    if countLevel == NoColor:
      NoColor
    else:
      let variantLevel = if isColor16Variant(term): Color16 else: NoColor
      # A count may be too low: 16-bit entries cannot hold 24-bit color
      max([countLevel, colorTermLevel, levelFromName(term), variantLevel])

proc detectColorSupport*(env: ColorSupportEnv): ColorSupport =
  ## Estimate how many colors to use on the terminal described by `env`.
  detectColorSupportFrom(env, terminfoSources(env.terminfo, env.terminfoDirs, env.home))

proc currentColorSupportEnv*(): ColorSupportEnv =
  ## The values `detectColorSupport` uses for the current process. Change them to
  ## override a part of the detection, for example to ignore `NO_COLOR`:
  ##
  ## ```nim
  ## var env = currentColorSupportEnv()
  ## env.noColor = ""
  ## let support = detectColorSupport(env)
  ## ```
  ColorSupportEnv(
    term: getEnv("TERM"),
    colorTerm: getEnv("COLORTERM"),
    terminfo: getEnv("TERMINFO"),
    terminfoDirs: getEnv("TERMINFO_DIRS"),
    home: getEnv("HOME"),
    noColor: getEnv("NO_COLOR"),
  )

proc detectColorSupport*(): ColorSupport =
  ## Estimate how many colors to use on the current terminal.
  ##
  ## `NO_COLOR` and a terminfo entry without color give `NoColor`. Otherwise this
  ## is the highest level given by the terminfo entry of `TERM`, `COLORTERM`, and
  ## the terminal name; see the module documentation. `COLORTERM` is often lost
  ## over SSH, so a terminal with 24-bit color may be reported with fewer colors
  ## there. Rendering is not affected: colors are sent as given.
  ##
  ## This does not check that stdout is a terminal: the result is the same when it
  ## is redirected to a file or a pipe. Check that first, for example with
  ## `isatty(stdout)` from `std/terminal`, before coloring plain output.
  ##
  ## Terminfo files are read on every call; cache the result if calling
  ## frequently.
  detectColorSupport(currentColorSupportEnv())
