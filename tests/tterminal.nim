# Test suite for Terminal module

import std/[unittest, strutils, options]

when defined(posix):
  import std/posix
  import ./stdout_capture
  from ../celina/core/events import
    EventKind, clearPendingByte, isStdinNonBlockingPinned, readKeyInput,
    setStdinNonBlockingPinned

import ../celina/core/[terminal, terminal_common, geometry, colors, buffer, errors]
import ../celina/core/output_stream

when defined(posix):
  type StdoutPipe = tuple[saved: cint, rfd: cint]

  proc redirectStdoutToPipe(): StdoutPipe =
    let saved = dup(STDOUT_FILENO)
    if saved == -1:
      return (cint(-1), cint(-1))
    var fds: array[2, cint]
    if pipe(fds) != 0:
      discard close(saved)
      return (cint(-1), cint(-1))
    if dup2(fds[1], STDOUT_FILENO) == -1:
      discard close(saved)
      discard close(fds[0])
      discard close(fds[1])
      return (cint(-1), cint(-1))
    discard close(fds[1])
    (saved, fds[0])

  proc restoreStdout(p: StdoutPipe) =
    if p.saved != -1:
      discard dup2(p.saved, STDOUT_FILENO)
      discard close(p.saved)
    if p.rfd != -1:
      discard close(p.rfd)

  proc readFromPipe(rfd: cint, maxBytes: int): string =
    var buf = newString(maxBytes)
    let n = posix.read(rfd, addr buf[0], maxBytes.cint)
    if n > 0:
      result = buf[0 ..< n]
    else:
      result = ""

proc knownScreenTerminal(width, height: int): Terminal =
  ## A terminal whose screen is known at the given size: `clearScreen` records a
  ## blank screen, so the next frame is a diff against it. Its own output is
  ## captured, so a test's capture starts clean.
  let terminal = newTerminal()
  terminal.size = size(width, height)
  discard captureStdout(
    proc() =
      terminal.clearScreen()
  )
  terminal

suite "Terminal Module Tests":
  suite "Terminal Creation":
    test "Terminal creation with newTerminal()":
      let terminal = newTerminal()
      check terminal != nil
      check terminal.size.width > 0
      check terminal.size.height > 0
      check not terminal.alternateScreen
      check not terminal.rawMode

    test "Terminal default size fallback":
      let terminal = newTerminal()
      # Should have reasonable dimensions (either detected or fallback)
      check terminal.size.width >= 10
      check terminal.size.height >= 10

  suite "Terminal Size Management":
    test "getTerminalSize() returns valid dimensions":
      try:
        let termSize = getTerminalSize()
        check termSize.width > 0
        check termSize.height > 0
        # Common terminal sizes should be reasonable
        check termSize.width >= 20
        check termSize.height >= 5
      except TerminalError:
        # CI environments may not have a real terminal
        skip()

    test "updateSize() updates terminal dimensions":
      let terminal = newTerminal()
      try:
        terminal.updateSize()
        # Size should remain consistent (or update if terminal was resized)
      except TerminalError:
        # CI environments may not have a real terminal
        skip()
      check terminal.size.width > 0
      check terminal.size.height > 0

    test "getSize() returns current terminal size":
      let terminal = newTerminal()
      let size = terminal.getSize()
      check size == terminal.size
      check size.width > 0
      check size.height > 0

    test "getArea() returns correct terminal area":
      let terminal = newTerminal()
      let area = terminal.getArea()
      check area.x == 0
      check area.y == 0
      check area.width == terminal.size.width
      check area.height == terminal.size.height

  suite "Terminal State Management":
    test "Terminal state queries":
      let terminal = newTerminal()

      # Initial state
      check not terminal.isRawMode()
      check not terminal.isAlternateScreen()

    test "Raw mode state tracking":
      let terminal = newTerminal()

      # Should start in normal mode
      check not terminal.isRawMode()

      # Note: We don't actually enable raw mode in tests to avoid interfering
      # with the test runner, but we can test the state tracking
      check not terminal.rawMode

    test "Alternate screen state tracking":
      let terminal = newTerminal()

      # Should start in main screen
      check not terminal.isAlternateScreen()
      check not terminal.alternateScreen

  suite "Buffer Integration":
    test "Terminal with buffer rendering preparation":
      let terminal = newTerminal()
      let buffer = newBuffer(terminal.size.width, terminal.size.height)

      check buffer.area.width == terminal.size.width
      check buffer.area.height == terminal.size.height

    test "Terminal lastBuffer initialization":
      let terminal = newTerminal()

      # lastBuffer should be uninitialized initially (buffer is not a ref type)
      # We can't directly test if it's nil, so test other properties
      check terminal.size.width > 0
      check terminal.size.height > 0

    test "Buffer area compatibility":
      let terminal = newTerminal()
      let termArea = terminal.getArea()
      let buffer = newBuffer(termArea)

      check buffer.area == termArea

  suite "Rendering Functions":
    test "renderCell function exists and callable":
      # Test that renderCell can be called without errors
      # Note: This won't actually render in test environment
      let testCell = cell("X", style(Color.Red))

      # Function should exist and be callable (may write to stdout)
      # We just test that the function exists and accepts the right parameters
      check testCell.symbol == "X"

    test "renderCell never emits raw OSC 52 from a directly built Cell":
      # renderCell bypasses the buffer, so it must sanitize itself.
      when defined(posix):
        let evil =
          Cell(symbol: "\x1b]52;c;Hi\x07", style: defaultStyle(), hyperlink: "")
        let output = captureStdout(
          proc() =
            renderCell(evil, 0, 0)
        )
        check "\x1b]52" notin output
        check "\x07" notin output
        # The payload collapses to a single blank so the cell keeps its column.
        check " ]52;c;Hi " notin output
        check output.endsWith(" ")

        let c1 = Cell(symbol: "\xc2\x9b", style: defaultStyle(), hyperlink: "")
        let c1Output = captureStdout(
          proc() =
            renderCell(c1, 0, 0)
        )
        check "\xc2\x9b" notin c1Output
      else:
        skip()

    test "render function with buffer changes":
      var buffer1 = newBuffer(10, 5)
      var buffer2 = newBuffer(10, 5)

      # Set up different buffers
      buffer1[1, 1] = cell("A")
      buffer2[1, 1] = cell("B")
      buffer2[2, 2] = cell("C")

      # Test that buffers are properly set up for rendering
      check buffer1[1, 1].symbol == "A"
      check buffer2[1, 1].symbol == "B"
      check buffer2[2, 2].symbol == "C"

    test "renderFull function":
      var buffer = newBuffer(5, 3)
      buffer[1, 1] = cell("Test")

      # Test buffer setup for full rendering
      check buffer[1, 1].symbol == "Test"
      check buffer.area.width == 5
      check buffer.area.height == 3

    test "draw function with force parameter":
      let buffer = newBuffer(10, 5)

      # Test buffer setup for drawing
      check buffer.area.width == 10
      check buffer.area.height == 5
      check not buffer.area.isEmpty()

  suite "High-Level Interface":
    test "withTerminal proc version":
      let terminal = newTerminal()

      # Test that withTerminal function exists and works with basic operations
      # We avoid actually calling setup/cleanup to not interfere with test environment
      check terminal.isRawMode() == false
      check terminal.isAlternateScreen() == false

    test "setup and cleanup functions exist":
      let terminal = newTerminal()

      # Test that terminal state can be checked
      check not terminal.isRawMode()
      check not terminal.isAlternateScreen()

  suite "ANSI Escape Sequences":
    test "Position creation for cursor control":
      # Test position creation which would be used for cursor control
      let pos1 = pos(10, 20)
      let pos2 = pos(5, 15)

      check pos1.x == 10
      check pos1.y == 20
      check pos2.x == 5
      check pos2.y == 15

    test "Terminal coordinates":
      # Test coordinate handling
      let terminal = newTerminal()
      let area = terminal.getArea()

      check area.x == 0
      check area.y == 0
      check area.width > 0
      check area.height > 0

  suite "POSIX Platform Support":
    test "Terminal size detection works on POSIX systems":
      var size: Size
      try:
        size = getTerminalSize()
        # Should work on POSIX platforms (Linux, macOS, etc.)
        check size.width > 0
        check size.height > 0
      except TerminalError:
        # CI environments may not have a real terminal, use fallback
        size = getTerminalSizeOrDefault()
        check size.width == 80 # Default fallback size
        check size.height == 24

      # Verify size is reasonable
      check size.width > 0
      check size.height > 0

    test "Raw mode state tracking on POSIX":
      let terminal = newTerminal()

      # Test initial state
      check not terminal.isRawMode()

    test "Alternate screen state tracking on POSIX":
      let terminal = newTerminal()

      # Test initial state
      check not terminal.isAlternateScreen()

  suite "Error Handling":
    test "TerminalError type exists":
      # Test that TerminalError is properly defined
      let err = TerminalError(msg: "Test error")
      check err.msg == "Test error"

    test "Terminal operations with invalid buffer sizes":
      let terminal = newTerminal()

      # Terminal should handle empty buffer gracefully
      let emptyBuffer = newBuffer(0, 0)
      terminal.lastBuffer = emptyBuffer
      check terminal.lastBuffer.area.isEmpty()
      check terminal.lastBuffer.area.width == 0
      check terminal.lastBuffer.area.height == 0

    test "Terminal operations with oversized buffers":
      let terminal = newTerminal()

      # Terminal should handle buffers larger than screen
      let largeBuffer = newBuffer(terminal.size.width * 2, terminal.size.height * 2)
      terminal.lastBuffer = largeBuffer
      check largeBuffer.area.width > terminal.size.width
      check largeBuffer.area.height > terminal.size.height
      check largeBuffer.area.width == terminal.size.width * 2

  suite "Differential Rendering":
    test "Terminal tracks last buffer for diffs":
      let terminal = newTerminal()
      let buffer1 = newBuffer(10, 5)
      let buffer2 = newBuffer(10, 5)

      # Terminal should track last buffer for differential rendering
      terminal.lastBuffer = buffer1
      check terminal.lastBuffer.area.width == 10
      check terminal.lastBuffer.area.height == 5

      # Change to different buffer
      terminal.lastBuffer = buffer2
      check terminal.lastBuffer.area == buffer2.area

    test "Buffer size changes trigger full redraw":
      let terminal = newTerminal()
      let buffer1 = newBuffer(10, 5)
      let buffer2 = newBuffer(15, 8) # Different size

      # Terminal should detect buffer size changes
      terminal.lastBuffer = buffer1
      check terminal.lastBuffer.area == buffer1.area

      terminal.lastBuffer = buffer2
      check terminal.lastBuffer.area != buffer1.area
      check terminal.lastBuffer.area == buffer2.area

    test "Terminal render with same-size buffers":
      let terminal = newTerminal()
      var buffer1 = newBuffer(10, 5)
      var buffer2 = newBuffer(10, 5)

      # Terminal should handle same-size buffer transitions
      terminal.lastBuffer = buffer1
      check terminal.lastBuffer.area == buffer1.area

      terminal.lastBuffer = buffer2
      check terminal.lastBuffer.area == buffer2.area
      check terminal.lastBuffer.area == buffer1.area # Same size

      # Same size, different content
      buffer1[1, 1] = cell("A")
      buffer2[1, 1] = cell("B")
      buffer2[2, 2] = cell("C")

      # Should detect differences
      let changes = buffer1.diff(buffer2)
      check changes.len > 0

  suite "DrawWithCursor Function":
    test "drawWithCursor updates lastBuffer":
      let terminal = newTerminal()
      var buffer = newBuffer(20, 10)

      buffer[5, 5] = cell("X")

      # Note: We can't test actual rendering in CI, but we can verify state updates
      terminal.drawWithCursor(buffer, 10, 5, true, CursorStyle.SteadyBlock)

      # Terminal should update lastBuffer
      check terminal.lastBuffer.area == buffer.area
      check terminal.lastBuffer[5, 5].symbol == "X"

    test "drawWithCursor with cursor visible":
      let terminal = newTerminal()
      var buffer = newBuffer(20, 10)

      buffer[3, 3] = cell("A")

      # Should handle cursor visible = true
      terminal.drawWithCursor(buffer, 5, 5, true, CursorStyle.BlinkingBlock)
      check terminal.lastBuffer[3, 3].symbol == "A"

    test "drawWithCursor with cursor hidden":
      let terminal = newTerminal()
      var buffer = newBuffer(20, 10)

      buffer[3, 3] = cell("B")

      # Should handle cursor visible = false
      terminal.drawWithCursor(buffer, 5, 5, false, CursorStyle.Default)
      check terminal.lastBuffer[3, 3].symbol == "B"

    test "drawWithCursor with different cursor styles":
      let terminal = newTerminal()
      var buffer = newBuffer(20, 10)

      buffer[0, 0] = cell("1")

      # Test with BlinkingBlock cursor style
      terminal.drawWithCursor(buffer, 10, 5, true, CursorStyle.BlinkingBlock)
      check terminal.lastBuffer[0, 0].symbol == "1"

      # Test with SteadyUnderline cursor style
      buffer[0, 0] = cell("2")
      terminal.drawWithCursor(buffer, 10, 5, true, CursorStyle.SteadyUnderline)
      check terminal.lastBuffer[0, 0].symbol == "2"

      # Test with BlinkingBar cursor style
      buffer[0, 0] = cell("3")
      terminal.drawWithCursor(buffer, 10, 5, true, CursorStyle.BlinkingBar)
      check terminal.lastBuffer[0, 0].symbol == "3"

    test "drawWithCursor with force parameter":
      let terminal = newTerminal()
      var buffer1 = newBuffer(20, 10)
      var buffer2 = newBuffer(20, 10)

      buffer1[5, 5] = cell("A")
      buffer2[5, 5] = cell("A") # Same content

      # First draw
      terminal.drawWithCursor(buffer1, 10, 5, true, CursorStyle.Default)
      check terminal.lastBuffer[5, 5].symbol == "A"

      # Second draw with force = true (should redraw even if content is same)
      terminal.drawWithCursor(buffer2, 10, 5, true, CursorStyle.Default, force = true)
      check terminal.lastBuffer[5, 5].symbol == "A"

    test "drawWithCursor handles buffer changes":
      let terminal = newTerminal()
      var buffer1 = newBuffer(20, 10)
      var buffer2 = newBuffer(20, 10)

      buffer1[1, 1] = cell("X")
      buffer2[1, 1] = cell("Y")
      buffer2[2, 2] = cell("Z")

      # Draw first buffer
      terminal.drawWithCursor(buffer1, 5, 5, true, CursorStyle.Default)
      check terminal.lastBuffer[1, 1].symbol == "X"

      # Draw second buffer with changes
      terminal.drawWithCursor(buffer2, 5, 5, true, CursorStyle.Default)
      check terminal.lastBuffer[1, 1].symbol == "Y"
      check terminal.lastBuffer[2, 2].symbol == "Z"

    test "drawWithCursor with empty buffer":
      let terminal = newTerminal()
      var buffer = newBuffer(10, 5)

      # Empty buffer should render without errors
      terminal.drawWithCursor(buffer, 3, 3, true, CursorStyle.Default)
      check terminal.lastBuffer.area == buffer.area

    test "drawWithCursor with styled content":
      let terminal = newTerminal()
      var buffer = newBuffer(20, 10)

      let styledCell = cell("S", style(Color.Green, Color.Black, {Bold}))
      buffer[7, 7] = styledCell

      terminal.drawWithCursor(buffer, 10, 5, true, CursorStyle.Default)
      check terminal.lastBuffer[7, 7].symbol == "S"
      check terminal.lastBuffer[7, 7].style.fg.indexed == Color.Green
      check Bold in terminal.lastBuffer[7, 7].style.modifiers

    test "drawWithCursor with unicode content":
      let terminal = newTerminal()
      var buffer = newBuffer(20, 10)

      # Wide chars go through setCell so shadow cells are placed correctly.
      buffer.setCell(0, 0, "あ", 2)
      buffer.setCell(2, 0, "🎉", 2)
      buffer[4, 0] = cell("α")

      terminal.drawWithCursor(buffer, 5, 5, true, CursorStyle.Default)
      check terminal.lastBuffer[0, 0].symbol == "あ"
      check terminal.lastBuffer[2, 0].symbol == "🎉"
      check terminal.lastBuffer[4, 0].symbol == "α"

    test "drawWithCursor cursor position boundaries":
      let terminal = newTerminal()
      var buffer = newBuffer(20, 10)

      buffer[5, 5] = cell("M")

      # Test various cursor positions
      terminal.drawWithCursor(buffer, 0, 0, true, CursorStyle.Default)
      check terminal.lastBuffer[5, 5].symbol == "M"

      terminal.drawWithCursor(buffer, 19, 9, true, CursorStyle.Default)
      check terminal.lastBuffer[5, 5].symbol == "M"

      terminal.drawWithCursor(buffer, 10, 5, true, CursorStyle.Default)
      check terminal.lastBuffer[5, 5].symbol == "M"

    test "drawWithCursor gracefully handles errors":
      let terminal = newTerminal()
      var buffer = newBuffer(20, 10)

      buffer[1, 1] = cell("E")

      # Should not raise exceptions even in error conditions
      # (actual I/O errors are difficult to simulate in tests)
      terminal.drawWithCursor(buffer, 5, 5, true, CursorStyle.Default)
      check terminal.lastBuffer[1, 1].symbol == "E"

    test "drawWithCursor records the cursor style it applied":
      let terminal = newTerminal()
      var buffer = newBuffer(20, 10)
      buffer[5, 5] = cell("X")
      terminal.drawWithCursor(buffer, 10, 5, true, CursorStyle.SteadyBlock)
      check terminal.shownCursorStyle == CursorStyle.SteadyBlock

    test "a hidden cursor leaves the recorded cursor style alone":
      let terminal = newTerminal()
      terminal.drawWithCursor(newBuffer(20, 10), 0, 0, false, CursorStyle.SteadyBlock)
      check terminal.shownCursorStyle == CursorStyle.Default

    {.push warning[Deprecated]: off.}
    test "drawWithCursor returns updated cursor style":
      let terminal = newTerminal()
      var buffer = newBuffer(20, 10)

      buffer[5, 5] = cell("X")

      # First call with Default style
      let newStyle1 = terminal.drawWithCursor(
        buffer, 10, 5, true, CursorStyle.SteadyBlock, CursorStyle.Default
      )
      # Style changed, so newStyle1 should be SteadyBlock
      check newStyle1 == CursorStyle.SteadyBlock

      # Second call with same style (no change expected)
      let newStyle2 = terminal.drawWithCursor(
        buffer, 10, 5, true, CursorStyle.SteadyBlock, CursorStyle.SteadyBlock
      )
      # Style unchanged
      check newStyle2 == CursorStyle.SteadyBlock

    test "drawWithCursor returns original lastCursorStyle when frame has no output":
      let terminal = newTerminal()
      var buffer = newBuffer(20, 10)

      # Empty buffer, hidden cursor: no output is produced, so the tracked
      # cursor style must remain unchanged.
      let returnedStyle = terminal.drawWithCursor(
        buffer, 0, 0, false, CursorStyle.SteadyBlock, CursorStyle.Default
      )
      check returnedStyle == CursorStyle.Default

    test "drawWithCursorAdopt returns updated cursor style":
      let terminal = newTerminal()
      var buffer = newBuffer(20, 10)
      let style = terminal.drawWithCursorAdopt(
        buffer, 10, 5, true, CursorStyle.SteadyBlock, CursorStyle.Default
      )
      check style == CursorStyle.SteadyBlock
      check terminal.shownCursorStyle == CursorStyle.SteadyBlock

    {.pop.}

  suite "Adopt Rendering":
    test "drawAdopt swaps buffers when areas match":
      let terminal = newTerminal()
      terminal.lastBuffer = newBuffer(10, 5)
      terminal.lastBuffer[0, 0] = cell("OLD")

      var buffer = newBuffer(10, 5)
      buffer[0, 0] = cell("NEW")

      terminal.drawAdopt(buffer, force = true)

      # lastBuffer adopts the freshly rendered grid
      check terminal.lastBuffer[0, 0].symbol == "NEW"
      # caller's buffer is recycled with the previous frame's storage
      check buffer[0, 0].symbol == "OLD"

    test "drawAdopt copies buffer when areas differ":
      let terminal = newTerminal()
      terminal.lastBuffer = newBuffer(5, 5)
      terminal.lastBuffer[0, 0] = cell("OLD")

      var buffer = newBuffer(10, 5)
      buffer[0, 0] = cell("NEW")

      terminal.drawAdopt(buffer, force = true)

      check terminal.lastBuffer[0, 0].symbol == "NEW"
      # area mismatch => copy fallback; caller keeps its own buffer
      check buffer[0, 0].symbol == "NEW"
      check terminal.lastBuffer.area == buffer.area

    test "drawWithCursorAdopt swaps buffers when areas match":
      let terminal = newTerminal()
      terminal.lastBuffer = newBuffer(10, 5)
      terminal.lastBuffer[0, 0] = cell("OLD")

      var buffer = newBuffer(10, 5)
      buffer[0, 0] = cell("NEW")

      terminal.drawWithCursorAdopt(
        buffer, 0, 0, false, CursorStyle.Default, force = true
      )

      check terminal.lastBuffer[0, 0].symbol == "NEW"
      check buffer[0, 0].symbol == "OLD"

    test "drawWithCursorAdopt copies buffer when areas differ":
      let terminal = newTerminal()
      terminal.lastBuffer = newBuffer(5, 5)
      terminal.lastBuffer[0, 0] = cell("OLD")

      var buffer = newBuffer(10, 5)
      buffer[0, 0] = cell("NEW")

      terminal.drawWithCursorAdopt(
        buffer, 0, 0, false, CursorStyle.Default, force = true
      )

      check terminal.lastBuffer[0, 0].symbol == "NEW"
      check buffer[0, 0].symbol == "NEW"
      check terminal.lastBuffer.area == buffer.area

    test "drawAdopt recycles buffer across multiple frames":
      let terminal = newTerminal()
      var buffer = newBuffer(10, 5)

      for i in 0 ..< 3:
        buffer.clear()
        buffer[0, 0] = cell($i)
        terminal.drawAdopt(buffer, force = true)
        check terminal.lastBuffer[0, 0].symbol == $i

  suite "Integration Tests":
    test "Terminal with styled content":
      let terminal = newTerminal()
      var buffer = newBuffer(terminal.size.width, terminal.size.height)

      # Add styled content
      let styledCell = cell("X", style(Color.Red, Color.Blue, {Bold, Italic}))
      buffer[5, 5] = styledCell

      # Should handle styled cells
      check buffer[5, 5].style.fg.indexed == Color.Red
      check buffer[5, 5].style.bg.indexed == Color.Blue
      check Bold in buffer[5, 5].style.modifiers

    test "Terminal with unicode content":
      let terminal = newTerminal()
      var buffer = newBuffer(20, 10)

      # Add unicode characters - wide chars go through setCell so shadow cells
      # are placed correctly.
      buffer[0, 0] = cell("α")
      buffer[1, 0] = cell("β")
      buffer.setCell(2, 0, "🚀", 2)
      buffer.setCell(4, 0, "🌟", 2)

      # Terminal should handle unicode content in lastBuffer
      terminal.lastBuffer = buffer
      check terminal.lastBuffer[0, 0].symbol == "α"
      check terminal.lastBuffer[2, 0].symbol == "🚀"

    test "Terminal buffer operations":
      let terminal = newTerminal()
      var buffer = newBuffer(terminal.getArea())

      # Fill buffer with pattern
      for y in 0 ..< buffer.area.height:
        for x in 0 ..< buffer.area.width:
          if (x + y) mod 2 == 0:
            buffer[x, y] = cell("#")
          else:
            buffer[x, y] = cell(".")

      # Terminal should work with its own area-sized buffer
      terminal.lastBuffer = buffer
      check terminal.lastBuffer.area == terminal.getArea()
      check terminal.lastBuffer[0, 0].symbol == "#"
      check terminal.lastBuffer[1, 0].symbol == "."
      check terminal.lastBuffer[0, 1].symbol == "."
      check terminal.lastBuffer[1, 1].symbol == "#"

  suite "Terminal State Management Features":
    test "Terminal mode state tracking":
      let terminal = newTerminal()

      # Initial state should be false for all modes
      check terminal.rawMode == false
      check terminal.alternateScreen == false
      check terminal.mouseEnabled == false
      check terminal.syncOutputEnabled == false

    test "Terminal size management":
      let terminal = newTerminal()

      # Terminal should have default size initially
      check terminal.size.width > 0
      check terminal.size.height > 0

      # updateSize should work without error (or skip in CI)
      try:
        terminal.updateSize()
        check terminal.size.width > 0
        check terminal.size.height > 0
      except TerminalError:
        # CI environments may not have a real terminal
        skip()

    test "Terminal area calculation":
      let terminal = newTerminal()
      let area = terminal.getArea()

      # Terminal area should match size
      check area.width == terminal.size.width
      check area.height == terminal.size.height
      check area.x == 0
      check area.y == 0

  suite "Performance Considerations":
    test "Large buffer handling":
      let terminal = newTerminal()
      let hugeBuffer = newBuffer(200, 100) # Large buffer

      # Terminal should handle large buffers in lastBuffer
      terminal.lastBuffer = hugeBuffer
      check terminal.lastBuffer.area.width == 200
      check terminal.lastBuffer.area.height == 100
      check terminal.lastBuffer.area.area() == 20000

    test "Repeated rendering with minimal changes":
      let terminal = newTerminal()
      var buffer1 = newBuffer(50, 20)
      var buffer2 = newBuffer(50, 20)

      # Terminal should track buffer changes for efficient rendering
      terminal.lastBuffer = buffer1
      let originalArea = terminal.lastBuffer.area

      terminal.lastBuffer = buffer2
      check terminal.lastBuffer.area == originalArea # Same dimensions

      # Identical buffers should have no differences
      let noDiff = buffer1.diff(buffer2)
      check noDiff.len == 0

      # Small change should have minimal diff
      buffer2[10, 10] = cell("X")
      let smallDiff = buffer1.diff(buffer2)
      check smallDiff.len == 1

    test "Buffer memory efficiency":
      # Test that buffers don't use excessive memory
      let smallBuffer = newBuffer(1, 1)
      let mediumBuffer = newBuffer(80, 24)

      # Should create buffers efficiently
      check smallBuffer.area.area() == 1
      check mediumBuffer.area.area() == 1920

  suite "Boundary Conditions":
    test "Minimum size terminal":
      # Test with very small terminal size
      var minBuffer = newBuffer(1, 1)
      check minBuffer.area.width == 1
      check minBuffer.area.height == 1

      minBuffer[0, 0] = cell("X")
      check minBuffer[0, 0].symbol == "X"

    test "Terminal position edge cases":
      # Test position values for cursor positioning
      let pos1 = pos(0, 0) # Top-left
      let pos2 = pos(-1, -1) # Negative
      let pos3 = pos(1000, 1000) # Large values

      check pos1.x == 0 and pos1.y == 0
      check pos2.x == -1 and pos2.y == -1
      check pos3.x == 1000 and pos3.y == 1000

    test "Buffer overflow protection":
      var buffer = newBuffer(5, 3)

      # Accessing out-of-bounds should be safe
      let outOfBounds = buffer[100, 100]
      check outOfBounds.symbol == " " # Should return empty cell

  suite "Cleanup Behavior":
    # Note: rawMode is exercised separately because enableRawMode calls
    # tcsetattr() on the real terminal, which would interfere with the
    # test runner. The flags below only require stdout writes (no-op when
    # stdout is a normal sink) and so are safe to toggle in tests.

    test "cleanup resets all toggleable flags":
      let terminal = newTerminal()

      terminal.enableAlternateScreen()
      terminal.enableMouse()
      terminal.enableBracketedPaste()
      terminal.enableFocusEvents()
      terminal.enableSyncOutput()

      check terminal.alternateScreen
      check terminal.mouseEnabled
      check terminal.bracketedPasteEnabled
      check terminal.focusEventsEnabled
      check terminal.syncOutputEnabled

      terminal.cleanup()

      check not terminal.alternateScreen
      check not terminal.mouseEnabled
      check not terminal.bracketedPasteEnabled
      check not terminal.focusEventsEnabled
      check not terminal.syncOutputEnabled

    test "cleanup is idempotent":
      let terminal = newTerminal()
      terminal.enableMouse()
      terminal.enableBracketedPaste()

      terminal.cleanup()
      check not terminal.mouseEnabled
      check not terminal.bracketedPasteEnabled

      # Second call must be safe: every disable is state-gated, so the
      # already-disabled flags stay false without re-issuing escapes.
      terminal.cleanup()
      check not terminal.mouseEnabled
      check not terminal.bracketedPasteEnabled

    test "cleanup with partial state disables only enabled flags":
      let terminal = newTerminal()
      terminal.enableMouse()
      terminal.enableBracketedPaste()

      check terminal.mouseEnabled
      check terminal.bracketedPasteEnabled
      check not terminal.alternateScreen
      check not terminal.focusEventsEnabled
      check not terminal.syncOutputEnabled

      terminal.cleanup()

      check not terminal.mouseEnabled
      check not terminal.bracketedPasteEnabled
      check not terminal.alternateScreen
      check not terminal.focusEventsEnabled
      check not terminal.syncOutputEnabled

    test "cleanup on freshly created terminal is safe":
      let terminal = newTerminal()
      terminal.cleanup()
      check not terminal.alternateScreen
      check not terminal.mouseEnabled
      check not terminal.bracketedPasteEnabled
      check not terminal.focusEventsEnabled
      check not terminal.syncOutputEnabled

    test "cleanup disables flag enabled last (LIFO end of sequence)":
      # alternateScreen is the final disable step in cleanup's LIFO order,
      # so this guards against accidentally truncating the sequence.
      let terminal = newTerminal()
      terminal.enableAlternateScreen()
      check terminal.alternateScreen

      terminal.cleanup()
      check not terminal.alternateScreen

    test "cleanup and suspend turn off the same modes in the same order":
      when defined(posix):
        let p = redirectStdoutToPipe()
        if p.saved == -1:
          skip()
        defer:
          restoreStdout(p)

        for suspends in [false, true]:
          let terminal = newTerminal()
          terminal.enableAlternateScreen()
          terminal.enableMouse()
          terminal.enableBracketedPaste()
          terminal.enableFocusEvents()
          terminal.enableSyncOutput()
          discard readFromPipe(p.rfd, 4096)

          if suspends:
            terminal.suspend()
          else:
            terminal.cleanup()
          let output = readFromPipe(p.rfd, 4096)

          check output ==
            ShowCursorSeq & SyncOutputDisable & FocusEventsDisable &
            BracketedPasteDisable & disableMouseMode(MouseSGR) & AlternateScreenExit
      else:
        skip()

    test "raw mode is restored between the mouse and the alternate screen":
      # It writes nothing, so the output above cannot show its place.
      check tmAlternateScreen < tmRawMode
      check tmRawMode < tmMouse

  suite "Cursor style reset":
    proc drawBar(terminal: Terminal) =
      terminal.drawWithCursor(newBuffer(4, 2), 0, 0, true, SteadyBar)

    test "cleanup puts back a style a frame set":
      let terminal = knownScreenTerminal(4, 2)
      let output = captureStdout(
        proc() =
          terminal.drawBar()
          terminal.cleanup()
      )
      check output.count(CursorStyleDefault) == 1
      check output.find(CursorStyleDefault) > output.find(getCursorStyleSeq(SteadyBar))
      check terminal.shownCursorStyle == CursorStyle.Default

    test "cleanup leaves the style alone when no frame changed it":
      let terminal = knownScreenTerminal(4, 2)
      let output = captureStdout(
        proc() =
          terminal.drawWithCursor(newBuffer(4, 2), 0, 0, true, CursorStyle.Default)
          terminal.cleanup()
      )
      check CursorStyleDefault notin output

    test "suspend puts it back and the first frame after resume sends it again":
      let terminal = knownScreenTerminal(4, 2)
      let suspended = captureStdout(
        proc() =
          terminal.drawBar()
          terminal.suspend()
      )
      check CursorStyleDefault in suspended
      let resumed = captureStdout(
        proc() =
          terminal.resume()
          terminal.drawBar()
      )
      check getCursorStyleSeq(SteadyBar) in resumed
      check terminal.shownCursorStyle == SteadyBar

    test "a frame sends the style only when the terminal does not show it":
      let terminal = knownScreenTerminal(4, 2)
      let output = captureStdout(
        proc() =
          terminal.drawBar()
          terminal.drawBar()
      )
      check output.count(getCursorStyleSeq(SteadyBar)) == 1

    test "a default frame after resume sends no reset":
      let terminal = knownScreenTerminal(4, 2)
      discard captureStdout(
        proc() =
          terminal.drawBar()
          terminal.suspend()
          terminal.resume()
      )
      let output = captureStdout(
        proc() =
          terminal.drawWithCursor(newBuffer(4, 2), 0, 0, true, CursorStyle.Default)
      )
      check CursorStyleDefault notin output

    test "a style drawn while suspended is sent again after resume":
      let terminal = knownScreenTerminal(4, 2)
      discard captureStdout(
        proc() =
          terminal.suspend()
          terminal.drawBar()
          terminal.resume()
      )
      let output = captureStdout(
        proc() =
          terminal.drawBar()
      )
      check getCursorStyleSeq(SteadyBar) in output

    test "invalidate makes the next frame send the style again":
      let terminal = knownScreenTerminal(4, 2)
      let output = captureStdout(
        proc() =
          terminal.drawBar()
          terminal.invalidate()
          terminal.drawBar()
      )
      check output.count(getCursorStyleSeq(SteadyBar)) == 2

    test "invalidate sends no default reset that is not owed":
      let terminal = knownScreenTerminal(4, 2)
      let output = captureStdout(
        proc() =
          terminal.invalidate()
          terminal.drawWithCursor(newBuffer(4, 2), 0, 0, true, CursorStyle.Default)
      )
      check CursorStyleDefault notin output

    {.push warning[Deprecated]: off.}
    test "a caller's own lastStyle still sends the style after resume":
      let terminal = knownScreenTerminal(4, 2)
      var last = CursorStyle.Default
      discard captureStdout(
        proc() =
          last = terminal.drawWithCursor(newBuffer(4, 2), 0, 0, true, SteadyBar, last)
          terminal.suspend()
          terminal.resume()
      )
      check last == SteadyBar
      let output = captureStdout(
        proc() =
          discard terminal.drawWithCursor(newBuffer(4, 2), 0, 0, true, SteadyBar, last)
      )
      check getCursorStyleSeq(SteadyBar) in output

    {.pop.}

    test "emergencyRestore puts back a style a frame set":
      let terminal = knownScreenTerminal(4, 2)
      discard captureStdout(
        proc() =
          terminal.drawBar()
      )
      let output = captureStdout(
        proc() =
          terminal.emergencyRestore()
      )
      check output == EmergencyResetSeq & CursorStyleDefault

  suite "Setup Rollback":
    test "setup rolls back partial state when raw mode fails":
      # Regression: enableAlternateScreen succeeds (write to a pipe) but
      # enableRawMode raises ENOTTY on a non-TTY stdin. setup() must roll the
      # alternate screen back instead of stranding the shell in it.
      #
      # Only meaningful on a non-TTY (the CI case): there setup() is
      # guaranteed to fail at raw mode. On a real TTY setup() would actually
      # switch screens and enter raw mode, so we skip it — mirroring why the
      # Cleanup Behavior suite avoids enableRawMode entirely.
      when defined(posix):
        if isatty(STDIN_FILENO) == 0 and isatty(STDOUT_FILENO) == 0:
          let terminal = newTerminal()
          var raised = false
          try:
            terminal.setup()
          except CatchableError:
            raised = true

          check raised
          check not terminal.alternateScreen
          check not terminal.rawMode

  when defined(posix):
    suite "Raw Mode Recovery":
      test "enableRawMode forgets an earlier end of input":
        # Latch a close on a non-tty stdin first, then move stdin onto a live
        # terminal; only the raw-mode transition may clear the latch.
        proc body() =
          clearPendingByte()
          let closed = readKeyInput()
          check closed.isSome and closed.get.kind == EventKind.InputClosed

          let (master, slave) = openPtyPair()
          if master != -1:
            let terminal = newTerminal()
            let originalPin = isStdinNonBlockingPinned()
            var rawEnabled = false
            try:
              discard dup2(slave, STDIN_FILENO)
              discard close(slave)
              terminal.enableRawMode()
              rawEnabled = true

              # The stale close must not mute the new terminal.
              var bytes = "x"
              check posix.write(master, addr bytes[0], bytes.len.cint) == 1
              let event = readKeyInput()
              check event.isSome and event.get.kind == EventKind.Key
              check event.get.key.char == "x"
            finally:
              if rawEnabled:
                terminal.disableRawMode()
              discard close(master)
              setStdinNonBlockingPinned(originalPin)

        withEndedStdin("", body)

  suite "Buffered stdout ordering":
    test "writeWithRetry flushes buffered stdout before control sequences":
      # Regression: writeWithRetry wrote control sequences directly to the fd
      # and then flushed the C stdio buffer, so buffered stdout.write data could
      # appear after the escape sequence instead of before it.
      when defined(posix):
        let p = redirectStdoutToPipe()
        if p.saved == -1:
          skip()
        defer:
          restoreStdout(p)

        stdout.write("hello")
        showCursor()

        let output = readFromPipe(p.rfd, 1024)

        check output.startsWith("hello")
        check output.contains(ShowCursorSeq)
      else:
        skip()

  suite "Writes cut off partway":
    teardown:
      # A failed check must not leave a reset pending for the next test.
      clearPendingReset()

    test "a control sequence cut off partway is aborted before the next write":
      when defined(linux):
        let output = captureCutStdout(
          4,
          proc() =
            setCursorPosition(33, 11)
            hideCursor(),
        )
        check output == "\e[12" & AbortPartialSeq & HideCursorSeq
      else:
        skip()

    test "a buffered escape sequence the stdio flush cut off is aborted":
      when defined(linux):
        let output = captureCutStdout(
          4,
          proc() =
            stdout.write("\e[38;5;1m")
            hideCursor(),
        )
        check output == "\e[38" & AbortPartialSeq & HideCursorSeq
      else:
        skip()

    test "a stdio flush that failed does not make the next stdout.write raise":
      when defined(linux):
        let output = captureCutStdout(
          4,
          proc() =
            stdout.write("\e[38;5;1m")
            hideCursor()
            stdout.write("s")
            stdout.flushFile(),
        )
        check output == "\e[38" & AbortPartialSeq & HideCursorSeq & "s"
      else:
        skip()

    test "an abort that could not go out goes before buffered stdout output":
      when defined(linux):
        # The abort after the cut write fails too, so it stays pending. "s" is
        # buffered after the cut write, so the next write sends the abort
        # before it flushes stdio.
        let output = captureCutStdout(
          4,
          proc() =
            setCursorPosition(33, 11)
            stdout.write("s")
            hideCursor(),
          failedWrites = 2,
        )
        check output == "\e[12" & AbortPartialSeq & "s" & HideCursorSeq
      else:
        skip()

  suite "emergencyRestore":
    test "writes the reset in one piece and clears every mode flag":
      when defined(posix):
        let p = redirectStdoutToPipe()
        if p.saved == -1:
          skip()
        defer:
          restoreStdout(p)

        let terminal = newTerminal()
        terminal.enableMouse()
        terminal.enableBracketedPaste()
        terminal.enableFocusEvents()
        terminal.enableSyncOutput()
        discard readFromPipe(p.rfd, 4096)

        terminal.emergencyRestore()
        let output = readFromPipe(p.rfd, 4096)

        check output == EmergencyResetSeq
        check not terminal.mouseEnabled
        check not terminal.bracketedPasteEnabled
        check not terminal.focusEventsEnabled
        check not terminal.syncOutputEnabled
      else:
        skip()

    test "leaves the alternate screen when it was entered":
      when defined(posix):
        let p = redirectStdoutToPipe()
        if p.saved == -1:
          skip()
        defer:
          restoreStdout(p)

        let terminal = newTerminal()
        terminal.enableAlternateScreen()
        discard readFromPipe(p.rfd, 4096)

        terminal.emergencyRestore()
        let output = readFromPipe(p.rfd, 4096)

        check output == EmergencyResetAltScreenSeq
        check not terminal.alternateScreen
      else:
        skip()

    test "sends the reset even when no flag is set":
      # Unlike cleanup, the flags are not consulted: a mode may be on in the
      # terminal while its write was cut off before the flag was updated.
      when defined(posix):
        let p = redirectStdoutToPipe()
        if p.saved == -1:
          skip()
        defer:
          restoreStdout(p)

        let terminal = newTerminal()
        terminal.emergencyRestore()
        terminal.emergencyRestore()
        let output = readFromPipe(p.rfd, 4096)

        check output == EmergencyResetSeq & EmergencyResetSeq
      else:
        skip()

  suite "Terminal.clearScreen":
    test "resets SGR, clears, and records a blank screen at the current size":
      when defined(posix):
        let p = redirectStdoutToPipe()
        if p.saved == -1:
          skip()
        defer:
          restoreStdout(p)

        let terminal = newTerminal()
        terminal.size = size(10, 3)
        terminal.lastBuffer = newBuffer(4, 2)
        terminal.lastBuffer[0, 0] = cell("x")

        terminal.clearScreen()

        check readFromPipe(p.rfd, 4096) == ResetAndClearScreenSeq
        check terminal.lastBuffer == newBuffer(10, 3)
      else:
        skip()

    test "the next draw writes only the cells that are not blank":
      when defined(posix):
        let p = redirectStdoutToPipe()
        if p.saved == -1:
          skip()
        defer:
          restoreStdout(p)

        let terminal = newTerminal()
        terminal.size = size(10, 3)
        terminal.clearScreen()
        discard readFromPipe(p.rfd, 4096)

        var frame = newBuffer(10, 3)
        frame[2, 1] = cell("x")
        terminal.draw(frame)
        let output = readFromPipe(p.rfd, 4096)

        check output ==
          wrapWithSyncOutput(buildDifferentialOutput(newBuffer(10, 3), frame))
        check not output.contains(ClearScreenSeq)
      else:
        skip()

    test "a clear that sent nothing raises and keeps the screen known":
      when defined(posix):
        let terminal = knownScreenTerminal(10, 3)

        var raised = false
        withFailingStdout(
          proc() =
            try:
              terminal.clearScreen()
            except IOError:
              raised = true
        )
        check raised

        var frame = newBuffer(10, 3)
        frame[2, 1] = cell("x")
        let output = captureStdout(
          proc() =
            terminal.draw(frame)
        )

        # The clear emitted nothing, so the screen still shows `lastBuffer` and
        # the next frame is a diff against it.
        check output ==
          wrapWithSyncOutput(buildDifferentialOutput(newBuffer(10, 3), frame))
      else:
        skip()

  suite "Unknown screen state":
    # A write that stops partway leaves the screen unknown, so the next frame is
    # a full render. A write that sent nothing changes nothing: the screen keeps
    # whatever it was, so a known screen stays known and its next frame is the
    # same diff again. `withFailingStdout` (EBADF, zero bytes) covers the second
    # case, `captureCutStdout` the first.

    teardown:
      # A failed check or a resume must not leave a reset pending for the
      # next test.
      clearPendingReset()

    # A frame celina wrapped needs its synchronized output block ended too.
    const frameReset = AbortPartialSeq & Osc8Reset & "\e[0m" & SyncOutputDisable

    test "a known screen diffs, and invalidate makes the next draw a full render":
      when defined(posix):
        let terminal = knownScreenTerminal(10, 3)
        var frame = newBuffer(10, 3)
        frame[2, 1] = cell("x")

        let diff = captureStdout(
          proc() =
            terminal.draw(frame)
        )
        check diff ==
          wrapWithSyncOutput(buildDifferentialOutput(newBuffer(10, 3), frame))

        terminal.invalidate()
        let drawn = captureStdout(
          proc() =
            terminal.draw(frame)
        )
        check drawn == wrapWithSyncOutput(buildFullRenderOutput(frame))
        # `lastBuffer` is kept; the state alone makes the next frame a full render.
        check terminal.lastBuffer.area == rect(0, 0, 10, 3)
      else:
        skip()

    test "a write that sent nothing keeps the screen known":
      when defined(posix):
        let terminal = knownScreenTerminal(10, 3)
        var frame = newBuffer(10, 3)
        frame[2, 1] = cell("x")
        withFailingStdout(
          proc() =
            terminal.draw(frame)
        )

        var next = frame
        next[3, 1] = cell("y")
        let output = captureStdout(
          proc() =
            terminal.draw(next)
        )
        # Not a full repaint: nothing was emitted, so the screen still shows
        # `lastBuffer` and the next frame is a diff against it.
        check output ==
          wrapWithSyncOutput(buildDifferentialOutput(newBuffer(10, 3), next))
        check output != buildFullRenderOutput(next)
      else:
        skip()

    test "a failed drawWithCursor keeps the previous cursor style and the screen known":
      when defined(posix):
        let terminal = knownScreenTerminal(10, 3)
        var frame = newBuffer(10, 3)
        frame[2, 1] = cell("x")
        withFailingStdout(
          proc() =
            terminal.drawWithCursor(frame, 1, 1, true, SteadyBar)
        )
        check terminal.shownCursorStyle == CursorStyle.Default

        let output = captureStdout(
          proc() =
            terminal.drawWithCursor(frame, 1, 1, true, SteadyBar)
        )
        let (expected, _) = buildOutputWithCursor(
          newBuffer(10, 3),
          frame,
          1,
          1,
          true,
          SteadyBar,
          lastCursorStyle = CursorStyle.Default,
        )
        check output == wrapWithSyncOutput(expected)
      else:
        skip()

    test "a draw cut off partway is reset at once and the next draw is full":
      when defined(linux):
        let terminal = knownScreenTerminal(10, 3)
        var frame = newBuffer(10, 3)
        frame[2, 1] = cell("x")
        var next = frame
        next[3, 1] = cell("y")
        let output = captureCutStdout(
          4,
          proc() =
            terminal.draw(frame)
            terminal.draw(next),
        )

        let cutFrame =
          wrapWithSyncOutput(buildDifferentialOutput(newBuffer(10, 3), frame))
        # The cut write's own reset goes out at once (its no-wait try), then the
        # next frame is a full render in a new synchronized output block.
        check output ==
          cutFrame[0 ..< 4] & frameReset &
          wrapWithSyncOutput(buildFullRenderOutput(next))
      else:
        skip()

    test "a clear after a cut write is reset first and makes the screen known":
      when defined(linux):
        let terminal = knownScreenTerminal(10, 3)
        var frame = newBuffer(10, 3)
        frame[2, 1] = cell("x")
        discard captureCutStdout(
          4,
          proc() =
            terminal.draw(frame),
          failedWrites = 2,
        )

        let cleared = captureStdout(
          proc() =
            terminal.clearScreen()
        )
        # The frame named the OSC 8, SGR and block resets; the clear adds only
        # its own reset-and-clear.
        check cleared == frameReset & ResetAndClearScreenSeq

        let output = captureStdout(
          proc() =
            terminal.draw(frame)
        )
        check output ==
          wrapWithSyncOutput(buildDifferentialOutput(newBuffer(10, 3), frame))
      else:
        skip()

    test "an adopt draw that sent nothing keeps the screen known":
      when defined(posix):
        let terminal = knownScreenTerminal(10, 3)
        var frame = newBuffer(10, 3)
        frame[2, 1] = cell("x")
        var buffer = frame
        withFailingStdout(
          proc() =
            terminal.drawAdopt(buffer)
        )
        # Nothing was adopted: the caller keeps the grid it rendered.
        check buffer == frame

        # The next frame is the same diff again, as with `draw`.
        let output = captureStdout(
          proc() =
            terminal.drawAdopt(buffer)
        )
        check output ==
          wrapWithSyncOutput(buildDifferentialOutput(newBuffer(10, 3), frame))
      else:
        skip()

    test "a clear cut off partway leaves the next draw full":
      when defined(linux):
        let terminal = knownScreenTerminal(10, 3)
        var raised = false
        discard captureCutStdout(
          4,
          proc() =
            try:
              terminal.clearScreen()
            except IOError:
              raised = true,
        )
        check raised

        var frame = newBuffer(10, 3)
        frame[2, 1] = cell("x")
        let output = captureStdout(
          proc() =
            terminal.draw(frame)
        )
        # The clear stopped partway, so the screen is unknown: full render.
        check output == wrapWithSyncOutput(buildFullRenderOutput(frame))
      else:
        skip()

    test "a render that sent nothing raises and keeps the screen known":
      when defined(posix):
        let terminal = knownScreenTerminal(10, 3)
        var frame = newBuffer(10, 3)
        frame[2, 1] = cell("x")

        var raised = false
        withFailingStdout(
          proc() =
            try:
              terminal.render(frame)
            except TerminalError:
              raised = true
        )
        check raised

        let diff = captureStdout(
          proc() =
            terminal.render(frame)
        )
        check diff == buildDifferentialOutput(newBuffer(10, 3), frame)
      else:
        skip()

    test "a render cut off partway makes the next render full":
      when defined(linux):
        let terminal = knownScreenTerminal(10, 3)
        var frame = newBuffer(10, 3)
        frame[2, 1] = cell("x")

        var raised = false
        let cut = captureCutStdout(
          4,
          proc() =
            try:
              terminal.render(frame)
            except TerminalError:
              raised = true,
        )
        check raised

        # A diff against the old `lastBuffer` would be wrong: render in full.
        let rendered = captureStdout(
          proc() =
            terminal.render(frame)
        )
        check rendered == buildFullRenderOutput(frame)

        # Known again: render diffs.
        var next = frame
        next[3, 1] = cell("y")
        let diff = captureStdout(
          proc() =
            terminal.render(next)
        )
        check diff == buildDifferentialOutput(frame, next)
        # The low-level render is not wrapped, so only the OSC 8 and SGR resets.
        check (AbortPartialSeq & Osc8Reset & "\e[0m") in cut
      else:
        skip()

    test "renderFull forces, so a failed one leaves the screen unknown":
      when defined(posix):
        let terminal = knownScreenTerminal(10, 3)
        var frame = newBuffer(10, 3)
        frame[2, 1] = cell("x")

        var raised = false
        withFailingStdout(
          proc() =
            try:
              terminal.renderFull(frame)
            except TerminalError:
              raised = true
        )
        check raised

        # `force` is an invalidation, so even a clear that sent nothing leaves
        # the next frame a full render.
        let rendered = captureStdout(
          proc() =
            terminal.render(frame)
        )
        check rendered == buildFullRenderOutput(frame)
      else:
        skip()

    test "render and renderFull render in full after a resize":
      when defined(posix):
        let terminal = knownScreenTerminal(10, 3)
        var frame = newBuffer(20, 5)
        frame[2, 1] = cell("x")

        # The areas differ, so a diff against a cropped `lastBuffer` would be
        # wrong. The sync render is not wrapped in synchronized output.
        let rendered = captureStdout(
          proc() =
            terminal.render(frame)
        )
        check rendered == buildFullRenderOutput(frame)
        check SyncOutputEnable notin rendered
      else:
        skip()

    test "resume sends the reset before its first write":
      when defined(posix):
        let terminal = newTerminal()
        discard captureStdout(
          proc() =
            terminal.suspend()
        )
        # Another program had the terminal and may have left a sequence, an
        # OSC 8 link, attributes set, or a block celina wrapped open.
        let resumed = captureStdout(
          proc() =
            terminal.resume()
        )
        check resumed ==
          AbortPartialSeq & Osc8Reset & "\e[0m" & SyncOutputDisable & HideCursorSeq
        check not resetPending()
      else:
        skip()

    test "a hand back after resume resets the attributes the other program left":
      when defined(posix):
        # `resume` and `suspend` do not write a frame, so nothing else restores
        # the attributes another program left set: without the SGR reset the
        # shell inherits them. The next frame would start with one, but a
        # hand back is not guaranteed to be followed by a frame.
        let terminal = newTerminal()
        let handedBack = captureStdout(
          proc() =
            terminal.suspend()
            terminal.resume()
            terminal.cleanup()
        )
        check "\e[0m" in handedBack
        check handedBack.endsWith(ShowCursorSeq)
      else:
        skip()

    test "resume widens a pending reset instead of replacing it":
      when defined(posix):
        # A frame that stopped partway leaves its reset pending, the SGR one
        # included. `resume` names the resets another program may have left
        # open, so it adds to what is pending; replacing it would drop the SGR
        # reset the cut frame still needs.
        let terminal = newTerminal()
        discard captureStdout(
          proc() =
            terminal.suspend()
        )
        setPendingReset({srOsc8, srSgr, srSyncEnd})
        let resumed = captureStdout(
          proc() =
            terminal.resume()
        )
        check resumed ==
          AbortPartialSeq & Osc8Reset & "\e[0m" & SyncOutputDisable & HideCursorSeq
        check not resetPending()
      else:
        skip()

    test "the first draw after resume is a full render":
      when defined(posix):
        let terminal = knownScreenTerminal(10, 3)
        var frame = newBuffer(10, 3)
        frame[2, 1] = cell("x")
        discard captureStdout(
          proc() =
            terminal.suspend()
            terminal.resume()
        )

        let drawn = captureStdout(
          proc() =
            terminal.draw(frame)
        )
        check drawn == wrapWithSyncOutput(buildFullRenderOutput(frame))
      else:
        skip()

    test "cleanup and suspend send the reset of a cut write first":
      when defined(linux):
        let terminal = knownScreenTerminal(10, 3)
        let known = captureStdout(
          proc() =
            terminal.cleanup()
        )
        check known == ShowCursorSeq

        var frame = newBuffer(10, 3)
        frame[2, 1] = cell("x")
        discard captureCutStdout(
          4,
          proc() =
            terminal.draw(frame),
          failedWrites = 2,
        )
        let cleaned = captureStdout(
          proc() =
            terminal.cleanup()
        )
        check cleaned == frameReset & ShowCursorSeq

        discard captureCutStdout(
          4,
          proc() =
            terminal.draw(frame),
          failedWrites = 2,
        )
        let suspended = captureStdout(
          proc() =
            terminal.suspend()
        )
        check suspended == frameReset & ShowCursorSeq
      else:
        skip()

    test "a reset keeps the synchronized output block the app opened":
      when defined(linux):
        # With mode 2026 on, celina does not wrap its frames, so a cut frame
        # leaves the app's block open and the reset must not close it.
        let terminal = knownScreenTerminal(10, 3)
        discard captureStdout(
          proc() =
            terminal.enableSyncOutput()
        )
        var frame = newBuffer(10, 3)
        frame[2, 1] = cell("x")
        const appReset = AbortPartialSeq & Osc8Reset & "\e[0m"
        discard captureCutStdout(
          4,
          proc() =
            terminal.draw(frame),
          failedWrites = 2,
        )

        let cleared = captureStdout(
          proc() =
            terminal.clearScreen()
        )
        check cleared == appReset & ResetAndClearScreenSeq

        # cleanup ends the app's block once, in its own step.
        discard captureCutStdout(
          4,
          proc() =
            terminal.draw(frame),
          failedWrites = 2,
        )
        let cleaned = captureStdout(
          proc() =
            terminal.cleanup()
        )
        check cleaned == appReset & ShowCursorSeq & SyncOutputDisable
      else:
        skip()
