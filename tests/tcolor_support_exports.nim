## Tests for top-level color_support exports

import std/unittest
import ../celina

suite "color_support exports":
  test "top-level module re-exports the public API":
    check detectColorSupport(ColorSupportEnv(term: "dumb")) == NoColor
    check detectColorSupport(ColorSupportEnv(term: "xterm", colorTerm: "truecolor")) ==
      TrueColor
    check TrueColor > Color256
    var env = currentColorSupportEnv()
    env.noColor = ""
    check detectColorSupport(env) >= detectColorSupport()
