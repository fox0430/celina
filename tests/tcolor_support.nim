## Tests for color_support module

import std/[base64, os, posix, strutils, unittest]
import ../celina/core/[color_support, terminfo]
import terminfo_helpers

proc tiDefined(colors: int): TerminfoColors =
  TerminfoColors(status: tcsDefined, colors: colors)

proc tiUndefined(): TerminfoColors =
  TerminfoColors(status: tcsUndefined)

proc tiMissing(): TerminfoColors =
  TerminfoColors(status: tcsMissing)

proc makeEnv(
    term = "", colorTerm = "", terminfo = "", terminfoDirs = "", home = "", noColor = ""
): ColorSupportEnv =
  ColorSupportEnv(
    term: term,
    colorTerm: colorTerm,
    terminfo: terminfo,
    terminfoDirs: terminfoDirs,
    home: home,
    noColor: noColor,
  )

proc forTerm(env: ColorSupportEnv, term: string): ColorSupportEnv =
  result = env
  result.term = term

proc namedEntry(term: string, colors: int): string =
  entry(colors, names = term & "|" & term & "-alias\0")

proc classify(term, colorTerm: string, terminfo: TerminfoColors): ColorSupport =
  ## Detect with only the given terminfo entry, whatever the host has installed.
  let names = term & "\0"
  let sources =
    case terminfo.status
    of tcsMissing:
      @[]
    of tcsUndefined:
      @["hex:" & hexOf(entry(0, names = names, numbers = 13))]
    of tcsDefined:
      @["hex:" & hexOf(entry(terminfo.colors, numberSize = 4, names = names))]
  detectColorSupportFrom(makeEnv(term = term, colorTerm = colorTerm), sources)

proc writeEntry(dir, term, data: string, sub = "") =
  let leaf =
    if sub.len > 0:
      sub
    else:
      $term[0]
  createDir(dir / leaf)
  writeFile(dir / leaf / term, data)

template withEnv(vars: openArray[(string, string)], body: untyped) =
  var saved: seq[(string, bool, string)]
  for (key, value) in vars:
    saved.add (key, existsEnv(key), getEnv(key))
    putEnv(key, value)
  try:
    body
  finally:
    for (key, existed, value) in saved:
      if existed:
        putEnv(key, value)
      else:
        delEnv(key)

proc tempRoot(name: string): string =
  getTempDir() / "celina_color_support_" & name & "_" & $getCurrentProcessId()

suite "detectColorSupport with env":
  test "letter and hex directories":
    let root = tempRoot("dirs")
    try:
      writeEntry(root / "second", "celina-test", namedEntry("celina-test", 256))
      writeEntry(
        root / "second", "celina-hex", namedEntry("celina-hex", 16), sub = "63"
      )
      let env = makeEnv(terminfoDirs = (root / "first") & ":" & (root / "second"))
      check detectColorSupport(env.forTerm("celina-test")) == Color256
      check detectColorSupport(env.forTerm("celina-hex")) == Color16
    finally:
      removeDir(root)

  test "the first usable entry wins":
    let root = tempRoot("first_usable")
    try:
      writeEntry(root / "first", "celina-test", namedEntry("celina-test", 8))
      writeEntry(root / "second", "celina-test", namedEntry("celina-test", 256))
      let env = makeEnv(
        term = "celina-test", terminfoDirs = (root / "first") & ":" & (root / "second")
      )
      check detectColorSupport(env) == Color8

      writeEntry(root / "first", "celina-test", "broken")
      check detectColorSupport(env) == Color256

      writeEntry(root / "first", "celina-test", namedEntry("celina-test", 0))
      check detectColorSupport(env) == NoColor

      # A valid entry without `max_colors` has no color and stops the search
      let undefinedEntry =
        entry(0, names = "celina-test|celina-test-alias\0", numbers = 13)
      writeFile(root / "first" / "c" / "celina-test", undefinedEntry)
      check detectColorSupport(env) == NoColor
    finally:
      removeDir(root)

  test "missing entries, directories and unsafe names":
    let root = tempRoot("missing")
    try:
      createDir(root / "first" / "c" / "celina-test")
      writeFile(root / "secret", entry(256, names = "../secret\0"))
      let env = makeEnv(terminfoDirs = (root / "first") & ":" & (root / "missing"))
      check detectColorSupport(env.forTerm("celina-test")) == Color8
      check detectColorSupport(env.forTerm("../secret")) == Color8
      check detectColorSupport(env.forTerm("celina-test/../../../secret")) == Color8
      check detectColorSupport(env.forTerm("..")) == Color8
      check detectColorSupport(env.forTerm("")) == NoColor
    finally:
      removeDir(root)

  test "`..` after a symlink is resolved by the system":
    let root = tempRoot("symlink_parent")
    try:
      createDir(root / "b" / "real")
      createSymlink(root / "b" / "real", root / "current")
      writeEntry(root / "b" / "share", "celina-test", namedEntry("celina-test", 256))
      writeEntry(root / "b" / ".terminfo", "celina-test", namedEntry("celina-test", 16))
      # Not joined with `/`, which would drop `current/..`
      let parent = root & "/current/.."
      check detectColorSupport(
        makeEnv(term = "celina-test", terminfo = parent & "/share")
      ) == Color256
      check detectColorSupport(makeEnv(term = "celina-test", home = parent)) == Color16
    finally:
      removeDir(root)

  test "special files are skipped":
    let root = tempRoot("special")
    try:
      createDir(root / "first" / "c")
      let fifo = root / "first" / "c" / "celina-test"
      check mkfifo(cstring(fifo), 0o600) == 0
      writeEntry(root / "second", "celina-test", namedEntry("celina-test", 256))
      check detectColorSupport(makeEnv(term = "celina-test", terminfo = root / "first")) ==
        Color8
      check detectColorSupport(
        makeEnv(
          term = "celina-test",
          terminfoDirs = (root / "first") & ":" & (root / "second"),
        )
      ) == Color256
    finally:
      removeDir(root)

  when defined(linux):
    test "readable non-regular entries are rejected":
      let root = tempRoot("pipe_entry")
      try:
        var fds: array[2, cint] = [cint(-1), cint(-1)]
        check posix.pipe(fds) == 0
        try:
          var payload = namedEntry("celina-test", 256)
          check posix.write(fds[1], addr payload[0], payload.len) == payload.len
          createDir(root / "first" / "c")
          let target = "/proc/self/fd/" & $fds[0]
          check posix.symlink(
            cstring(target), cstring(root / "first" / "c" / "celina-test")
          ) == 0
          check detectColorSupport(
            makeEnv(term = "celina-test", terminfo = root / "first")
          ) == Color8
        finally:
          if fds[0] >= 0:
            discard posix.close(fds[0])
          if fds[1] >= 0:
            discard posix.close(fds[1])
      finally:
        removeDir(root)

  test "truncated entries are skipped":
    let root = tempRoot("truncated")
    try:
      writeEntry(root / "first", "celina-test", le(0x011A, 2) & repeat('\0', 10))
      writeEntry(root / "second", "celina-test", namedEntry("celina-test", 256))
      let env = makeEnv(
        term = "celina-test", terminfoDirs = (root / "first") & ":" & (root / "second")
      )
      check detectColorSupport(env) == Color256
      writeFile(
        root / "first" / "c" / "celina-test", namedEntry("celina-test", 0)[0 ..< 12]
      )
      check detectColorSupport(env) == Color256
      writeFile(
        root / "first" / "c" / "celina-test",
        namedEntry("celina-test", 0) & repeat('A', 65536),
      )
      check detectColorSupport(env) == Color256
    finally:
      removeDir(root)

  test "entries filed under another name are used":
    let root = tempRoot("other_name")
    try:
      writeEntry(root, "celina-copy", namedEntry("other", 256))
      createDir(root / "o")
      writeFile(root / "o" / "other", namedEntry("other", 16))
      createSymlink(root / "o" / "other", root / "c" / "celina-link")
      let env = makeEnv(terminfo = root)
      check detectColorSupport(env.forTerm("celina-copy")) == Color256
      check detectColorSupport(env.forTerm("celina-link")) == Color16
    finally:
      removeDir(root)

  test "entries are looked up by TERM as given":
    let root = tempRoot("case")
    try:
      writeEntry(root / "letter", "Celina_Test", namedEntry("Celina_Test", 256))
      writeEntry(root / "hex", "Celina_Test", namedEntry("Celina_Test", 256), "43")
      for dir in ["letter", "hex"]:
        check detectColorSupport(makeEnv(term = "Celina_Test", terminfo = root / dir)) ==
          Color256
      let dump = "hex:" & hexOf(namedEntry("Celina_Test", 256))
      check detectColorSupport(makeEnv(term = "Celina_Test", terminfo = dump)) ==
        Color256
    finally:
      removeDir(root)

  test "names are checked case-insensitively":
    check classify("DUMB", "truecolor", tiMissing()) == NoColor
    check classify("XTERM-256COLOR", "", tiMissing()) == Color256
    check classify("XTerm", "", tiDefined(8)) == Color16

  test "missing max_colors and zero colors are authoritative":
    let root = tempRoot("undefined")
    try:
      let termDir = root / "ti"
      writeEntry(
        termDir, "celina-color", entry(0, names = "celina-color|c\0", numbers = 13)
      )
      writeEntry(termDir, "celina-direct", namedEntry("celina-direct", 8))
      writeEntry(termDir, "celina-mono", namedEntry("celina-mono", 8))
      writeEntry(
        termDir, "celina-test", entry(0, names = "celina-test|c\0", numbers = 13)
      )
      let env = makeEnv(terminfo = termDir)
      check detectColorSupport(env.forTerm("celina-color")) == NoColor
      check detectColorSupport(env.forTerm("celina-direct")) == TrueColor
      check detectColorSupport(env.forTerm("celina-mono")) == Color8
      check detectColorSupport(env.forTerm("celina-test")) == NoColor

      writeEntry(termDir, "celina-color", namedEntry("celina-color", 0))
      check detectColorSupport(env.forTerm("celina-color")) == NoColor
    finally:
      removeDir(root)

  test "terminfo, home and TERMINFO_DIRS precedence and trimming":
    let root = tempRoot("order")
    try:
      writeEntry(root / "own", "celina-test", namedEntry("celina-test", 8))
      writeEntry(
        root / "home" / ".terminfo", "celina-test", namedEntry("celina-test", 16)
      )
      writeEntry(root / "dirs", "celina-test", namedEntry("celina-test", 256))
      check detectColorSupport(
        makeEnv(
          term = "celina-test",
          terminfo = (root / "own") & "\n",
          home = (root / "home") & "\t",
          terminfoDirs = (root / "dirs") & "\n",
        )
      ) == Color8
      check detectColorSupport(
        makeEnv(
          term = "celina-test",
          home = (root / "home") & "\\\n",
          terminfoDirs = (root / "dirs") & "\n",
        )
      ) == Color16
      check detectColorSupport(
        makeEnv(term = "celina-test", terminfoDirs = (root / "dirs") & "\n")
      ) == Color256
    finally:
      removeDir(root)

  test "encoded TERMINFO and TERMINFO_DIRS quick dumps":
    let data = entry(256, names = "celina-test|celina-alias\0")
    let encodedHex = hexOf(data)
    let wrappedHex = "hex:" & encodedHex[0 ..< 40] & "\n" & encodedHex[40 .. ^1]
    check detectColorSupport(makeEnv(term = "celina-test", terminfo = wrappedHex)) ==
      Color256
    check detectColorSupport(
      makeEnv(term = "celina-alias", terminfo = "b64:" & base64.encode(data))
    ) == Color256
    check detectColorSupport(
      makeEnv(
        term = "celina-alias",
        terminfoDirs = "b64:" & base64.encode(data, safe = true) & ":/missing",
      )
    ) == Color256
    check detectColorSupport(
      makeEnv(term = "celina-test", terminfoDirs = "hex:" & encodedHex)
    ) == Color256

  test "non-matching and malformed quick dumps fall back":
    let other = entry(256, names = "other-term\0")
    check detectColorSupport(
      makeEnv(term = "celina-test", terminfo = "hex:" & hexOf(other))
    ) == Color8
    for bad in ["hex:zz", "b64:!!!", "b64:"]:
      check detectColorSupport(makeEnv(term = "celina-test", terminfo = bad)) == Color8

  test "oversized quick dumps are ignored":
    let oversized = entry(256, names = "celina-test\0") & repeat('A', 65536)
    check detectColorSupport(
      makeEnv(term = "celina-test", terminfo = "hex:" & hexOf(oversized))
    ) == Color8
    check detectColorSupport(
      makeEnv(term = "celina-test", terminfo = "b64:" & base64.encode(oversized))
    ) == Color8

  test "NO_COLOR disables color":
    check detectColorSupport(
      makeEnv(term = "xterm", colorTerm = "truecolor", noColor = "1")
    ) == NoColor
    check detectColorSupport(
      makeEnv(term = "xterm", colorTerm = "truecolor", noColor = "")
    ) == TrueColor

  test "detectColorSupport reads the process environment":
    let root = tempRoot("process_env")
    try:
      writeEntry(root, "celina-test", namedEntry("celina-test", 256))
      withEnv(
        {
          "TERMINFO": root,
          "TERMINFO_DIRS": "",
          "HOME": "",
          "TERM": "celina-test",
          "COLORTERM": "",
          "NO_COLOR": "",
        }
      ):
        check detectColorSupport() == Color256
        putEnv("COLORTERM", "truecolor")
        check detectColorSupport() == TrueColor
        putEnv("NO_COLOR", "1")
        check detectColorSupport() == NoColor
        putEnv("NO_COLOR", "")
        check detectColorSupport() == TrueColor
    finally:
      removeDir(root)

suite "color classification":
  test "COLORTERM raises terminals with color":
    check classify("xterm", "truecolor", tiDefined(8)) == TrueColor
    check classify("xterm-256color", "24BIT", tiDefined(256)) == TrueColor
    check classify("xterm-256color", "yes", tiDefined(256)) == Color256
    check classify("vt100", "truecolor", tiMissing()) == NoColor
    check classify("xterm-mono", "truecolor", tiMissing()) == NoColor

  test "256color in TERM needs no terminfo":
    check classify("tmux-256color", "", tiMissing()) == Color256
    check classify("xterm-256color", "", tiDefined(8)) == Color256

  test "terminfo beats the known names when it has more colors":
    check classify("xterm-kitty", "", tiDefined(256)) == Color256
    check classify("alacritty", "", tiDefined(256)) == Color256
    check classify("xterm-direct", "", tiDefined(0x1000000)) == TrueColor
    check classify("rxvt-unicode", "", tiDefined(88)) == Color16

  test "known names raise 8 colors to 16":
    check classify("xterm", "", tiDefined(8)) == Color16
    check classify("linux", "", tiDefined(8)) == Color16
    check classify("screen.xterm", "", tiDefined(8)) == Color8
    check classify("foo", "", tiDefined(8)) == Color8

    check classify("xterm-color", "", tiDefined(8)) == Color16

  test "variants of known names raise 8 colors to 16":
    for term in [
      "xterm-new", "screen-w", "screen-bce", "tmux-foo", "rxvt-color", "linux-c",
      "konsole-linux", "putty-vt100",
    ]:
      check classify(term, "", tiDefined(8)) == Color16
      check classify(term, "", tiDefined(256)) == Color256
      check classify(term, "truecolor", tiDefined(8)) == TrueColor
      check classify(term, "", tiUndefined()) == NoColor
    # Without an entry, a variant may have no color at all
    for term in ["xterm-r6", "xterm-new", "linux-c"]:
      check classify(term, "", tiMissing()) == Color8
    for term in [
      "xterms-sun", "linux2.6", "screen.linux", "screen-bce.linux", "ansi-emx"
    ]:
      check classify(term, "", tiDefined(8)) == Color8

  test "a generic -color name does not raise an entry":
    check classify("eterm-color", "", tiDefined(8)) == Color8
    check classify("foo-color", "", tiDefined(8)) == Color8

  test "an entry with color beats a monochrome name":
    for term in ["qansi-m", "foo-mono", "xterm-mono", "linux-m", "vt100", "vt100-foo"]:
      check classify(term, "", tiDefined(8)) == Color8
      check classify(term, "", tiDefined(256)) == Color256
      check classify(term, "truecolor", tiDefined(8)) == TrueColor

  test "an entry without color beats COLORTERM and the name":
    for term in ["linux-m", "vt420", "foo", "foo-256color", "foo-direct"]:
      check classify(term, "truecolor", tiUndefined()) == NoColor
      check classify(term, "truecolor", tiDefined(0)) == NoColor

  test "direct color names":
    # 16-bit entries store the largest number they can hold
    let clamped = "hex:" & hexOf(entry(32767, names = "xterm-direct\0"))
    check detectColorSupportFrom(makeEnv(term = "xterm-direct"), [clamped]) == TrueColor
    check classify("foo-direct", "", tiDefined(8)) == TrueColor
    check classify("xterm-direct", "", tiMissing()) == TrueColor
    check classify("xterm-direct", "", tiDefined(8)) == TrueColor

  test "nonstandard counts are bucketed down":
    check classify("xterm", "", tiDefined(15)) == Color16
    check classify("emu", "", tiDefined(7)) == NoColor
    check classify("emu", "", tiDefined(15)) == Color8
    check classify("xterm", "", tiDefined(64)) == Color16

  test "terminals without colors":
    check classify("dumb", "truecolor", tiMissing()) == NoColor
    check classify("vt100", "", tiDefined(0)) == NoColor
    check classify("xterm-mono", "", tiDefined(0)) == NoColor
    for term in [
      "vt100", "vt100-foo", "vt125", "vt132", "vt200", "vt220", "vt300", "vt320",
      "vt400", "vt420", "vt510", "vt520", "xterm-mono", "linux-m", "ansi-m", "emacs",
      "unknown",
    ]:
      check classify(term, "", tiMissing()) == NoColor
      check classify(term, "truecolor", tiMissing()) == NoColor
    check classify("vt525", "", tiMissing()) == Color8
    check classify("", "", tiMissing()) == NoColor
    check classify("", "truecolor", tiMissing()) == TrueColor
    check classify("", "", tiDefined(256)) == NoColor

  test "undefined max_colors is authoritative":
    for term in ["xterm", "foo", "foo-direct", "foo-color", "linux-m", "vt100"]:
      check classify(term, "", tiUndefined()) == NoColor

  test "defined zero colors is authoritative":
    check classify("xterm", "", tiDefined(0)) == NoColor
    check classify("foo-color", "", tiDefined(0)) == NoColor
    check classify("foo-direct", "", tiDefined(0)) == NoColor

  test "without terminfo":
    for term in [
      "alacritty", "contour", "foot", "foot-extra", "ghostty", "iterm2", "kitty",
      "mintty", "rio", "vscode", "wezterm", "xterm-ghostty", "xterm-kitty",
    ]:
      check classify(term, "", tiMissing()) == Color256
      check classify(term, "truecolor", tiMissing()) == TrueColor
    check classify("screen-bce", "", tiMissing()) == Color8
    check classify("xterm-color", "", tiMissing()) == Color16
    check classify("rxvt-unicode", "", tiMissing()) == Color16
    for term in ["xterm-16color", "screen-16color-bce", "rxvt-88color"]:
      check classify(term, "", tiMissing()) == Color16
    for term in ["foo-direct", "xterm-direct2", "xterm-direct16", "xterm-direct256"]:
      check classify(term, "", tiMissing()) == TrueColor
    check classify("foo-directory", "", tiMissing()) == Color8
    # No more colors than with their entry
    check classify("eterm-color", "", tiMissing()) == Color8
    check classify("foo-color", "", tiMissing()) == Color8
    check classify("foo", "", tiMissing()) == Color8

  test "levels are ordered":
    check NoColor < Color8
    check Color8 < Color16
    check Color16 < Color256
    check Color256 < TrueColor
