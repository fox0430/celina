import std/[unittest, strutils]

import ../celina/widgets/text {.all.}
import ../celina/core/[buffer, geometry, colors]

# Test suite for Text widget module
suite "Text Widget Tests":
  suite "Text Widget Creation":
    test "Create simple text widget":
      let widget = newText("Hello, World!")
      check widget != nil
      check widget.content == "Hello, World!"
      check widget.alignment == Left
      check widget.wrap == NoWrap

    test "Create text widget with style":
      let style = style(Red, Blue)
      let widget = newText("Styled", style)
      check widget.style == style

    test "Create text widget with alignment":
      let widget = newText("Centered", alignment = Center)
      check widget.alignment == Center

    test "Create text widget with wrap mode":
      let widget = newText("Wrapped", wrap = WordWrap)
      check widget.wrap == WordWrap

    test "Convenience constructor":
      let widget = text("Convenient")
      check widget != nil
      check widget.content == "Convenient"

  suite "Text Alignment":
    test "Left aligned text rendering":
      let widget = newText("Left", alignment = Left)
      var buf = newBuffer(20, 3)
      let area = rect(0, 0, 20, 3)

      widget.render(area, buf)

      let firstCell = buf[0, 0]
      check firstCell.symbol.len > 0

    test "Center aligned text rendering":
      let widget = newText("Center", alignment = Center)
      var buf = newBuffer(20, 3)
      let area = rect(0, 0, 20, 3)

      widget.render(area, buf)

      # "Center" has 6 characters, in a 20-char width
      # Check that some content is rendered
      var hasContent = false
      for x in 0 ..< 20:
        if buf[x, 0].symbol != " ":
          hasContent = true
          break
      check hasContent

    test "Right aligned text rendering":
      let widget = newText("Right", alignment = Right)
      var buf = newBuffer(20, 3)
      let area = rect(0, 0, 20, 3)

      widget.render(area, buf)

      # Check that content is rendered at the right side
      var hasContent = false
      for x in 10 ..< 20:
        if buf[x, 0].symbol != " ":
          hasContent = true
          break
      check hasContent

  suite "Text Wrapping":
    test "NoWrap mode truncates long text":
      let widget =
        newText("This is a very long line that should be truncated", wrap = NoWrap)
      var buf = newBuffer(10, 3)
      let area = rect(0, 0, 10, 3)

      widget.render(area, buf)

      # Check that content is rendered within bounds
      let firstCell = buf[0, 0]
      check firstCell.symbol.len > 0

    test "WordWrap mode wraps at word boundaries":
      let widget = newText("Hello World Test", wrap = WordWrap)
      var buf = newBuffer(8, 3)
      let area = rect(0, 0, 8, 3)

      widget.render(area, buf)

      # Check that content is rendered on multiple lines
      let line1HasContent = buf[0, 0].symbol != " "
      let line2HasContent = buf[0, 1].symbol != " "

      check line1HasContent
      check line2HasContent

    test "WordWrap keeps a row for a line with nothing to draw":
      for (content, w) in [("a\n   \nb", 1), ("a\n   \nb", 2), ("a\nあ\nb", 1)]:
        var buf = newBuffer(w, 3)
        newText(content, wrap = WordWrap).render(rect(0, 0, w, 3), buf)
        check buf[0, 0].symbol == "a"
        check buf[0, 1].symbol == " "
        check buf[0, 2].symbol == "b"
      check newText("a\n   \nb", wrap = WordWrap).getMinSize() == size(1, 3)

    test "WordWrap keeps the indentation of a wrapped line on its first row":
      check splitIntoLines("  indented line here", 12, WordWrap) ==
        @["  indented", "line here"]
      check splitIntoLines("  ab cd", 5, WordWrap) == @["  ab", "cd"]
      # The indentation is dropped when it leaves no room for the first word.
      check splitIntoLines("    abc de", 6, WordWrap) == @["abc de"]
      check splitIntoLines("    abcdefg h", 4, WordWrap) == @["abcd", "efg", "h"]
      # A word that is split anyway keeps the indentation.
      check splitIntoLines("  abcdefgh", 6, WordWrap) == @["  abcd", "efgh"]
      check splitIntoLines(" あい", 2, WordWrap) == @["あ", "い"]
      check splitIntoLines("        ", 4, WordWrap) == @[""]

    test "WordWrap drops the spaces at the end of a wrapped row":
      check splitIntoLines("a    b", 3, WordWrap) == @["a", "b"]
      check splitIntoLines("ab  cd", 3, WordWrap) == @["ab", "cd"]
      check splitIntoLines("hello   world", 7, WordWrap) == @["hello", "world"]
      check splitIntoLines("  ab   cd", 5, WordWrap) == @["  ab", "cd"]
      check splitIntoLines("ab cd  ", 4, WordWrap) == @["ab", "cd"]
      check splitIntoLines("ab cd   ", 4, WordWrap) == @["ab", "cd"]

      let widget = newText("ab  cd", alignment = Right, wrap = WordWrap)
      var buf = newBuffer(3, 2)
      widget.render(rect(0, 0, 3, 2), buf)
      check buf[0, 0].symbol == " "
      check buf[1, 0].symbol == "a"
      check buf[2, 0].symbol == "b"

      let last = newText("ab cd  ", alignment = Right, wrap = WordWrap)
      var lastBuf = newBuffer(4, 2)
      last.render(rect(0, 0, 4, 2), lastBuf)
      check lastBuf[2, 1].symbol == "c"
      check lastBuf[3, 1].symbol == "d"

    test "wrapByWidth keeps a ZWJ emoji cluster whole and measures it by cluster":
      # Regression: the family "👨‍👩‍👧" is one 2-column grapheme cluster. The old
      # per-code-point width summed it to 6 and split at rune boundaries, so it
      # could be broken apart between the joined emoji. It must now stay whole and
      # count as 2 columns, agreeing with the cluster-aware displayWidth the
      # caller uses to decide when to wrap.
      let family = "👨‍👩‍👧"
      let chunks = wrapByWidth("AB" & family & "CD", 3)

      # No chunk overflows the budget, measured by cluster.
      for chunk in chunks:
        check chunk.displayWidth <= 3
      # Reconstructing the chunks reproduces the input exactly (nothing dropped).
      var joined = ""
      for chunk in chunks:
        joined.add(chunk)
      check joined == "AB" & family & "CD"
      # The family is never split: it lives intact inside a single chunk.
      var whole = false
      for chunk in chunks:
        if family in chunk:
          whole = true
      check whole

    test "CharWrap mode wraps at any character":
      let widget = newText("ABCDEFGHIJKLMNOP", wrap = CharWrap)
      var buf = newBuffer(5, 4)
      let area = rect(0, 0, 5, 4)

      widget.render(area, buf)

      # Check that content is rendered and wrapped
      let line1HasContent = buf[0, 0].symbol != " "
      let line2HasContent = buf[0, 1].symbol != " "
      let line3HasContent = buf[0, 2].symbol != " "

      check line1HasContent
      check line2HasContent
      check line3HasContent

    test "CharWrap keeps a row for a line with nothing to draw":
      for content in ["a\nあ\nb", "a\nあい\nb"]:
        var buf = newBuffer(1, 3)
        newText(content, wrap = CharWrap).render(rect(0, 0, 1, 3), buf)
        check buf[0, 0].symbol == "a"
        check buf[0, 1].symbol == " "
        check buf[0, 2].symbol == "b"
      check newText("a\nあ\nb", wrap = CharWrap).getPreferredSize(size(0, 5)) ==
        size(0, 3)

  suite "Multiline Text":
    test "Render multiline text":
      let widget = newText("Line 1\nLine 2\nLine 3")
      var buf = newBuffer(10, 5)
      let area = rect(0, 0, 10, 5)

      widget.render(area, buf)

      # Check that content is rendered on multiple lines
      let line1HasContent = buf[0, 0].symbol != " "
      let line2HasContent = buf[0, 1].symbol != " "
      let line3HasContent = buf[0, 2].symbol != " "

      check line1HasContent
      check line2HasContent
      check line3HasContent

    test "Multiline text respects height limit":
      let widget = newText("Line 1\nLine 2\nLine 3\nLine 4\nLine 5")
      var buf = newBuffer(10, 3)
      let area = rect(0, 0, 10, 3)

      widget.render(area, buf)

      # First 3 lines should have content
      let line1HasContent = buf[0, 0].symbol != " "
      let line2HasContent = buf[0, 1].symbol != " "
      let line3HasContent = buf[0, 2].symbol != " "

      check line1HasContent
      check line2HasContent
      check line3HasContent

  suite "Widget Sizing":
    test "getMinSize for single line":
      let widget = newText("Hello")
      let minSize = widget.getMinSize()

      check minSize.width == 5
      check minSize.height == 1

    test "getMinSize for multiline":
      let widget = newText("Short\nLonger line\nMedium")
      let minSize = widget.getMinSize()

      check minSize.width == 11 # "Longer line" is longest
      check minSize.height == 3

    test "getMinSize with word wrap":
      let widget = newText("Hello World", wrap = WordWrap)
      let minSize = widget.getMinSize()

      # Minimum width should be longest word
      check minSize.width >= 5 # "Hello" or "World"

    test "Rendering into the min size shows the whole content":
      proc drawnAtMinSize(widget: Text): string =
        let m = widget.getMinSize()
        var buf = newBuffer(m.width, m.height)
        widget.render(rect(0, 0, m.width, m.height), buf)
        for y in 0 ..< m.height:
          for x in 0 ..< m.width:
            if not buf[x, y].isShadow():
              result.add(buf[x, y].symbol)

      for (content, wrap, expected) in [
        ("one two three four five", WordWrap, size(5, 5)),
        ("ab\ncd ef", WordWrap, size(2, 3)),
        ("日本 hi", WordWrap, size(4, 2)),
        ("abcdef", CharWrap, size(1, 6)),
        ("あいう", CharWrap, size(2, 3)),
        ("aあ\nb", CharWrap, size(2, 3)),
        ("ab\nあいう", NoWrap, size(6, 2)),
      ]:
        let widget = newText(content, wrap = wrap)
        check widget.getMinSize() == expected
        check widget.drawnAtMinSize().replace(" ", "") ==
          content.replace(" ", "").replace("\n", "")

    test "getPreferredSize with NoWrap":
      let widget = newText("Hello", wrap = NoWrap)
      let available = size(10, 5)
      let preferred = widget.getPreferredSize(available)

      check preferred.width <= available.width
      check preferred.height <= available.height

    test "getPreferredSize with wrapping":
      let widget = newText("Hello World Test", wrap = WordWrap)
      let available = size(10, 5)
      let preferred = widget.getPreferredSize(available)

      check preferred.width == available.width

  suite "Widget Modifiers":
    test "withStyle creates new widget":
      let original = newText("Test")
      let newStyle = style(Red)
      let modified = original.withStyle(newStyle)

      check modified.content == original.content
      check modified.style == newStyle
      check original.style != newStyle

    test "withAlignment creates new widget":
      let original = newText("Test", alignment = Left)
      let modified = original.withAlignment(Center)

      check modified.content == original.content
      check modified.alignment == Center
      check original.alignment == Left

    test "withWrap creates new widget":
      let original = newText("Test", wrap = NoWrap)
      let modified = original.withWrap(WordWrap)

      check modified.content == original.content
      check modified.wrap == WordWrap
      check original.wrap == NoWrap

  suite "Convenience Constructors":
    test "boldText creates bold styled text":
      let widget = boldText("Bold")
      check widget.content == "Bold"
      check Bold in widget.style.modifiers

    test "colorText creates colored text":
      let widget = colorText("Colored", Red)
      check widget.content == "Colored"
      check widget.style.fg.kind == Indexed
      check widget.style.fg.indexed == Red

    test "styledText with full styling":
      let widget = styledText("Styled", Red, Blue, {Bold, Underline}, Center)
      check widget.content == "Styled"
      check widget.style.fg.kind == Indexed
      check widget.style.fg.indexed == Red
      check widget.style.bg.kind == Indexed
      check widget.style.bg.indexed == Blue
      check Bold in widget.style.modifiers
      check Underline in widget.style.modifiers
      check widget.alignment == Center

  suite "Edge Cases":
    test "Empty text widget":
      let widget = newText("")
      var buf = newBuffer(10, 3)
      let area = rect(0, 0, 10, 3)

      widget.render(area, buf)
      # Should not crash

      let minSize = widget.getMinSize()
      check minSize.width == 0
      check minSize.height == 0

    test "Empty area rendering":
      let widget = newText("Test")
      var buf = newBuffer(10, 3)
      let emptyArea = rect(0, 0, 0, 0)

      widget.render(emptyArea, buf)
      # Should not crash

    test "Text wider than buffer":
      let widget = newText("This is a very long text that exceeds buffer width")
      var buf = newBuffer(10, 3)
      let area = rect(0, 0, 10, 3)

      widget.render(area, buf)
      # Should truncate or wrap based on wrap mode

    test "Unicode text handling":
      let widget = newText("こんにちは世界")
      var buf = newBuffer(20, 3)
      let area = rect(0, 0, 20, 3)

      widget.render(area, buf)
      # Should handle unicode correctly

    test "Text with only newlines":
      let widget = newText("\n\n\n")
      let minSize = widget.getMinSize()
      check minSize.height == 4 # 4 lines (empty lines + newlines)

  suite "Wide Character Layout":
    test "getMinSize counts CJK as 2 columns each":
      let widget = newText("日本語")
      let minSize = widget.getMinSize()
      check minSize.width == 6 # 3 CJK chars * 2 cols
      check minSize.height == 1

    test "NoWrap truncates by display width":
      let widget = newText("hello世界")
      var buf = newBuffer(7, 1)
      let area = rect(0, 0, 7, 1)
      widget.render(area, buf)
      # Width 7 fits "hello" (5) + "世" (2). "界" must be dropped.
      check buf[0, 0].symbol == "h"
      check buf[4, 0].symbol == "o"
      check buf[5, 0].symbol == "世"
      # Right half of "世" is the shadow cell
      check buf[6, 0].isShadow()

    test "NoWrap drops a wide char that would split":
      let widget = newText("a日b")
      var buf = newBuffer(2, 1)
      let area = rect(0, 0, 2, 1)
      widget.render(area, buf)
      # Width 2: "a" then nowhere to put "日" (needs 2), so just "a" + pad
      check buf[0, 0].symbol == "a"
      check buf[1, 0].symbol == " "

    test "CharWrap breaks by display width":
      let widget = newText("日本語", wrap = CharWrap)
      var buf = newBuffer(2, 3)
      let area = rect(0, 0, 2, 3)
      widget.render(area, buf)
      check buf[0, 0].symbol == "日"
      check buf[0, 1].symbol == "本"
      check buf[0, 2].symbol == "語"

    test "WordWrap accounts for wide character display width":
      let widget = newText("日本 hi", wrap = WordWrap)
      let minSize = widget.getMinSize()
      # Longest word is "日本" with display width 4
      check minSize.width >= 4

    test "WordWrap breaks an over-long word instead of dropping content":
      # A single word wider than the line must be broken across lines so no
      # characters are lost (previously the overflow was truncated away).
      let widget = newText("abcdefghij", wrap = WordWrap)
      var buf = newBuffer(4, 3)
      let area = rect(0, 0, 4, 3)
      widget.render(area, buf)
      # 10 chars at width 4 -> "abcd" / "efgh" / "ij"
      check buf[0, 0].symbol == "a"
      check buf[3, 0].symbol == "d"
      check buf[0, 1].symbol == "e"
      check buf[3, 1].symbol == "h"
      check buf[0, 2].symbol == "i"
      check buf[1, 2].symbol == "j"

    test "WordWrap over-long word keeps its trailing chunk joinable":
      # The remainder of a broken word stays on the current line so a short
      # following word can share it, and the final word is not lost.
      let widget = newText("abcdef xy", wrap = WordWrap)
      var buf = newBuffer(4, 3)
      let area = rect(0, 0, 4, 3)
      widget.render(area, buf)
      # "abcdef" -> "abcd" + "ef"; "ef xy" (width 5) overflows so "ef"
      # flushes and "xy" follows: "abcd" / "ef" / "xy"
      check buf[0, 0].symbol == "a"
      check buf[3, 0].symbol == "d"
      check buf[0, 1].symbol == "e"
      check buf[1, 1].symbol == "f"
      check buf[0, 2].symbol == "x"
      check buf[1, 2].symbol == "y"

    test "WordWrap over-long wide-character word is broken not truncated":
      let widget = newText("日本語学習", wrap = WordWrap)
      var buf = newBuffer(4, 3)
      let area = rect(0, 0, 4, 3)
      widget.render(area, buf)
      # Each glyph is width 2, line width 4 -> 2 glyphs per line, none dropped
      check buf[0, 0].symbol == "日"
      check buf[2, 0].symbol == "本"
      check buf[0, 1].symbol == "語"
      check buf[2, 1].symbol == "学"
      check buf[0, 2].symbol == "習"

  suite "Tab characters":
    test "Tab draws as one cell and stays inside the area":
      var buf = newBuffer(12, 1)
      buf.fill(buf.area, cell("#"))
      newText("a\tbcd").render(rect(2, 0, 5, 1), buf)
      check buf[2, 0].symbol == "a"
      check buf[3, 0].symbol == " "
      check buf[4, 0].symbol == "b"
      check buf[6, 0].symbol == "d"
      for x in 7 ..< 12:
        check buf[x, 0].symbol == "#"

    test "Right-aligned text with a tab stays inside the area":
      var buf = newBuffer(12, 1)
      buf.fill(buf.area, cell("#"))
      newText("a\tb", alignment = Right).render(rect(2, 0, 6, 1), buf)
      check buf[5, 0].symbol == "a"
      check buf[6, 0].symbol == " "
      check buf[7, 0].symbol == "b"
      for x in 8 ..< 12:
        check buf[x, 0].symbol == "#"
