# Tests for async_terminal module

import std/[unittest, strutils, posix, importutils, oserrors]
from std/times import epochTime

import ../celina/async/[async_backend, async_buffer]
import ../celina/core/[geometry, colors, buffer, errors, screen_state]

import ../celina/async/async_terminal {.all.}
import ../celina/async/async_io {.all.}
import ./stdout_capture
import ../celina/core/terminal_common
from ../celina/core/output_stream import
  clearPendingReset, resetPending, setPendingReset, srAbort, srOsc8, srSgr, srSyncEnd,
  streamFd

when hasChronos:
  import std/deques

privateAccess(AsyncTerminal)

# Test helpers
proc createTestBuffer(width, height: int, fillChar: string = " "): Buffer =
  result = newBuffer(rect(0, 0, width, height))
  for y in 0 ..< height:
    for x in 0 ..< width:
      result[x, y] = cell(fillChar, defaultStyle())

# Helper to create terminal without fd registration for testing
proc createTestTerminal(): AsyncTerminal =
  result = AsyncTerminal(
    size: size(80, 24), alternateScreen: false, rawMode: false, mouseEnabled: false
  )
  # Initialize lastBuffer without fd registration
  result.lastBuffer = newBuffer(rect(0, 0, result.size.width, result.size.height))

proc knownScreenTerminal(width, height: int): AsyncTerminal =
  ## A terminal whose screen is known at the given size: `clearScreenAsync`
  ## records a blank screen, so the next frame is a diff against it. Its own
  ## output is captured, so a test's capture starts clean.
  let terminal = createTestTerminal()
  terminal.size = size(width, height)
  discard captureStdout(
    proc() =
      waitFor terminal.clearScreenAsync()
  )
  terminal

suite "AsyncTerminal Basic Operations":
  test "newAsyncTerminal creates terminal with default state":
    # Test the structure without fd registration
    let terminal = createTestTerminal()
    check:
      terminal.size.width == 80 # Test terminal default
      terminal.size.height == 24 # Test terminal default
      not terminal.alternateScreen
      not terminal.rawMode
      not terminal.mouseEnabled
      terminal.lastBuffer.area.width > 0

  test "updateSize gets terminal dimensions":
    let terminal = createTestTerminal()
    try:
      terminal.updateSize()
      # Size should change to actual terminal size
      check terminal.size.width > 0
      check terminal.size.height > 0
    except TerminalError:
      # CI environments may not have a real terminal
      skip()

  test "getTerminalSizeAsync returns valid size":
    let size = getTerminalSizeAsync()
    check:
      size.width > 0
      size.height > 0
      # Should be at least minimum reasonable terminal size (or fallback)
      size.width >= 10
      size.height >= 5

suite "AsyncTerminal State Management":
  test "alternate screen state tracking":
    let terminal = createTestTerminal()
    check not terminal.isAlternateScreen()

    terminal.enableAlternateScreen()
    check terminal.isAlternateScreen()

    terminal.disableAlternateScreen()
    check not terminal.isAlternateScreen()

  test "mouse enabled state tracking":
    let terminal = createTestTerminal()
    check not terminal.isMouseEnabled()

    terminal.enableMouse()
    check terminal.isMouseEnabled()

    terminal.disableMouse()
    check not terminal.isMouseEnabled()

  test "getSize and getArea consistency":
    let terminal = createTestTerminal()
    let size = terminal.getSize()
    let area = terminal.getArea()

    check:
      area.x == 0
      area.y == 0
      area.width == size.width
      area.height == size.height

# Terminal display affecting tests removed to prevent interference

suite "AsyncTerminal Rendering":
  test "buffer operations without async terminal":
    # Test basic buffer operations without real terminal
    let terminal = createTestTerminal()
    let buffer = createTestBuffer(10, 5, "T")

    # Test buffer state management
    terminal.lastBuffer = buffer
    check terminal.lastBuffer.area == buffer.area

    # Test with AsyncBuffer
    let asyncBuffer = newAsyncBuffer(rect(0, 0, 8, 4))
    try:
      waitFor(asyncBuffer.setCellAsync(0, 0, cell("A")))
      waitFor(asyncBuffer.setCellAsync(1, 1, cell("B")))

      # Verify cells were set
      check asyncBuffer.getCell(0, 0).symbol == "A"
      check asyncBuffer.getCell(1, 1).symbol == "B"
    except CatchableError:
      check false

suite "AsyncTerminal Buffer Management":
  test "buffer state management":
    let terminal = createTestTerminal()

    # Test basic buffer management
    let buffer1 = createTestBuffer(5, 3, "1")
    terminal.lastBuffer = buffer1
    check terminal.lastBuffer.area == buffer1.area

    # Test buffer modification
    var buffer2 = createTestBuffer(5, 3, "1")
    buffer2[0, 0] = cell("2", defaultStyle())
    buffer2[2, 1] = cell("3", defaultStyle())

    terminal.lastBuffer = buffer2
    check terminal.lastBuffer[0, 0].symbol == "2"
    check terminal.lastBuffer[2, 1].symbol == "3"

  test "buffer area management":
    let terminal = createTestTerminal()

    # Test size change handling
    let buffer1 = createTestBuffer(5, 3)
    terminal.lastBuffer = buffer1

    let buffer2 = createTestBuffer(7, 4)
    terminal.lastBuffer = buffer2
    check terminal.lastBuffer.area == buffer2.area

suite "AsyncTerminal Basic Error Handling":
  test "terminal creation":
    let terminal = createTestTerminal()
    check terminal != nil
    check terminal.size.width == 80
    check terminal.size.height == 24

  test "AsyncTerminalError type exists":
    # Test that AsyncTerminalError is properly defined
    let err = AsyncTerminalError(msg: "Test error")
    check err.msg == "Test error"

  test "Terminal operations with invalid buffer sizes":
    let terminal = createTestTerminal()

    # Terminal should handle empty buffer gracefully
    let emptyBuffer = newBuffer(0, 0)
    terminal.lastBuffer = emptyBuffer
    check terminal.lastBuffer.area.isEmpty()
    check terminal.lastBuffer.area.width == 0
    check terminal.lastBuffer.area.height == 0

  test "Terminal operations with oversized buffers":
    let terminal = createTestTerminal()

    # Terminal should handle buffers larger than screen
    let largeBuffer = newBuffer(terminal.size.width * 2, terminal.size.height * 2)
    terminal.lastBuffer = largeBuffer
    check largeBuffer.area.width > terminal.size.width
    check largeBuffer.area.height > terminal.size.height
    check largeBuffer.area.width == terminal.size.width * 2

suite "AsyncTerminal ANSI Escape Sequences":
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
    let terminal = createTestTerminal()
    let area = terminal.getArea()

    check area.x == 0
    check area.y == 0
    check area.width > 0
    check area.height > 0

suite "AsyncTerminal Control Sequence Writes":
  # These exercise the control writes that now route through async_io's
  # writeOrRaiseAsync/tryWriteAsync instead of a discarded stdout.flushFile().
  # On a writable fd the full sequence is flushed, so none of them must raise;
  # a short count would raise (critical clears) or be logged under
  # -d:celinaDebug (best-effort cursor control).
  test "clearScreenAsync completes a full write without raising":
    waitFor clearScreenAsync()

  test "line clears complete without raising":
    waitFor clearLineAsync()
    waitFor clearToEndOfLineAsync()
    waitFor clearToStartOfLineAsync()

  test "cursor show/hide/position/move complete without raising":
    waitFor hideCursorAsync()
    waitFor showCursorAsync()
    waitFor setCursorPositionAsync(0, 0)
    waitFor setCursorPositionAsync(pos(0, 0))
    waitFor moveCursorAsync(0, 0)

  test "showCursorAtAsync emits position and show in one sequence":
    waitFor showCursorAtAsync(0, 0)
    waitFor showCursorAtAsync(pos(0, 0))

  test "renderCellAsync writes a styled cell without raising":
    # renderCellAsync now concatenates cursor+style+symbol+reset into one
    # tryWriteAsync; a full write on a writable fd must not raise.
    let styledCell = cell("X", style(Color.Red, Color.Blue, {Bold}))
    waitFor renderCellAsync(styledCell, 0, 0)

  test "renderCellAsync writes an unstyled cell without raising":
    waitFor renderCellAsync(cell("Y"), 0, 0)

  test "renderCellAsync never emits raw OSC 52 from a directly built Cell":
    # renderCellAsync bypasses the buffer, so it must sanitize itself.
    let evil = Cell(symbol: "\x1b]52;c;Hi\x07", style: defaultStyle(), hyperlink: "")
    let output = captureStdout(
      proc() =
        waitFor renderCellAsync(evil, 0, 0)
    )
    check "\x1b]52" notin output
    check "\x07" notin output
    # The payload collapses to a single blank so the cell keeps its column.
    check " ]52;c;Hi " notin output
    check output.endsWith(" ")

    let c1 = Cell(symbol: "\xc2\x9b", style: defaultStyle(), hyperlink: "")
    let c1Output = captureStdout(
      proc() =
        waitFor renderCellAsync(c1, 0, 0)
    )
    check "\xc2\x9b" notin c1Output

  test "window title procs complete without raising":
    # These route through best-effort tryWriteAsync; a full write must not raise.
    waitFor setWindowTitleAsync("celina-test")
    waitFor setIconNameAsync("celina")
    waitFor setTitleOnlyAsync("celina-test")

suite "AsyncTerminal.clearScreenAsync":
  test "resets SGR, clears, and records a blank screen at the current size":
    let terminal = createTestTerminal()
    terminal.size = size(10, 3)
    terminal.lastBuffer = newBuffer(4, 2)
    terminal.lastBuffer[0, 0] = cell("x")

    let output = captureStdout(
      proc() =
        waitFor terminal.clearScreenAsync()
    )

    check output == ResetAndClearScreenSeq
    check terminal.lastBuffer == newBuffer(10, 3)

  test "the next draw writes only the cells that are not blank":
    let terminal = createTestTerminal()
    terminal.size = size(10, 3)
    var frame = newBuffer(10, 3)
    frame[2, 1] = cell("x")

    let output = captureStdout(
      proc() =
        waitFor terminal.clearScreenAsync()
        waitFor terminal.drawAsync(frame)
    )

    check output ==
      ResetAndClearScreenSeq &
      wrapWithSyncOutput(buildDifferentialOutput(newBuffer(10, 3), frame))

  test "a clear that sent nothing raises and keeps the screen known":
    let terminal = knownScreenTerminal(10, 3)
    var frame = newBuffer(10, 3)
    frame[2, 1] = cell("x")

    var raised = false
    withFailingStdout(
      proc() =
        try:
          waitFor terminal.clearScreenAsync()
        except IOError:
          raised = true
    )
    check raised

    let output = captureStdout(
      proc() =
        waitFor terminal.drawAsync(frame)
    )

    # The clear emitted nothing, so the screen still shows `lastBuffer` and the
    # next frame is a diff against it.
    check output == wrapWithSyncOutput(buildDifferentialOutput(newBuffer(10, 3), frame))

suite "AsyncTerminal unknown screen state":
  # A write that stops partway leaves the screen unknown, so the next frame is a
  # full render. A write that sent nothing changes nothing: the screen keeps
  # whatever it was, so a known screen stays known and its next frame is the
  # same diff again. `withFailingStdout` (EBADF, zero bytes) covers the second
  # case, `captureCutStdout` the first.

  teardown:
    # A failed check or a resume must not leave a reset pending for the next
    # test.
    clearPendingReset()

  # A frame celina wrapped needs its synchronized output block ended too.
  const frameReset = AbortPartialSeq & Osc8Reset & "\e[0m" & SyncOutputDisable

  test "a known screen diffs, and invalidate makes the next draw full":
    let terminal = knownScreenTerminal(10, 3)
    var frame = newBuffer(10, 3)
    frame[2, 1] = cell("x")

    let diff = captureStdout(
      proc() =
        waitFor terminal.drawAsync(frame)
    )
    check diff == wrapWithSyncOutput(buildDifferentialOutput(newBuffer(10, 3), frame))

    terminal.invalidate()
    let drawn = captureStdout(
      proc() =
        waitFor terminal.drawAsync(frame)
    )
    check drawn == wrapWithSyncOutput(buildFullRenderOutput(frame))
    # `lastBuffer` is kept; the state alone makes the next frame a full render.
    check terminal.lastBuffer.area == rect(0, 0, 10, 3)

  test "a write that sent nothing keeps the screen known":
    let terminal = knownScreenTerminal(10, 3)
    var frame = newBuffer(10, 3)
    frame[2, 1] = cell("x")
    var raised = false
    withFailingStdout(
      proc() =
        try:
          waitFor terminal.drawAsync(frame)
        except TerminalError:
          raised = true
    )
    check raised

    var next = frame
    next[3, 1] = cell("y")
    let output = captureStdout(
      proc() =
        waitFor terminal.drawAsync(next)
    )
    # Not a full repaint: nothing was emitted, so the screen still shows
    # `lastBuffer` and the next frame is a diff against it.
    check output == wrapWithSyncOutput(buildDifferentialOutput(newBuffer(10, 3), next))

  test "an adopt draw that sent nothing leaves the next draw full":
    let terminal = knownScreenTerminal(10, 3)
    var frame = newBuffer(10, 3)
    frame[2, 1] = cell("x")
    let asyncBuffer = newAsyncBuffer(10, 3)
    asyncBuffer.updateFromBuffer(frame)
    withFailingStdout(
      proc() =
        waitFor terminal.drawWithCursorAdoptAsync(asyncBuffer, 1, 1, true, SteadyBar)
    )
    check terminal.shownCursorStyle == CursorStyle.Default

    let output = captureStdout(
      proc() =
        waitFor terminal.drawWithCursorAdoptAsync(asyncBuffer, 1, 1, true, SteadyBar)
    )
    let (expected, _) = buildOutputWithCursor(
      newBuffer(10, 3),
      frame,
      1,
      1,
      true,
      SteadyBar,
      lastCursorStyle = CursorStyle.Default,
      force = true,
    )
    # The grid was in the caller's hands while the failed write ran, so the
    # screen is unknown and this frame is a full render.
    check output == wrapWithSyncOutput(expected)

  test "a failed drawWithCursorAsync keeps the screen known":
    let terminal = knownScreenTerminal(10, 3)
    var frame = newBuffer(10, 3)
    frame[2, 1] = cell("x")

    withFailingStdout(
      proc() =
        waitFor terminal.drawWithCursorAsync(frame, 1, 1, true, SteadyBar)
    )
    check terminal.shownCursorStyle == CursorStyle.Default

    let output = captureStdout(
      proc() =
        waitFor terminal.drawWithCursorAsync(frame, 1, 1, true, SteadyBar)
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

  test "a draw cut off partway is reset at once and the next draw is full":
    when defined(linux):
      let terminal = knownScreenTerminal(10, 3)
      var frame = newBuffer(10, 3)
      frame[2, 1] = cell("x")
      var next = frame
      next[3, 1] = cell("y")
      # `drawAsync` raises on a truncated frame (it does not swallow it), so the
      # cut first draw is caught; the second one is the point of the test.
      let cutDraw = proc() =
        try:
          waitFor terminal.drawAsync(frame)
        except TerminalError:
          discard
        waitFor terminal.drawAsync(next)
      let output = captureCutStdout(4, cutDraw)

      let cutFrame =
        wrapWithSyncOutput(buildDifferentialOutput(newBuffer(10, 3), frame))
      check output ==
        cutFrame[0 ..< 4] & frameReset & wrapWithSyncOutput(buildFullRenderOutput(next))
    else:
      skip()

  test "a clear after a cut write is reset first and makes the screen known":
    when defined(linux):
      let terminal = knownScreenTerminal(10, 3)
      var frame = newBuffer(10, 3)
      frame[2, 1] = cell("x")
      let cutDraw = proc() =
        try:
          waitFor terminal.drawAsync(frame)
        except TerminalError:
          discard
      discard captureCutStdout(4, cutDraw, failedWrites = 2)

      let output = captureStdout(
        proc() =
          waitFor terminal.clearScreenAsync()
          waitFor terminal.drawAsync(frame)
      )
      check output ==
        frameReset & ResetAndClearScreenSeq &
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
            waitFor terminal.clearScreenAsync()
          except IOError:
            raised = true,
      )
      check raised

      var frame = newBuffer(10, 3)
      frame[2, 1] = cell("x")
      let output = captureStdout(
        proc() =
          waitFor terminal.drawAsync(frame)
      )
      # The clear stopped partway, so the screen is unknown: full render.
      check output == wrapWithSyncOutput(buildFullRenderOutput(frame))
    else:
      skip()

  test "a renderAsync that sent nothing keeps the screen known":
    let terminal = knownScreenTerminal(10, 3)
    var frame = newBuffer(10, 3)
    frame[2, 1] = cell("x")

    var raised = false
    withFailingStdout(
      proc() =
        try:
          waitFor terminal.renderAsync(frame)
        except TerminalError:
          raised = true
    )
    check raised

    let output = captureStdout(
      proc() =
        waitFor terminal.renderAsync(frame)
    )
    check output == wrapWithSyncOutput(buildDifferentialOutput(newBuffer(10, 3), frame))

  test "a renderAsync cut off partway makes the next render full":
    when defined(linux):
      let terminal = knownScreenTerminal(10, 3)
      var frame = newBuffer(10, 3)
      frame[2, 1] = cell("x")

      var raised = false
      let cutProc = proc() =
        try:
          waitFor terminal.renderAsync(frame)
        except TerminalError:
          raised = true
      discard captureCutStdout(4, cutProc)
      check raised

      # A diff against the old `lastBuffer` would be wrong: render in full.
      let output = captureStdout(
        proc() =
          waitFor terminal.renderAsync(frame)
      )
      check output == wrapWithSyncOutput(buildFullRenderOutput(frame))
    else:
      skip()

  test "renderAsync renders in full after a resize":
    let terminal = knownScreenTerminal(10, 3)
    var frame = newBuffer(20, 5)
    frame[2, 1] = cell("x")

    let output = captureStdout(
      proc() =
        waitFor terminal.renderAsync(frame)
    )
    check output == wrapWithSyncOutput(buildFullRenderOutput(frame))

  test "resumeAsync sends the reset before its first write":
    let terminal = knownScreenTerminal(10, 3)
    discard captureStdout(
      proc() =
        waitFor terminal.suspendAsync()
    )
    # Another program had the terminal and may have left a sequence, an OSC 8
    # link, attributes set, or a block celina wrapped open.
    let resumed = captureStdout(
      proc() =
        waitFor terminal.resumeAsync()
    )
    check resumed ==
      AbortPartialSeq & Osc8Reset & "\e[0m" & SyncOutputDisable & HideCursorSeq
    check not resetPending()

  test "a hand back after resumeAsync resets the attributes left behind":
    # `suspendAsync`, `resumeAsync` and `cleanup` write no frame, so nothing
    # else restores the attributes another program left set: without the SGR
    # reset the shell inherits them. The next frame would start with one, but a
    # hand back is not guaranteed to be followed by a frame.
    let terminal = knownScreenTerminal(10, 3)
    let handedBack = captureStdout(
      proc() =
        waitFor terminal.suspendAsync()
        waitFor terminal.resumeAsync()
        waitFor terminal.cleanupAsync()
    )
    check "\e[0m" in handedBack
    check handedBack.endsWith(ShowCursorSeq)

  test "the first draw after resumeAsync is a full render":
    let terminal = knownScreenTerminal(10, 3)
    var frame = newBuffer(10, 3)
    frame[2, 1] = cell("x")
    discard captureStdout(
      proc() =
        waitFor terminal.suspendAsync()
        waitFor terminal.resumeAsync()
    )

    let output = captureStdout(
      proc() =
        waitFor terminal.drawAsync(frame)
    )
    check output == wrapWithSyncOutput(buildFullRenderOutput(frame))

  test "cleanup, cleanupAsync and suspendAsync send the reset of a cut write first":
    when defined(linux):
      let terminal = knownScreenTerminal(10, 3)
      let known = captureStdout(
        proc() =
          waitFor terminal.cleanupAsync()
      )
      check known == ShowCursorSeq

      var frame = newBuffer(10, 3)
      frame[2, 1] = cell("x")
      let cutDraw = proc() =
        try:
          waitFor terminal.drawAsync(frame)
        except TerminalError:
          discard

      discard captureCutStdout(4, cutDraw, failedWrites = 2)
      let cleanedAsync = captureStdout(
        proc() =
          waitFor terminal.cleanupAsync()
      )
      check cleanedAsync == frameReset & ShowCursorSeq

      discard captureCutStdout(4, cutDraw, failedWrites = 2)
      let cleaned = captureStdout(
        proc() =
          terminal.cleanup()
      )
      check cleaned == frameReset & ShowCursorSeq

      discard captureCutStdout(4, cutDraw, failedWrites = 2)
      let suspended = captureStdout(
        proc() =
          waitFor terminal.suspendAsync()
      )
      check suspended == frameReset & ShowCursorSeq
    else:
      skip()

  # `F_SETPIPE_SZ` is a Linux extension, so the pipe can only be shrunk here.
  when defined(linux) and hasChronos:
    var F_SETPIPE_SZ {.importc: "F_SETPIPE_SZ", header: "<fcntl.h>".}: cint

    # A chronos cancel must reach the caller (a `cancelAndWait` shutdown depends
    # on it) and count as a partial write: the frame may have gone out in part.
    # The body is an `async` proc because a chronos cancel has to be awaited to
    # observe; the test itself only `waitFor`s the result.
    proc cancelDuringFrameDraw(
        terminal: AsyncTerminal, frame: Buffer
    ): Future[tuple[cancelled: bool, style: CursorStyle, note: string]] {.async.} =
      var fds: array[2, cint]
      if pipe(fds) != 0:
        return (cancelled: false, style: CursorStyle.Default, note: "pipe failed")
      # A small pipe buffer, so even a modest frame parks on EAGAIN instead of
      # waiting for the 64 KiB default to fill. `F_SETPIPE_SZ` returns the new
      # size, so only -1 is a failure. The caller pins the frame to be larger
      # than what is asked for here; if the shrink does not take (a sandbox that
      # forbids it, a pipe-user-pages limit) the whole frame would fit the
      # default buffer and the write would never park, so say so instead of
      # letting that read as a lost cancel.
      let shrunk = fcntl(fds[1], F_SETPIPE_SZ, 4096)
      if shrunk < 0:
        let why = osErrorMsg(osLastError()) # before any other call touches errno
        discard close(fds[0])
        discard close(fds[1])
        return (
          cancelled: false,
          style: CursorStyle.Default,
          note: "cannot shrink the pipe buffer: " & why,
        )
      for fd in fds:
        discard fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) or O_NONBLOCK)
      stdout.flushFile()
      let saved = dup(STDOUT_FILENO)
      if saved < 0:
        discard close(fds[0])
        discard close(fds[1])
        return (cancelled: false, style: CursorStyle.Default, note: "dup failed")

      var
        cancelled = false
        note = ""
      try:
        discard dup2(fds[1], STDOUT_FILENO)
        let fut = terminal.drawWithCursorAsync(frame, 0, 0, true, CursorStyle.Default)
        # The pipe holds 4096 bytes and the frame is larger than that (the
        # caller checks the margin), so once bytes are observable on the read
        # end the writer is parked mid-write: wait for that instead of assuming a
        # fixed sleep gets the cancel there. The probe never blocks (timeout 0);
        # the `await` yields to the writer.
        var started = false
        for _ in 0 ..< 500: # up to ~5 s
          var pfd: Tpollfd
          pfd.fd = fds[0]
          pfd.events = POLLIN
          pfd.revents = 0
          if posix.poll(addr pfd, 1, 0) > 0:
            started = true
            break
          await sleepMs(10)
        if not started:
          note = "frame write did not start within the wait bound"
        else:
          fut.cancelSoon()
          try:
            # Awaiting the future itself is what observes the error: `join` and
            # `cancelAndWait` swallow it, which is the bug this test pins down.
            await fut
            # It returned without raising, so the write finished on its own —
            # went out in full, or gave up on a short count. Either way the
            # cancel was not observed, and saying so keeps a failure from
            # arriving with no reason at all.
            note = "frame write finished without a cancel"
          except CancelledError:
            cancelled = true
          except CatchableError as e:
            # The frame failed on its own before the cancel landed; keep the
            # reason so a failure can be told apart from a lost cancel.
            note = "frame failed on its own: " & e.msg
        # Drain the pipe so the write end is empty again before it is closed.
        var buf = newString(65536)
        while posix.read(fds[0], addr buf[0], buf.len) > 0:
          discard
      finally:
        discard dup2(saved, STDOUT_FILENO)
        discard close(saved)
        discard close(fds[0])
        discard close(fds[1])
      (cancelled: cancelled, style: terminal.shownCursorStyle, note: note)

    test "a cancel during a frame write is not swallowed":
      let terminal = knownScreenTerminal(10, 3)
      # A frame larger than the pipe buffer the helper asks for (styled cells in
      # every position, ~6.4 KiB against its 4 KiB), so the write parks on EAGAIN
      # and the cancel lands in the middle of it. The margin is what makes the
      # cancel reachable at all, and it is only ~1.6x, so pin it: a frame that
      # shrank below the buffer would be written in full and the test would
      # report a lost cancel instead of the real cause.
      var frame = newBuffer(100, 60)
      for y in 0 ..< 60:
        for x in 0 ..< 100:
          frame[x, y] = cell($((x + y) mod 10), style(Color.Red, modifiers = {Bold}))
      check buildFullRenderOutput(frame).len > 4096

      let (cancelled, style, note) = waitFor cancelDuringFrameDraw(terminal, frame)

      check note == ""
      check cancelled
      # The tracked cursor style is unchanged.
      check style == CursorStyle.Default
      # The cancel counts as a partial write: the first write after it carries
      # its resets, and the screen is unknown. A frame of the screen's own size
      # proves the unknown part — the size difference of the cancelled frame
      # would force a full render on its own.
      var small = newBuffer(10, 3)
      small[1, 1] = cell("z")
      let (expected, _) = buildOutputWithCursor(
        newBuffer(10, 3),
        small,
        0,
        0,
        true,
        CursorStyle.Default,
        lastCursorStyle = style,
        force = true,
      )
      let output = captureStdout(
        proc() =
          waitFor terminal.drawWithCursorAsync(small, 0, 0, true, CursorStyle.Default)
      )
      check (AbortPartialSeq & Osc8Reset & "\e[0m") in output
      check output.endsWith(wrapWithSyncOutput(expected))
  else:
    test "a cancel during a frame write is not swallowed":
      skip()

  test "a frame that waited for the lock is planned after the writer ahead of it":
    let terminal = knownScreenTerminal(10, 3)
    var frame = newBuffer(10, 3)
    frame[3, 1] = cell("y")

    # Hold the lock so the frame below parks on it, then leave behind what a
    # write that stopped partway leaves: the screen unknown and its reset
    # pending. The frame is planned only once the lock is handed over, so it
    # is a full render behind that reset, not a diff against the screen as it
    # was when the frame was called. The lock and the planning under it are
    # shared by both async backends, so this runs on both.
    doAssert tryAcquireStdoutLockImmediate()
    let parked = terminal.drawAsync(frame)
    # What a wrapped frame that stopped partway leaves behind: the abort and
    # the resets of what it had opened.
    setPendingReset({srAbort, srOsc8, srSgr, srSyncEnd})
    terminal.invalidate()
    try:
      let output = captureStdout(
        proc() =
          releaseStdoutLock()
          waitFor parked
      )
      check output == frameReset & wrapWithSyncOutput(buildFullRenderOutput(frame))
      check not resetPending()
    finally:
      # The lock must not stay held for the rest of the suite: the frame
      # releases it on its own way out, so this only matters when the body
      # above never ran or never got that far.
      releaseStdoutLock()

suite "AsyncTerminal POSIX Platform Support":
  test "Terminal size detection works on POSIX systems":
    let size = getTerminalSizeAsync()

    # Should work on POSIX platforms (Linux, macOS, etc.)
    # In CI environments, this might be fallback size
    check size.width > 0
    check size.height > 0
    check size.width >= 10 # Reasonable minimum
    check size.height >= 5

    # Common fallback values
    if size.width == 80 and size.height == 24:
      # Likely using fallback values, which is acceptable
      discard
    else:
      # Using actual terminal dimensions
      check size.width >= 20
      check size.height >= 5

  test "Raw mode state tracking on POSIX":
    let terminal = createTestTerminal()

    # Test initial state
    check not terminal.isRawMode()

  test "Alternate screen state tracking on POSIX":
    let terminal = createTestTerminal()

    # Test initial state
    check not terminal.isAlternateScreen()

suite "AsyncTerminal Differential Rendering":
  test "Terminal tracks last buffer for diffs":
    let terminal = createTestTerminal()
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
    let terminal = createTestTerminal()
    let buffer1 = newBuffer(10, 5)
    let buffer2 = newBuffer(15, 8) # Different size

    # Terminal should detect buffer size changes
    terminal.lastBuffer = buffer1
    check terminal.lastBuffer.area == buffer1.area

    terminal.lastBuffer = buffer2
    check terminal.lastBuffer.area != buffer1.area
    check terminal.lastBuffer.area == buffer2.area

  test "Terminal render with same-size buffers":
    let terminal = createTestTerminal()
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

suite "AsyncTerminal Integration Tests":
  test "Terminal with styled content":
    let terminal = createTestTerminal()
    var buffer = newBuffer(terminal.size.width, terminal.size.height)

    # Add styled content
    let styledCell = cell("X", style(Color.Red, Color.Blue, {Bold, Italic}))
    buffer[5, 5] = styledCell

    # Should handle styled cells
    check buffer[5, 5].style.fg.indexed == Color.Red
    check buffer[5, 5].style.bg.indexed == Color.Blue
    check Bold in buffer[5, 5].style.modifiers

  test "Terminal with unicode content":
    let terminal = createTestTerminal()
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
    let terminal = createTestTerminal()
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

suite "Async Adopt Rendering":
  test "drawWithCursorAdoptAsync swaps AsyncBuffer when areas match":
    let terminal = createTestTerminal()
    terminal.lastBuffer = newBuffer(10, 5)
    terminal.lastBuffer[0, 0] = cell("OLD")

    let asyncBuffer = newAsyncBuffer(10, 5)
    asyncBuffer.withBuffer:
      buffer[0, 0] = cell("NEW")

    waitFor terminal.drawWithCursorAdoptAsync(
      asyncBuffer, 0, 0, false, CursorStyle.Default, force = true
    )

    check terminal.lastBuffer[0, 0].symbol == "NEW"
    asyncBuffer.withBuffer:
      check buffer[0, 0].symbol == "OLD"

  test "drawWithCursorAdoptAsync copies AsyncBuffer when areas differ":
    let terminal = createTestTerminal()
    terminal.lastBuffer = newBuffer(5, 5)
    terminal.lastBuffer[0, 0] = cell("OLD")

    let asyncBuffer = newAsyncBuffer(10, 5)
    asyncBuffer.withBuffer:
      buffer[0, 0] = cell("NEW")

    waitFor terminal.drawWithCursorAdoptAsync(
      asyncBuffer, 0, 0, false, CursorStyle.Default, force = true
    )

    check terminal.lastBuffer[0, 0].symbol == "NEW"
    asyncBuffer.withBuffer:
      check buffer[0, 0].symbol == "NEW"
      check buffer.area == terminal.lastBuffer.area

  test "drawWithCursorAdoptAsync recycles AsyncBuffer across frames":
    let terminal = createTestTerminal()
    let asyncBuffer = newAsyncBuffer(10, 5)

    for i in 0 ..< 3:
      asyncBuffer.withBuffer:
        buffer.clear()
        buffer[0, 0] = cell($i)
      waitFor terminal.drawWithCursorAdoptAsync(
        asyncBuffer, 0, 0, false, CursorStyle.Default, force = true
      )
      check terminal.lastBuffer[0, 0].symbol == $i

  test "drawWithCursorAdoptAsync keeps lastBuffer in sync with rendered diffs":
    # Regression for the commit-before-await reorder: `lastBuffer` is adopted from
    # the grid that produced the bytes (no await sits between reading the live
    # grid and the swap), so after every frame it must equal what was rendered and
    # the next frame's diff baseline stays correct. Uses force = false to exercise
    # the differential (swap) path, not a full redraw.
    let terminal = createTestTerminal()
    terminal.lastBuffer = newBuffer(10, 5) # match the AsyncBuffer area (swap path)
    let asyncBuffer = newAsyncBuffer(10, 5)

    for i in 0 ..< 4:
      asyncBuffer.withBuffer:
        buffer.clear()
        buffer[i, 0] = cell($i)
      waitFor terminal.drawWithCursorAdoptAsync(
        asyncBuffer, 0, 0, false, CursorStyle.Default, force = false
      )
      check terminal.lastBuffer[i, 0].symbol == $i
      if i > 0:
        # The previous frame's cell must be gone from the adopted baseline.
        check terminal.lastBuffer[i - 1, 0].symbol != $(i - 1)

  test "drawWithCursorAdoptAsync rolls back lastBuffer when the write sends nothing":
    # On the steady-state swap path, `lastBuffer` is adopted before the write, so
    # a task that mutates the grid during a flow-controlled write cannot corrupt
    # it. If the frame does not go out in full, the swap is rolled back and the
    # caller keeps the grid it rendered.
    let terminal = createTestTerminal()
    terminal.lastBuffer = newBuffer(10, 5)
    terminal.lastBuffer[0, 0] = cell("OLD")

    let asyncBuffer = newAsyncBuffer(10, 5)
    asyncBuffer.withBuffer:
      buffer[0, 0] = cell("NEW")

    # Redirect stdout (fd 1) to a read-only fd so the underlying posix.write
    # fails with EBADF and the frame is never sent. Save and restore the
    # original fd so only this test is affected.
    let savedStdout = posix.dup(STDOUT_FILENO)
    let roFd = posix.open("/dev/null", O_RDONLY)
    require savedStdout >= 0
    require roFd >= 0

    try:
      discard posix.dup2(roFd, STDOUT_FILENO)
      waitFor terminal.drawWithCursorAdoptAsync(
        asyncBuffer, 0, 0, false, CursorStyle.Default, force = true
      )
    finally:
      discard posix.dup2(savedStdout, STDOUT_FILENO)
      discard posix.close(savedStdout)
      discard posix.close(roFd)

    # lastBuffer must be rolled back to the pre-write state.
    check terminal.lastBuffer[0, 0].symbol == "OLD"
    # The cursor style was never applied either.
    check terminal.shownCursorStyle == CursorStyle.Default
    # The AsyncBuffer still owns the freshly rendered grid.
    asyncBuffer.withBuffer:
      check buffer[0, 0].symbol == "NEW"

    # Nothing was emitted, so only the forced invalidation makes the next frame
    # a full render, and no reset is owed.
    var expected: string
    asyncBuffer.withBuffer:
      expected = buildOutputWithCursor(
        terminal.lastBuffer,
        buffer,
        0,
        0,
        false,
        lastCursorStyle = CursorStyle.Default,
        force = true,
      ).output
    let output = captureStdout(
      proc() =
        waitFor terminal.drawWithCursorAdoptAsync(
          asyncBuffer, 0, 0, false, CursorStyle.Default
        )
    )
    check output == wrapWithSyncOutput(expected)

  # `F_SETPIPE_SZ` is a Linux extension, so the pipe can only be shrunk here.
  when defined(linux):
    var F_SETPIPE_SZ {.importc: "F_SETPIPE_SZ", header: "<fcntl.h>".}: cint

    proc mutateDuringAdoptDraw(
        terminal: AsyncTerminal, asyncBuffer: async_buffer.AsyncBuffer
    ): Future[string] {.async.} =
      ## Draw `asyncBuffer` into a small pipe, put "late" in cell (0, 0) while
      ## the write is parked, then drain the pipe. Returns "" on success, else
      ## why the write could not be parked.
      var fds: array[2, cint]
      if pipe(fds) != 0:
        return "pipe failed"
      # The caller pins the frame to be larger than this, so the write parks.
      if fcntl(fds[1], F_SETPIPE_SZ, 4096) < 0:
        let why = osErrorMsg(osLastError()) # before any other call touches errno
        discard close(fds[0])
        discard close(fds[1])
        return "cannot shrink the pipe buffer: " & why
      for fd in fds:
        discard fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) or O_NONBLOCK)
      stdout.flushFile()
      let saved = dup(STDOUT_FILENO)
      if saved < 0:
        discard close(fds[0])
        discard close(fds[1])
        return "dup failed"

      var note = ""
      try:
        discard dup2(fds[1], STDOUT_FILENO)
        let fut = terminal.drawWithCursorAdoptAsync(
          asyncBuffer, 0, 0, false, CursorStyle.Default
        )
        # The frame is larger than the pipe, so readable bytes mean a parked write.
        var started = false
        for _ in 0 ..< 500: # up to ~5 s
          var pfd: Tpollfd
          pfd.fd = fds[0]
          pfd.events = POLLIN
          pfd.revents = 0
          if posix.poll(addr pfd, 1, 0) > 0:
            started = true
            break
          await sleepMs(10)
        if not started:
          note = "frame write did not start within the wait bound"
        elif fut.finished:
          note = "frame write finished without parking"
        else:
          asyncBuffer.withBuffer:
            buffer[0, 0] = cell("late")
        var buf = newString(65536)
        while not fut.finished:
          while posix.read(fds[0], addr buf[0], buf.len) > 0:
            discard
          await sleepMs(1)
        await fut
      finally:
        discard dup2(saved, STDOUT_FILENO)
        discard close(saved)
        discard close(fds[0])
        discard close(fds[1])
      note

    test "drawWithCursorAdoptAsync adopts a resized grid as it was planned":
      # A resized frame is copied before the write, so a mutation during the
      # write does not reach `lastBuffer`.
      let terminal = knownScreenTerminal(10, 3)
      let asyncBuffer = newAsyncBuffer(100, 60)
      asyncBuffer.withBuffer:
        for y in 0 ..< 60:
          for x in 0 ..< 100:
            buffer[x, y] = cell($((x + y) mod 10), style(Color.Red, modifiers = {Bold}))
        buffer[0, 0] = cell("new")
        check buildFullRenderOutput(buffer).len > 4096

      check (waitFor mutateDuringAdoptDraw(terminal, asyncBuffer)) == ""
      check terminal.lastBuffer.area == rect(0, 0, 100, 60)
      check terminal.lastBuffer[0, 0].symbol == "new"

      # The next frame is a diff that sends the mutation.
      var expected: string
      asyncBuffer.withBuffer:
        expected = buildOutputWithCursor(
          terminal.lastBuffer,
          buffer,
          0,
          0,
          false,
          lastCursorStyle = CursorStyle.Default,
        ).output
      let output = captureStdout(
        proc() =
          waitFor terminal.drawWithCursorAdoptAsync(
            asyncBuffer, 0, 0, false, CursorStyle.Default
          )
      )
      check "late" in output
      check output == wrapWithSyncOutput(expected)
  else:
    test "drawWithCursorAdoptAsync adopts a resized grid as it was planned":
      skip()

suite "Blocking Adopt Rendering":
  teardown:
    stdoutWriteLocked = false

  test "drawWithCursorAdopt writes the frame and adopts it":
    let terminal = createTestTerminal()
    terminal.lastBuffer = newBuffer(10, 5)
    terminal.lastBuffer[0, 0] = cell("OLD")
    let asyncBuffer = newAsyncBuffer(10, 5)
    asyncBuffer.withBuffer:
      buffer[0, 0] = cell("NEW")

    var drawn = false
    let output = captureStdout(
      proc() =
        drawn =
          terminal.drawWithCursorAdopt(asyncBuffer, 0, 0, true, CursorStyle.BlinkingBar)
    )
    check drawn
    check terminal.shownCursorStyle == CursorStyle.BlinkingBar
    check "NEW" in output
    check terminal.lastBuffer[0, 0].symbol == "NEW"
    check not stdoutWriteLocked

  test "drawWithCursorAdopt writes nothing while the stdout lock is held":
    let terminal = createTestTerminal()
    terminal.lastBuffer = newBuffer(10, 5)
    terminal.lastBuffer[0, 0] = cell("OLD")
    let asyncBuffer = newAsyncBuffer(10, 5)
    asyncBuffer.withBuffer:
      buffer[0, 0] = cell("NEW")

    check tryAcquireStdoutLockImmediate()
    var drawn = true
    let output = captureStdout(
      proc() =
        drawn =
          terminal.drawWithCursorAdopt(asyncBuffer, 0, 0, true, CursorStyle.BlinkingBar)
    )
    check not drawn
    check terminal.shownCursorStyle == CursorStyle.Default
    check output == ""
    check stdoutWriteLocked
    check terminal.lastBuffer[0, 0].symbol == "OLD"
    asyncBuffer.withBuffer:
      check buffer[0, 0].symbol == "NEW"

suite "AsyncTerminal Performance Considerations":
  test "Large buffer handling":
    let terminal = createTestTerminal()
    let hugeBuffer = newBuffer(200, 100) # Large buffer

    # Terminal should handle large buffers in lastBuffer
    terminal.lastBuffer = hugeBuffer
    check terminal.lastBuffer.area.width == 200
    check terminal.lastBuffer.area.height == 100
    check terminal.lastBuffer.area.area() == 20000

  test "Repeated rendering with minimal changes":
    let terminal = createTestTerminal()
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

suite "AsyncTerminal Boundary Conditions":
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

suite "AsyncTerminal Common Module Integration":
  test "Terminal uses common ANSI sequences":
    # Test that common sequences are accessible
    check AlternateScreenEnter == "\e[?1049h"
    check AlternateScreenExit == "\e[?1049l"
    check HideCursorSeq == "\e[?25l"
    check ShowCursorSeq == "\e[?25h"

  test "Terminal size detection integration":
    let (width, height, success) = getTerminalSizeFromSystem()
    let asyncSize = getTerminalSizeAsync()

    # Both should return reasonable values
    check asyncSize.width > 0
    check asyncSize.height > 0

    if success:
      # If system detection works, both should agree
      check asyncSize.width == width
      check asyncSize.height == height
    else:
      # Fallback should be used
      check asyncSize.width >= 10
      check asyncSize.height >= 5

  test "Mouse mode integration":
    let enableSeq = enableMouseMode(MouseSGR)
    let disableSeq = disableMouseMode(MouseSGR)

    check enableSeq.len > 0
    check disableSeq.len > 0
    check enableSeq != disableSeq

  test "Render batch integration":
    var buffer1 = newBuffer(5, 3)
    var buffer2 = newBuffer(5, 3)

    buffer2[1, 1] = cell("T", defaultStyle())
    buffer2[2, 2] = cell("E", defaultStyle())

    let output = buildDifferentialOutput(buffer1, buffer2)
    check output.len > 0
    check output.find("T") >= 0
    check output.find("E") >= 0

suite "AsyncTerminal Cursor Control":
  test "Cursor movement sequences are valid":
    # Test that cursor movement sequences are properly formatted
    let upSeq = makeCursorMoveSeq(CursorUpSeq, 3)
    let downSeq = makeCursorMoveSeq(CursorDownSeq, 5)
    let leftSeq = makeCursorMoveSeq(CursorLeftSeq, 2)
    let rightSeq = makeCursorMoveSeq(CursorRightSeq, 4)

    check upSeq.contains("3")
    check downSeq.contains("5")
    check leftSeq.contains("2")
    check rightSeq.contains("4")

    # Single step uses shorter sequence
    let singleUp = makeCursorMoveSeq(CursorUpSeq, 1)
    check singleUp == CursorUpSeq

  test "Save and restore cursor sequences":
    check SaveCursorSeq == "\e[s"
    check RestoreCursorSeq == "\e[u"

  test "Cursor style sequences are valid":
    check getCursorStyleSeq(CursorStyle.Default) == CursorStyleDefault
    check getCursorStyleSeq(CursorStyle.BlinkingBlock) == CursorStyleBlinkingBlock
    check getCursorStyleSeq(CursorStyle.SteadyBlock) == CursorStyleSteadyBlock
    check getCursorStyleSeq(CursorStyle.BlinkingUnderline) ==
      CursorStyleBlinkingUnderline
    check getCursorStyleSeq(CursorStyle.SteadyUnderline) == CursorStyleSteadyUnderline
    check getCursorStyleSeq(CursorStyle.BlinkingBar) == CursorStyleBlinkingBar
    check getCursorStyleSeq(CursorStyle.SteadyBar) == CursorStyleSteadyBar

suite "AsyncTerminal Line Clearing":
  test "Clear line sequences are valid":
    check ClearLineSeq == "\e[2K"
    check ClearToEndOfLineSeq == "\e[0K"
    check ClearToStartOfLineSeq == "\e[1K"

  test "Clear sequences are different":
    check ClearLineSeq != ClearToEndOfLineSeq
    check ClearLineSeq != ClearToStartOfLineSeq
    check ClearToEndOfLineSeq != ClearToStartOfLineSeq

suite "AsyncTerminal Setup Variants":
  test "setupWithHiddenCursorAsync exists":
    # Test that the proc exists and has correct signature
    let terminal = createTestTerminal()
    # We can't actually call it without a real terminal, but we can verify it compiles
    when compiles(terminal.setupWithHiddenCursorAsync()):
      check true
    else:
      check false

when defined(posix):
  proc stdFlags(): array[2, cint] =
    [fcntl(STDIN_FILENO, F_GETFL), fcntl(STDOUT_FILENO, F_GETFL)]

  proc raisesIOError(fut: Future[void]): bool =
    try:
      waitFor fut
    except IOError:
      result = true

  suite "AsyncTerminal non-blocking stdout":
    test "the terminal lifecycle leaves the stdin and stdout flags alone":
      var output: string
      let ran = withRawPty(
        20,
        10,
        output,
        proc(master: cint) =
          let before = stdFlags()
          check (before[1] and O_NONBLOCK) == 0
          let terminal = newAsyncTerminal()
          waitFor terminal.setupAsync()
          check stdFlags() == before
          check streamFd() != STDOUT_FILENO
          check (fcntl(streamFd(), F_GETFL) and O_NONBLOCK) != 0
          check (fcntl(streamFd(), F_GETFD) and FD_CLOEXEC) != 0
          waitFor terminal.suspendAsync()
          check stdFlags() == before
          waitFor terminal.resumeAsync()
          check stdFlags() == before
          waitFor terminal.cleanupAsync()
          check stdFlags() == before
        ,
      )
      if not ran:
        skip()

    test "a write to a stalled tty keeps the event loop running":
      var output: string
      let ran = withRawPty(
        20,
        10,
        output,
        proc(master: cint) =
          let before = stdFlags()
          stallPty()
          armWatchdog("a write to a stalled tty", 20000)
          let write = writeStdoutAsync("hello")
          var ticks = 0
          while not write.finished and ticks < 5:
            waitFor sleepMs(10)
            inc ticks
          check ticks == 5
          check stdFlags() == before
          check waitFor(write) == 0
          # The blocking writes give up as well.
          newAsyncTerminal().enableMouse()
          disarmWatchdog(),
      )
      if not ran:
        skip()

    test "suspendAsync waits past the give-up budget for the tty to drain":
      var output: string
      let ran = withRawPty(
        20,
        10,
        output,
        proc(master: cint) =
          let terminal = newAsyncTerminal()
          waitFor terminal.enableAlternateScreenAsync()
          waitFor terminal.enableMouseAsync()
          stallPty()
          armWatchdog("suspendAsync on a stalled tty", 30000)
          let suspend = terminal.suspendAsync()
          waitFor sleepMs(3500)
          check not suspend.finished
          check not terminal.isSuspended
          drainPty(master, output)
          output = ""
          waitFor suspend
          disarmWatchdog()
          check terminal.isSuspended
          check not terminal.mouseEnabled
          check not terminal.alternateScreen
        ,
      )
      if not ran:
        skip()
      else:
        check disableMouseMode(MouseSGR) in output
        check output.endsWith(AlternateScreenExit)

    test "a cleanup ends a suspend that waits":
      var output: string
      let ran = withRawPty(
        20,
        10,
        output,
        proc(master: cint) =
          let terminal = newAsyncTerminal()
          waitFor terminal.enableMouseAsync()
          stallPty()
          armWatchdog("a cleanup during a stalled suspend", 30000)
          let suspend = terminal.suspendAsync()
          waitFor sleepMs(10)
          waitFor terminal.cleanupAsync()
          # Without a drain, so the mouse is still on.
          let raised = suspend.raisesIOError
          disarmWatchdog()
          drainPty(master, output)
          check raised
          check not terminal.isSuspended
          waitFor terminal.cleanupAsync()
          check not terminal.mouseEnabled
        ,
      )
      if not ran:
        skip()

    test "a resume that waits sets no mode after a cleanup":
      var output: string
      let ran = withRawPty(
        20,
        10,
        output,
        proc(master: cint) =
          let terminal = newAsyncTerminal()
          waitFor terminal.enableMouseAsync()
          waitFor terminal.enableFocusEventsAsync()
          waitFor terminal.suspendAsync()
          stallPty()
          armWatchdog("a cleanup during a stalled resume", 30000)
          let resume = terminal.resumeAsync()
          waitFor sleepMs(10)
          waitFor terminal.cleanupAsync()
          drainPty(master, output)
          output = ""
          waitFor resume
          disarmWatchdog()
          check not terminal.isSuspended
          check not terminal.focusEventsEnabled
        ,
      )
      if not ran:
        skip()
      else:
        check FocusEventsEnable notin output
        check HideCursorSeq notin output

    test "cleanupAsync on a stalled tty waits one budget, not one per step":
      var output: string
      let ran = withRawPty(
        20,
        10,
        output,
        proc(master: cint) =
          let terminal = newAsyncTerminal()
          waitFor terminal.enableAlternateScreenAsync()
          waitFor terminal.enableMouseAsync()
          waitFor terminal.enableBracketedPasteAsync()
          waitFor terminal.enableFocusEventsAsync()
          stallPty()
          armWatchdog("cleanupAsync on a stalled tty", 60000)
          var start = epochTime()
          check waitFor(writeStdoutAsync("x")) == 0
          let budget = epochTime() - start
          start = epochTime()
          waitFor terminal.cleanupAsync()
          let elapsed = epochTime() - start
          disarmWatchdog()
          # One step per budget would take five of them.
          check elapsed < budget * 3
          check terminal.mouseEnabled
          check terminal.alternateScreen
        ,
      )
      if not ran:
        skip()

    test "a cleanup turns off a mode whose enable just went out":
      for resuming in [false, true]:
        checkpoint "resuming: " & $resuming
        var output: string
        let ran = withRawPty(
          20,
          10,
          output,
          proc(master: cint) =
            let terminal = newAsyncTerminal()
            if resuming:
              waitFor terminal.enableAlternateScreenAsync()
              waitFor terminal.suspendAsync()
            stallPty()
            armWatchdog("a cleanup behind a stalled enable", 30000)
            let enable =
              if resuming:
                terminal.resumeAsync()
              else:
                terminal.enableAlternateScreenAsync()
            waitFor sleepMs(10)
            let cleanup = terminal.cleanupAsync()
            drainPty(master, output)
            output = ""
            waitFor cleanup
            if resuming:
              waitFor enable
            else:
              expect IOError:
                waitFor enable
            disarmWatchdog()
            check not terminal.alternateScreen
          ,
        )
        if not ran:
          skip()
        else:
          check AlternateScreenEnter in output
          check output.rfind(AlternateScreenExit) > output.rfind(AlternateScreenEnter)

    test "an enable that waits goes out before a suspend and comes back after it":
      for delay in [10, 3500]:
        checkpoint "delay: " & $delay
        var output: string
        let ran = withRawPty(
          20,
          10,
          output,
          proc(master: cint) =
            let terminal = newAsyncTerminal()
            waitFor terminal.enableMouseAsync()
            stallPty()
            armWatchdog("a suspend behind a stalled enable", 30000)
            let enable = terminal.enableFocusEventsAsync()
            waitFor sleepMs(10)
            let suspend = terminal.suspendAsync()
            waitFor sleepMs(delay)
            drainPty(master, output)
            output = ""
            waitFor suspend
            waitFor enable
            disarmWatchdog()
            check terminal.isSuspended
            check not terminal.focusEventsEnabled
            drainPty(master, output)
            check FocusEventsEnable in output
            waitFor terminal.resumeAsync()
            check terminal.focusEventsEnabled
          ,
        )
        if not ran:
          skip()

    test "a resume that waits sets no mode after a blocking cleanup":
      var output: string
      let ran = withRawPty(
        20,
        10,
        output,
        proc(master: cint) =
          let terminal = newAsyncTerminal()
          waitFor terminal.enableMouseAsync()
          waitFor terminal.enableFocusEventsAsync()
          waitFor terminal.suspendAsync()
          stallPty()
          armWatchdog("a blocking cleanup during a stalled resume", 30000)
          let resume = terminal.resumeAsync()
          waitFor sleepMs(10)
          terminal.cleanup()
          drainPty(master, output)
          output = ""
          waitFor resume
          disarmWatchdog()
          check not terminal.isSuspended
          check not terminal.focusEventsEnabled
        ,
      )
      if not ran:
        skip()
      else:
        check FocusEventsEnable notin output
        check HideCursorSeq notin output

    test "a cleanup ends a resume that waits for the alternate screen":
      var output: string
      let ran = withRawPty(
        20,
        10,
        output,
        proc(master: cint) =
          let terminal = newAsyncTerminal()
          waitFor terminal.enableAlternateScreenAsync()
          waitFor terminal.suspendAsync()
          stallPty()
          armWatchdog("a cleanup during a stalled resume", 30000)
          let resume = terminal.resumeAsync()
          waitFor sleepMs(10)
          waitFor terminal.cleanupAsync()
          # Without raising.
          waitFor resume
          disarmWatchdog()
          check not terminal.isSuspended
          check not terminal.alternateScreen
        ,
      )
      if not ran:
        skip()

    test "a cleanup does not leave an alternate screen that a resume never entered":
      for kind in ["cleanupAsync", "cleanup", "emergencyRestore"]:
        checkpoint kind
        var output: string
        let ran = withRawPty(
          20,
          10,
          output,
          proc(master: cint) =
            let terminal = newAsyncTerminal()
            waitFor terminal.enableAlternateScreenAsync()
            waitFor terminal.suspendAsync()
            drainPty(master, output)
            stallPty()
            armWatchdog("a cleanup after a resume that sent nothing", 30000)
            let resume = terminal.resumeAsync()
            waitFor sleepMs(10)
            if kind == "emergencyRestore":
              terminal.emergencyRestore()
            elif kind == "cleanup":
              terminal.cleanup()
            else:
              waitFor terminal.cleanupAsync()
            waitFor resume
            drainPty(master, output)
            output = ""
            # Now that the terminal drains, a mode still in doubt is sent.
            waitFor terminal.cleanupAsync()
            disarmWatchdog(),
        )
        if not ran:
          skip()
        else:
          check ShowCursorSeq in output
          check AlternateScreenExit notin output

    test "a suspend raises when a cleanup left the cursor hidden":
      for kind in ["cleanupAsync", "cleanup", "emergencyRestore"]:
        checkpoint kind
        var output: string
        let ran = withRawPty(
          20,
          10,
          output,
          proc(master: cint) =
            let terminal = newAsyncTerminal()
            stallPty()
            armWatchdog("a suspend with the cursor left hidden", 30000)
            let suspend = terminal.suspendAsync()
            waitFor sleepMs(10)
            if kind == "emergencyRestore":
              terminal.emergencyRestore()
            elif kind == "cleanup":
              terminal.cleanup()
            else:
              waitFor terminal.cleanupAsync()
            let raised = suspend.raisesIOError
            drainPty(master, output)
            check raised
            check not terminal.isSuspended
            # A cleanup that showed the cursor is no reason to raise.
            check terminal.takeTurn()
            let second = terminal.suspendAsync()
            waitFor terminal.cleanupAsync()
            terminal.endTurn()
            waitFor second
            disarmWatchdog()
            check terminal.isSuspended
          ,
        )
        if not ran:
          skip()

    test "a setup that waits stops after a cleanup":
      var output: string
      let ran = withRawPty(
        20,
        10,
        output,
        proc(master: cint) =
          let terminal = newAsyncTerminal()
          # Already on, so the setup waits at its clear.
          waitFor terminal.enableAlternateScreenAsync()
          stallPty()
          armWatchdog("a cleanup during a stalled setup", 30000)
          let setup = terminal.setupWithMouseAsync()
          waitFor sleepMs(10)
          waitFor terminal.cleanupAsync()
          drainPty(master, output)
          output = ""
          expect IOError:
            waitFor setup
          disarmWatchdog()
          check not terminal.mouseEnabled
        ,
      )
      if not ran:
        skip()
      else:
        check ClearScreenSeq notin output
        check enableMouseMode(MouseSGR) notin output

    test "the last of two overlapping mode switches wins":
      for blocking in [false, true]:
        for on in [false, true]:
          for delay in [10, 3500]:
            checkpoint "blocking: " & $blocking & ", on: " & $on & ", delay: " & $delay
            var output: string
            let ran = withRawPty(
              20,
              10,
              output,
              proc(master: cint) =
                let terminal = newAsyncTerminal()
                if on:
                  waitFor terminal.enableBracketedPasteAsync()
                stallPty()
                armWatchdog("overlapping mode switches", 30000)
                let first =
                  if on:
                    terminal.disableBracketedPasteAsync()
                  else:
                    terminal.enableBracketedPasteAsync()
                waitFor sleepMs(delay)
                if blocking:
                  if on:
                    terminal.enableBracketedPaste()
                  else:
                    terminal.disableBracketedPaste()
                let last =
                  if blocking:
                    first
                  elif on:
                    terminal.enableBracketedPasteAsync()
                  else:
                    terminal.disableBracketedPasteAsync()
                drainPty(master, output)
                output = ""
                waitFor first
                waitFor last
                disarmWatchdog()
                check terminal.bracketedPasteEnabled == on
              ,
            )
            if not ran:
              skip()
            elif on:
              check output.rfind(BracketedPasteEnable) >=
                output.rfind(BracketedPasteDisable)
            else:
              check output.rfind(BracketedPasteDisable) >=
                output.rfind(BracketedPasteEnable)

    test "a setup leaves the alternate screen after a blocking cleanup":
      var output: string
      let ran = withRawPty(
        20,
        10,
        output,
        proc(master: cint) =
          let terminal = newAsyncTerminal()
          stallPty()
          armWatchdog("a blocking cleanup during a stalled setup", 30000)
          let setup = terminal.setupAsync()
          waitFor sleepMs(10)
          terminal.cleanup()
          drainPty(master, output)
          output = ""
          expect IOError:
            waitFor setup
          disarmWatchdog()
          check not terminal.alternateScreen
        ,
      )
      if not ran:
        skip()
      else:
        check output.rfind(AlternateScreenExit) >= output.rfind(AlternateScreenEnter)

    test "a setup whose clear waits raises after a cleanup":
      var output: string
      let ran = withRawPty(
        20,
        10,
        output,
        proc(master: cint) =
          let terminal = newAsyncTerminal()
          waitFor terminal.enableAlternateScreenAsync()
          stallPty()
          armWatchdog("a cleanup during a stalled clear", 30000)
          let setup = terminal.setupAsync()
          waitFor sleepMs(10)
          let cleanup = terminal.cleanupAsync()
          drainPty(master, output)
          expect IOError:
            waitFor setup
          waitFor cleanup
          disarmWatchdog()
          check not terminal.alternateScreen
        ,
      )
      if not ran:
        skip()

    test "a suspend during a stalled resume runs after it":
      var output: string
      let ran = withRawPty(
        20,
        10,
        output,
        proc(master: cint) =
          let terminal = newAsyncTerminal()
          waitFor terminal.enableMouseAsync()
          waitFor terminal.suspendAsync()
          stallPty()
          armWatchdog("a suspend during a stalled resume", 30000)
          let resume = terminal.resumeAsync()
          waitFor sleepMs(10)
          let suspend = terminal.suspendAsync()
          waitFor sleepMs(10)
          check not suspend.finished
          drainPty(master, output)
          waitFor resume
          waitFor suspend
          check terminal.isSuspended
          check terminal.isLent
          check not terminal.mouseEnabled
          # The second suspend saved the restored modes.
          waitFor terminal.resumeAsync()
          disarmWatchdog()
          check terminal.mouseEnabled
          check not terminal.isLent
        ,
      )
      if not ran:
        skip()

    test "overlapping suspends keep the saved modes":
      var output: string
      let ran = withRawPty(
        20,
        10,
        output,
        proc(master: cint) =
          let terminal = newAsyncTerminal()
          waitFor terminal.enableMouseAsync()
          stallPty()
          armWatchdog("overlapping suspends", 30000)
          let first = terminal.suspendAsync()
          let second = terminal.suspendAsync()
          waitFor sleepMs(10)
          drainPty(master, output)
          waitFor first
          waitFor second
          check not terminal.mouseEnabled
          waitFor terminal.resumeAsync()
          disarmWatchdog()
          check terminal.mouseEnabled
        ,
      )
      if not ran:
        skip()

    test "a resume leaves off a mode whose disable waited for the suspend":
      var output: string
      let ran = withRawPty(
        20,
        10,
        output,
        proc(master: cint) =
          let terminal = newAsyncTerminal()
          waitFor terminal.enableMouseAsync()
          waitFor terminal.enableFocusEventsAsync()
          stallPty()
          armWatchdog("a suspend behind a stalled disable", 30000)
          let disable = terminal.disableMouseAsync()
          waitFor sleepMs(10)
          let suspend = terminal.suspendAsync()
          waitFor sleepMs(10)
          drainPty(master, output)
          waitFor disable
          waitFor suspend
          waitFor terminal.resumeAsync()
          disarmWatchdog()
          check not terminal.mouseEnabled
          check terminal.focusEventsEnabled
        ,
      )
      if not ran:
        skip()

    test "a mode enabled after a cleanup is on after the resume":
      var output: string
      let ran = withRawPty(
        20,
        10,
        output,
        proc(master: cint) =
          let terminal = newAsyncTerminal()
          waitFor terminal.enableFocusEventsAsync()
          stallPty()
          armWatchdog("an enable after a cleanup", 30000)
          let suspend = terminal.suspendAsync()
          waitFor sleepMs(10)
          # Room for the cleanup, so the suspend succeeds.
          drainPty(master, output)
          terminal.cleanup()
          let enable = terminal.enableMouseAsync()
          waitFor suspend
          drainPty(master, output)
          waitFor enable
          check not terminal.mouseEnabled
          waitFor terminal.resumeAsync()
          disarmWatchdog()
          check terminal.mouseEnabled
          check not terminal.focusEventsEnabled
        ,
      )
      if not ran:
        skip()

    test "a cleanup while suspended leaves the other program's terminal alone":
      for blocking in [false, true]:
        checkpoint "blocking: " & $blocking
        var output, switched, resumed: string
        let ran = withRawPty(
          20,
          10,
          output,
          proc(master: cint) =
            let terminal = newAsyncTerminal()
            waitFor terminal.enableAlternateScreenAsync()
            waitFor terminal.enableFocusEventsAsync()
            waitFor terminal.suspendAsync()
            terminal.cleanup()
            drainPty(master, output)
            check terminal.isSuspended
            if blocking:
              terminal.enableMouse()
            else:
              waitFor terminal.enableMouseAsync()
            waitFor terminal.suspendAsync()
            drainPty(master, switched)
            check terminal.isSuspended
            check not terminal.mouseEnabled
            waitFor terminal.resumeAsync()
            drainPty(master, resumed)
            check not terminal.isSuspended
            check terminal.mouseEnabled
          ,
        )
        if not ran:
          skip()
        else:
          check switched == ""
          check enableMouseMode(MouseSGR) in resumed
          check AlternateScreenEnter notin resumed
          check FocusEventsEnable notin resumed
          check HideCursorSeq notin resumed

    test "emergencyRestore ends a setup that waits":
      var output: string
      let ran = withRawPty(
        20,
        10,
        output,
        proc(master: cint) =
          let terminal = newAsyncTerminal()
          stallPty()
          armWatchdog("an emergency restore during a stalled setup", 30000)
          let setup = terminal.setupWithMouseAsync()
          waitFor sleepMs(10)
          terminal.emergencyRestore()
          drainPty(master, output)
          output = ""
          expect IOError:
            waitFor setup
          disarmWatchdog()
          check not terminal.mouseEnabled
        ,
      )
      if not ran:
        skip()
      else:
        check enableMouseMode(MouseSGR) notin output
        check ClearScreenSeq notin output

    when hasChronos:
      test "a suspend cancelled while it waits its turn does not wedge the next":
        var output: string
        let ran = withRawPty(
          20,
          10,
          output,
          proc(master: cint) =
            let terminal = newAsyncTerminal()
            waitFor terminal.enableMouseAsync()
            waitFor terminal.suspendAsync()
            stallPty()
            armWatchdog("a cancelled suspend", 30000)
            let resume = terminal.resumeAsync()
            waitFor sleepMs(10)
            let parked = terminal.suspendAsync()
            waitFor parked.cancelAndWait()
            check parked.cancelled
            check terminal.isLent
            let last = terminal.suspendAsync()
            waitFor resume.cancelAndWait()
            check resume.cancelled
            drainPty(master, output)
            waitFor last
            disarmWatchdog()
            check not terminal.turnTaken
            check terminal.isLent
          ,
        )
        if not ran:
          skip()

      test "a suspend after a cancelled one still saves the modes":
        var output: string
        let ran = withRawPty(
          20,
          10,
          output,
          proc(master: cint) =
            let terminal = newAsyncTerminal()
            waitFor terminal.enableAlternateScreenAsync()
            waitFor terminal.enableMouseAsync()
            waitFor terminal.enableBracketedPasteAsync()
            waitFor terminal.enableFocusEventsAsync()
            waitFor terminal.enableSyncOutputAsync()
            stallPty()
            armWatchdog("a suspend after a cancelled one", 30000)
            let first = terminal.suspendAsync()
            waitFor sleepMs(10)
            waitFor first.cancelAndWait()
            check first.cancelled
            check not terminal.isLent
            drainPty(master, output)
            waitFor terminal.suspendAsync()
            check not terminal.alternateScreen
            check not terminal.mouseEnabled
            waitFor terminal.resumeAsync()
            disarmWatchdog()
            check terminal.alternateScreen
            check terminal.mouseEnabled
            check terminal.bracketedPasteEnabled
            check terminal.focusEventsEnabled
            check terminal.syncOutputEnabled
          ,
        )
        if not ran:
          skip()

      test "a suspend after a cancelled resume hands the terminal over":
        var output: string
        let ran = withRawPty(
          20,
          10,
          output,
          proc(master: cint) =
            let terminal = newAsyncTerminal()
            waitFor terminal.enableAlternateScreenAsync()
            waitFor terminal.enableMouseAsync()
            terminal.enableRawMode()
            waitFor terminal.suspendAsync()
            drainPty(master, output)
            stallPty()
            armWatchdog(
              "a suspend after a cancelled resume hands the terminal over", 30000
            )
            let resume = terminal.resumeAsync()
            waitFor sleepMs(10)
            # As if the resume had got past these steps.
            terminal.alternateScreen = true
            terminal.enableRawMode()
            waitFor resume.cancelAndWait()
            check terminal.isSuspended
            check not terminal.isLent
            drainPty(master, output)
            waitFor terminal.disableMouseAsync()
            waitFor terminal.suspendAsync()
            check terminal.isLent
            check not terminal.alternateScreen
            check not terminal.rawMode
            waitFor terminal.resumeAsync()
            check terminal.alternateScreen
            check terminal.rawMode
            check not terminal.mouseEnabled
            disarmWatchdog(),
        )
        if not ran:
          skip()

      test "a cancel during a cleanup is not lost to the calls that wait for it":
        var output: string
        let ran = withRawPty(
          20,
          10,
          output,
          proc(master: cint) =
            let terminal = newAsyncTerminal()
            waitFor terminal.enableAlternateScreenAsync()
            stallPty()
            armWatchdog("a cancelled cleanup", 60000)
            var start = epochTime()
            discard waitFor writeStdoutAsync("x")
            let budget = epochTime() - start
            let cleanup = terminal.cleanupAsync()
            waitFor sleepMs(10)
            let suspend = terminal.suspendAsync()
            start = epochTime()
            waitFor cleanup.cancelAndWait()
            let elapsed = epochTime() - start
            let raised = suspend.raisesIOError
            disarmWatchdog()
            drainPty(master, output)
            # One budget for the reset, not another for the alternate screen.
            check elapsed < budget * 1.6
            check cleanup.cancelled
            check raised
            check not terminal.isSuspended
          ,
        )
        if not ran:
          skip()

      test "a setup cancelled in its last step is rolled back":
        proc cancelLastStep(terminal: AsyncTerminal, setup: Future[void]) {.async.} =
          while not terminal.wanted[tmMouse]:
            await sleepMs(0)
          await setup.cancelAndWait()

        var output: string
        let ran = withRawPty(
          20,
          10,
          output,
          proc(master: cint) =
            let terminal = newAsyncTerminal()
            let setup = terminal.setupWithMouseAsync()
            waitFor cancelLastStep(terminal, setup)
            check setup.cancelled
            check not terminal.alternateScreen
            check not terminal.rawMode
            check not terminal.mouseEnabled
          ,
        )
        if not ran:
          skip()

    test "an enable during a stalled suspend waits for the resume":
      var output: string
      let ran = withRawPty(
        20,
        10,
        output,
        proc(master: cint) =
          let terminal = newAsyncTerminal()
          waitFor terminal.enableMouseAsync()
          waitFor terminal.enableBracketedPasteAsync()
          stallPty()
          armWatchdog("an enable during a stalled suspend waits for the resume", 30000)
          let suspend = terminal.suspendAsync()
          waitFor sleepMs(10)
          let mouse = terminal.enableMouseAsync()
          let paste = terminal.enableBracketedPasteAsync()
          let focus = terminal.enableFocusEventsAsync()
          waitFor sleepMs(10)
          drainPty(master, output)
          waitFor suspend
          waitFor mouse
          waitFor paste
          waitFor focus
          check terminal.isSuspended
          check not terminal.mouseEnabled
          check not terminal.bracketedPasteEnabled
          check not terminal.focusEventsEnabled
          waitFor terminal.resumeAsync()
          check terminal.mouseEnabled
          check terminal.bracketedPasteEnabled
          check terminal.focusEventsEnabled
          disarmWatchdog(),
      )
      if not ran:
        skip()

    test "a disable during a stalled resume wins":
      var output: string
      let ran = withRawPty(
        20,
        10,
        output,
        proc(master: cint) =
          let terminal = newAsyncTerminal()
          waitFor terminal.enableAlternateScreenAsync()
          waitFor terminal.enableMouseAsync()
          waitFor terminal.suspendAsync()
          stallPty()
          armWatchdog("a disable during a stalled resume wins", 30000)
          let resume = terminal.resumeAsync()
          waitFor sleepMs(10)
          let disable = terminal.disableMouseAsync()
          waitFor sleepMs(10)
          drainPty(master, output)
          waitFor resume
          waitFor disable
          check terminal.alternateScreen
          check not terminal.mouseEnabled
          disarmWatchdog(),
      )
      if not ran:
        skip()

    test "a cleanup drops an enable that waits for its turn":
      var output: string
      let ran = withRawPty(
        20,
        10,
        output,
        proc(master: cint) =
          let terminal = newAsyncTerminal()
          waitFor terminal.enableMouseAsync()
          stallPty()
          armWatchdog("a cleanup drops an enable that waits for its turn", 30000)
          let suspend = terminal.suspendAsync()
          waitFor sleepMs(10)
          let focus = terminal.enableFocusEventsAsync()
          let screen = terminal.enableAlternateScreenAsync()
          waitFor terminal.cleanupAsync()
          drainPty(master, output)
          check suspend.raisesIOError
          waitFor focus
          expect IOError:
            waitFor screen
          check not terminal.focusEventsEnabled
          check not terminal.alternateScreen
          disarmWatchdog(),
      )
      if not ran:
        skip()

    test "a suspend that a cleanup overtakes ends after it":
      var output: string
      let ran = withRawPty(
        20,
        10,
        output,
        proc(master: cint) =
          let terminal = newAsyncTerminal()
          waitFor terminal.enableAlternateScreenAsync()
          terminal.enableRawMode()
          stallPty()
          armWatchdog("a suspend that a cleanup overtakes", 30000)
          # Both queue for the lock, so the cleanup's first write stalls right
          # after the suspend saw it.
          check tryAcquireStdoutLockImmediate()
          let suspend = terminal.suspendAsync()
          let cleanup = terminal.cleanupAsync()
          releaseStdoutLock()
          let raised = suspend.raisesIOError
          let cleaned = cleanup.finished
          # A failed check prints, which blocks on a stalled tty.
          drainPty(master, output)
          check cleaned
          check not terminal.rawMode
          check raised
          check not terminal.isSuspended
          waitFor cleanup
          waitFor terminal.resumeAsync()
          disarmWatchdog()
          check not terminal.isLent
          check not terminal.rawMode
        ,
      )
      if not ran:
        skip()

    test "a suspend that got its turn during a cleanup ends after it":
      var output: string
      let ran = withRawPty(
        20,
        10,
        output,
        proc(master: cint) =
          let terminal = newAsyncTerminal()
          terminal.enableRawMode()
          stallPty()
          armWatchdog("a suspend that got its turn during a cleanup", 30000)
          check terminal.takeTurn()
          let suspend = terminal.suspendAsync()
          let cleanup = terminal.cleanupAsync()
          terminal.endTurn()
          # The cursor may still be hidden.
          let raised = suspend.raisesIOError
          let cleaned = cleanup.finished
          drainPty(master, output)
          check cleaned
          check raised
          check not terminal.rawMode
          waitFor cleanup
          disarmWatchdog(),
      )
      if not ran:
        skip()

    test "calls made during a cleanup change nothing after it":
      var output: string
      let ran = withRawPty(
        20,
        10,
        output,
        proc(master: cint) =
          let terminal = newAsyncTerminal()
          waitFor terminal.enableAlternateScreenAsync()
          terminal.enableRawMode()
          stallPty()
          armWatchdog("calls made during a cleanup", 30000)
          let cleanup = terminal.cleanupAsync()
          waitFor sleepMs(10)
          let suspend = terminal.suspendAsync()
          let resume = terminal.resumeAsync()
          let mouse = terminal.enableMouseAsync()
          let setup = terminal.setupAsync()
          drainPty(master, output)
          waitFor cleanup
          output = ""
          waitFor suspend
          waitFor resume
          waitFor mouse
          expect IOError:
            waitFor setup
          disarmWatchdog()
          check not terminal.isSuspended
          check not terminal.isLent
          check not terminal.rawMode
          check not terminal.mouseEnabled
          check not terminal.alternateScreen
          # A later setup is not held up.
          waitFor terminal.setupAsync()
          check terminal.rawMode
          waitFor terminal.cleanupAsync()
        ,
      )
      if not ran:
        skip()

    test "a mode switched while suspended changes at the resume":
      for blocking in [false, true]:
        checkpoint "blocking: " & $blocking
        let terminal = newAsyncTerminal()
        discard captureStdout(
          proc() =
            terminal.enableMouse()
            waitFor terminal.suspendAsync()
        )
        let during = captureStdout(
          proc() =
            if blocking:
              terminal.disableMouse()
              terminal.enableFocusEvents()
              terminal.enableAlternateScreen()
            else:
              waitFor terminal.disableMouseAsync()
              waitFor terminal.enableFocusEventsAsync()
              waitFor terminal.enableAlternateScreenAsync()
        )
        check during == ""
        let after = captureStdout(
          proc() =
            waitFor terminal.resumeAsync()
        )
        check not terminal.mouseEnabled
        check terminal.focusEventsEnabled
        check terminal.alternateScreen
        check enableMouseMode(MouseSGR) notin after

    test "a setup raises when a cleanup lands in its last step":
      let terminal = newAsyncTerminal()
      proc cleanupInLastStep(terminal: AsyncTerminal) {.async.} =
        while not terminal.wanted[tmHiddenCursor]:
          await sleepMs(0)
        terminal.cleanup()

      discard captureStdout(
        proc() =
          let setup = terminal.setupWithHiddenCursorAsync()
          waitFor cleanupInLastStep(terminal)
          expect IOError:
            waitFor setup
      )

    test "a blocking cleanup turns off a mode that is on while suspended":
      let terminal = newAsyncTerminal()
      discard captureStdout(
        proc() =
          waitFor terminal.suspendAsync()
      )
      # As if its disable had failed.
      terminal.mouseEnabled = true
      let output = captureStdout(
        proc() =
          terminal.cleanup()
      )
      check disableMouseMode(MouseSGR) in output
      check not terminal.mouseEnabled
      check terminal.isSuspended

    test "a blocking enable during a stalled suspend waits for the resume":
      var output: string
      let ran = withRawPty(
        20,
        10,
        output,
        proc(master: cint) =
          let terminal = newAsyncTerminal()
          waitFor terminal.enableAlternateScreenAsync()
          stallPty()
          armWatchdog("a blocking enable during a stalled suspend", 30000)
          let suspend = terminal.suspendAsync()
          waitFor sleepMs(10)
          terminal.enableMouse()
          drainPty(master, output)
          output = ""
          waitFor suspend
          drainPty(master, output)
          check not terminal.mouseEnabled
          check enableMouseMode(MouseSGR) notin output
          waitFor terminal.resumeAsync()
          disarmWatchdog()
          check terminal.mouseEnabled
        ,
      )
      if not ran:
        skip()

    test "enableAlternateScreenAsync raises when a cleanup undoes it":
      for blocking in [false, true]:
        checkpoint "blocking: " & $blocking
        var output: string
        let ran = withRawPty(
          20,
          10,
          output,
          proc(master: cint) =
            let terminal = newAsyncTerminal()
            stallPty()
            armWatchdog("a cleanup behind the alternate screen", 30000)
            let enable = terminal.enableAlternateScreenAsync()
            waitFor sleepMs(10)
            var cleanup: Future[void]
            if blocking:
              terminal.cleanup()
            else:
              cleanup = terminal.cleanupAsync()
            drainPty(master, output)
            expect IOError:
              waitFor enable
            if not blocking:
              waitFor cleanup
            disarmWatchdog()
            check not terminal.alternateScreen
          ,
        )
        if not ran:
          skip()

    test "a mode switch that a cleanup overtakes ends after it":
      var output: string
      let ran = withRawPty(
        20,
        10,
        output,
        proc(master: cint) =
          let terminal = newAsyncTerminal()
          waitFor terminal.enableAlternateScreenAsync()
          stallPty()
          armWatchdog("a mode switch that a cleanup overtakes", 30000)
          check tryAcquireStdoutLockImmediate()
          let enable = terminal.enableMouseAsync()
          let cleanup = terminal.cleanupAsync()
          releaseStdoutLock()
          waitFor enable
          let cleaned = cleanup.finished
          drainPty(master, output)
          check cleaned
          waitFor cleanup
          disarmWatchdog()
          check not terminal.mouseEnabled
        ,
      )
      if not ran:
        skip()

    when hasChronos:
      test "a resume after a cancelled suspend restores the modes":
        var output: string
        let ran = withRawPty(
          20,
          10,
          output,
          proc(master: cint) =
            let terminal = newAsyncTerminal()
            waitFor terminal.enableAlternateScreenAsync()
            terminal.enableRawMode()
            armWatchdog("a resume after a cancelled suspend", 30000)
            let suspend = terminal.suspendAsync()
            # Holding the lock stops it at the alternate screen, its last step.
            check tryAcquireStdoutLockImmediate()
            waitFor sleepMs(10)
            check not terminal.rawMode
            waitFor suspend.cancelAndWait()
            releaseStdoutLock()
            check suspend.cancelled
            check terminal.isSuspended
            check not terminal.isLent
            waitFor terminal.resumeAsync()
            disarmWatchdog()
            check not terminal.isSuspended
            check terminal.alternateScreen
            check terminal.rawMode
          ,
        )
        if not ran:
          skip()

      test "a cancelled enable is not turned on later":
        var output: string
        let ran = withRawPty(
          20,
          10,
          output,
          proc(master: cint) =
            let terminal = newAsyncTerminal()
            stallPty()
            armWatchdog("a cancelled enable", 30000)
            let enable = terminal.enableFocusEventsAsync()
            waitFor sleepMs(10)
            waitFor enable.cancelAndWait()
            drainPty(master, output)
            waitFor terminal.suspendAsync()
            waitFor terminal.resumeAsync()
            disarmWatchdog()
            check not terminal.focusEventsEnabled
          ,
        )
        if not ran:
          skip()

    test "a resume leaves the cursor shown after a blocking cleanup":
      var output: string
      let ran = withRawPty(
        20,
        10,
        output,
        proc(master: cint) =
          let terminal = newAsyncTerminal()
          waitFor terminal.suspendAsync()
          stallPty()
          armWatchdog("a blocking cleanup during a stalled cursor hide", 30000)
          let resume = terminal.resumeAsync()
          waitFor sleepMs(10)
          terminal.cleanup()
          drainPty(master, output)
          output = ""
          waitFor resume
          disarmWatchdog()
          clearPendingReset(), # what the stalled cleanup still owed
      )
      if not ran:
        skip()
      else:
        # The cleanup drops the waiting hide.
        check HideCursorSeq notin output

    test "a frame behind a synchronized output enable is not wrapped":
      var output: string
      let ran = withRawPty(
        20,
        10,
        output,
        proc(master: cint) =
          let terminal = newAsyncTerminal()
          stallPty()
          armWatchdog("a frame behind a stalled enable", 30000)
          let enable = terminal.enableSyncOutputAsync()
          waitFor sleepMs(10)
          let draw = terminal.renderAsync(newBuffer(20, 10))
          drainPty(master, output)
          output = ""
          waitFor enable
          waitFor draw
          disarmWatchdog()
          check terminal.syncOutputEnabled
        ,
      )
      if not ran:
        skip()
      else:
        check SyncOutputEnable in output
        check SyncOutputDisable notin output

    test "a blocking cleanup resets a frame that waits mid-write":
      let terminal = newAsyncTerminal()
      let output = captureStdout(
        proc() =
          check tryAcquireStdoutLockImmediate()
          try:
            terminal.cleanup()
          finally:
            releaseStdoutLock()
      )
      check output.startsWith("\x18")
      check SyncOutputDisable in output
      check output.endsWith(ShowCursorSeq)

    test "a cursor query behind a pending reset waits without blocking":
      var output: string
      let ran = withRawPty(
        20,
        10,
        output,
        proc(master: cint) =
          let terminal = newAsyncTerminal()
          terminal.cursorReplies = true
          let reader = newAsyncInputReader()
          stallPty()
          setPendingReset({srAbort})
          armWatchdog("a cursor query behind a pending reset", 20000)
          let start = epochTime()
          let query = terminal.reanchorInlineAsync(reader)
          check epochTime() - start < 1.0
          expect StdoutStalledError:
            waitFor query
          disarmWatchdog()
          clearPendingReset()
          reader.closeAsyncInputReader(),
      )
      if not ran:
        skip()

    test "a cursor query that cannot be sent is not a missing reply":
      var output: string
      let ran = withRawPty(
        20,
        10,
        output,
        proc(master: cint) =
          let terminal = newAsyncTerminal()
          terminal.cursorReplies = true
          let reader = newAsyncInputReader()
          stallPty()
          armWatchdog("a cursor query on a stalled tty", 20000)
          expect StdoutStalledError:
            waitFor terminal.reanchorInlineAsync(reader)
          disarmWatchdog()
          reader.closeAsyncInputReader()
          check terminal.cursorReplies
        ,
      )
      if not ran:
        skip()

    when defined(linux):
      test "cleanup turns off a mouse enable that was cut":
        for sync in [false, true]:
          let terminal = newAsyncTerminal()
          let output = captureCutStdout(
            10,
            proc() =
              if sync:
                terminal.enableMouse()
              else:
                waitFor terminal.enableMouseAsync()
              check not terminal.mouseEnabled
              if sync:
                terminal.cleanup()
              else:
                waitFor terminal.cleanupAsync()
            ,
          )
          check disableMouseMode(MouseSGR) in output

      test "a mouse disable that was cut can be enabled again":
        let terminal = newAsyncTerminal()
        discard captureStdout(
          proc() =
            terminal.enableMouse()
        )
        discard captureCutStdout(
          10,
          proc() =
            terminal.disableMouse(),
        )
        let output = captureStdout(
          proc() =
            terminal.enableMouse()
        )
        check enableMouseMode(MouseSGR) in output
        check terminal.mouseEnabled

    test "an exit move that did not go out is sent by the next cleanup":
      for sync in [false, true]:
        let terminal = newAsyncTerminal()
        terminal.screen.enterInline(planBottom(0, 24, 5))
        withFailingStdout(
          proc() =
            if sync:
              terminal.cleanup()
            else:
              waitFor terminal.cleanupAsync()
        )
        let output = captureStdout(
          proc() =
            terminal.cleanup()
        )
        check makeCursorPositionSeq(0, 23) & "\r\n" in output

    test "writes follow stdout to another file":
      var output: string
      var captured = ""
      let ran = withRawPty(
        20,
        10,
        output,
        proc(master: cint) =
          discard waitFor writeStdoutAsync("one")
          captured = captureStdout(
            proc() =
              discard writeStdoutBlocking("two")
              discard waitFor writeStdoutAsync("three")
          )
          discard writeStdoutBlocking("four")
          discard waitFor writeStdoutAsync("five"),
      )
      if not ran:
        skip()
      else:
        check captured == "twothree"
        check output == "onefourfive"

    test "a write does not take a closed stdin's number":
      var output: string
      let ran = withRawPty(
        20,
        10,
        output,
        proc(master: cint) =
          discard close(STDIN_FILENO)
          discard waitFor writeStdoutAsync("x")
          check fcntl(STDIN_FILENO, F_GETFD) == -1
          check streamFd() > 2
        ,
      )
      if not ran:
        skip()

suite "AsyncTerminal Cleanup":
  # Note: rawMode is exercised separately because enableRawMode calls
  # tcsetattr() on the real terminal. The flags toggled below only
  # require stdout writes and are safe in tests.

  test "cleanup resets all toggleable flags":
    let terminal = createTestTerminal()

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
    let terminal = createTestTerminal()
    terminal.enableMouse()
    terminal.enableBracketedPaste()

    terminal.cleanup()
    check not terminal.mouseEnabled
    check not terminal.bracketedPasteEnabled

    terminal.cleanup()
    check not terminal.mouseEnabled
    check not terminal.bracketedPasteEnabled

  test "cleanup with partial state disables only enabled flags":
    let terminal = createTestTerminal()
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
    let terminal = createTestTerminal()
    terminal.cleanup()
    check not terminal.alternateScreen
    check not terminal.mouseEnabled
    check not terminal.bracketedPasteEnabled
    check not terminal.focusEventsEnabled
    check not terminal.syncOutputEnabled

  test "cleanup disables flag enabled last (LIFO end of sequence)":
    # alternateScreen is the final disable step in cleanup's LIFO order,
    # so this guards against accidentally truncating the sequence.
    let terminal = createTestTerminal()
    terminal.enableAlternateScreen()
    check terminal.alternateScreen

    terminal.cleanup()
    check not terminal.alternateScreen

  test "cleanup, cleanupAsync and suspendAsync turn off the modes in one order":
    for run in 0 .. 2:
      let terminal = createTestTerminal()
      discard captureStdout(
        proc() =
          terminal.enableAlternateScreen()
          terminal.enableMouse()
          terminal.enableBracketedPaste()
          terminal.enableFocusEvents()
          terminal.enableSyncOutput()
      )

      let output = captureStdout(
        proc() =
          case run
          of 0:
            terminal.cleanup()
          of 1:
            waitFor terminal.cleanupAsync()
          else:
            waitFor terminal.suspendAsync()
      )
      checkpoint("run " & $run)
      check output ==
        ShowCursorSeq & SyncOutputDisable & FocusEventsDisable & BracketedPasteDisable &
        disableMouseMode(MouseSGR) & AlternateScreenExit

suite "AsyncTerminal emergencyRestore":
  test "emergencyRestore resets all toggleable flags":
    let terminal = createTestTerminal()

    terminal.enableAlternateScreen()
    terminal.enableMouse()
    terminal.enableBracketedPaste()
    terminal.enableFocusEvents()
    terminal.enableSyncOutput()

    terminal.emergencyRestore()

    check not terminal.alternateScreen
    check not terminal.mouseEnabled
    check not terminal.bracketedPasteEnabled
    check not terminal.focusEventsEnabled
    check not terminal.syncOutputEnabled

  test "emergencyRestore on freshly created terminal is safe":
    let terminal = createTestTerminal()
    terminal.emergencyRestore()
    terminal.emergencyRestore()
    check not terminal.alternateScreen

  test "emergencyRestore leaves the mode flags set when the write fails":
    # A later cleanup must still see the modes a failed reset left enabled.
    let terminal = createTestTerminal()
    terminal.enableAlternateScreen()
    terminal.enableMouse()
    let savedStdout = posix.dup(STDOUT_FILENO)
    let roFd = posix.open("/dev/null", O_RDONLY)
    require savedStdout >= 0
    require roFd >= 0
    try:
      discard posix.dup2(roFd, STDOUT_FILENO)
      terminal.emergencyRestore()
    finally:
      discard posix.dup2(savedStdout, STDOUT_FILENO)
      discard posix.close(savedStdout)
      discard posix.close(roFd)

    check terminal.alternateScreen
    check terminal.mouseEnabled
    terminal.cleanup()

  test "emergencyRestore leaves the alternate screen after a full reset":
    let terminal = createTestTerminal()
    terminal.alternateScreen = true
    let output = captureStdout(
      proc() =
        terminal.emergencyRestore()
    )
    check output == EmergencyResetSeq & AbortPartialSeq & EmergencyAltScreenTail
    check not terminal.alternateScreen

  test "emergencyRestore aborts before the alt-screen tail when the reset is cut":
    when defined(linux):
      let terminal = createTestTerminal()
      terminal.alternateScreen = true
      let output = captureCutStdout(
        5,
        proc() =
          terminal.emergencyRestore(),
      )
      check output ==
        EmergencyResetSeq[0 ..< 5] & AbortPartialSeq & EmergencyAltScreenTail
      check not terminal.alternateScreen
    else:
      skip()

  test "emergencyRestore aborts before the alt-screen tail when the cursor reset is cut":
    when defined(linux):
      let terminal = knownScreenTerminal(4, 2)
      discard captureStdout(
        proc() =
          waitFor terminal.drawWithCursorAsync(newBuffer(4, 2), 0, 0, true, SteadyBar)
      )
      terminal.alternateScreen = true
      let output = captureCutStdout(
        EmergencyResetSeq.len + 2,
        proc() =
          terminal.emergencyRestore(),
      )
      check output ==
        EmergencyResetSeq & CursorStyleDefault[0 ..< 2] & AbortPartialSeq &
        EmergencyAltScreenTail
      check not terminal.alternateScreen
    else:
      skip()

{.push warning[Deprecated]: off.}
suite "Deprecated lastCursorStyle":
  test "drawWithCursorAsync returns the style it applied":
    let terminal = knownScreenTerminal(4, 2)
    var style = CursorStyle.Default
    discard captureStdout(
      proc() =
        style = waitFor terminal.drawWithCursorAsync(
          newBuffer(4, 2), 0, 0, true, SteadyBar, CursorStyle.Default
        )
    )
    check style == SteadyBar
    check terminal.shownCursorStyle == SteadyBar

  test "a caller's lastStyle that differs still sends the style":
    let terminal = knownScreenTerminal(4, 2)
    let output = captureStdout(
      proc() =
        discard waitFor terminal.drawWithCursorAsync(
          newBuffer(4, 2), 0, 0, true, CursorStyle.Default, SteadyBar
        )
    )
    check CursorStyleDefault in output

  test "drawWithCursorAdoptAsync returns the style it applied":
    let terminal = knownScreenTerminal(4, 2)
    let asyncBuffer = newAsyncBuffer(4, 2)
    var style = CursorStyle.Default
    discard captureStdout(
      proc() =
        style = waitFor terminal.drawWithCursorAdoptAsync(
          asyncBuffer, 0, 0, true, SteadyBar, CursorStyle.Default
        )
    )
    check style == SteadyBar

{.pop.}

suite "AsyncTerminal cursor style reset":
  proc drawBar(terminal: AsyncTerminal) =
    waitFor terminal.drawWithCursorAsync(newBuffer(4, 2), 0, 0, true, SteadyBar)

  test "cleanupAsync puts back a style a frame set":
    let terminal = knownScreenTerminal(4, 2)
    let output = captureStdout(
      proc() =
        terminal.drawBar()
        waitFor terminal.cleanupAsync()
    )
    check output.count(CursorStyleDefault) == 1
    check terminal.shownCursorStyle == CursorStyle.Default

  test "cleanup leaves the style alone when no frame changed it":
    let terminal = knownScreenTerminal(4, 2)
    let output = captureStdout(
      proc() =
        waitFor terminal.drawWithCursorAsync(
          newBuffer(4, 2), 0, 0, true, CursorStyle.Default
        )
        terminal.cleanup()
    )
    check CursorStyleDefault notin output

  test "suspendAsync puts it back and the first frame after resume sends it again":
    let terminal = knownScreenTerminal(4, 2)
    let suspended = captureStdout(
      proc() =
        terminal.drawBar()
        waitFor terminal.suspendAsync()
    )
    check CursorStyleDefault in suspended
    let resumed = captureStdout(
      proc() =
        waitFor terminal.resumeAsync()
        terminal.drawBar()
    )
    check getCursorStyleSeq(SteadyBar) in resumed

  test "a style drawn while suspended is sent again after resume":
    let terminal = knownScreenTerminal(4, 2)
    discard captureStdout(
      proc() =
        waitFor terminal.suspendAsync()
        terminal.drawBar()
        waitFor terminal.resumeAsync()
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
        waitFor terminal.drawWithCursorAsync(
          newBuffer(4, 2), 0, 0, true, CursorStyle.Default
        )
    )
    check CursorStyleDefault notin output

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

suite "AsyncTerminal cleanupAsync":
  test "cleanupAsync resets all toggleable flags":
    let terminal = createTestTerminal()

    terminal.enableAlternateScreen()
    terminal.enableMouse()
    terminal.enableBracketedPaste()
    terminal.enableFocusEvents()
    terminal.enableSyncOutput()

    waitFor terminal.cleanupAsync()

    check not terminal.alternateScreen
    check not terminal.mouseEnabled
    check not terminal.bracketedPasteEnabled
    check not terminal.focusEventsEnabled
    check not terminal.syncOutputEnabled

  test "cleanupAsync is idempotent":
    let terminal = createTestTerminal()
    terminal.enableMouse()

    waitFor terminal.cleanupAsync()
    check not terminal.mouseEnabled

    waitFor terminal.cleanupAsync()
    check not terminal.mouseEnabled

  test "cleanupAsync keeps mode flags when stdout writes fail":
    let terminal = createTestTerminal()
    discard captureStdout(
      proc() =
        terminal.enableAlternateScreen()
        terminal.enableMouse()
        terminal.enableBracketedPaste()
        terminal.enableFocusEvents()
        terminal.enableSyncOutput()
    )
    let savedStdout = posix.dup(STDOUT_FILENO)
    let roFd = posix.open("/dev/null", O_RDONLY)
    require savedStdout >= 0 and roFd >= 0
    try:
      discard posix.dup2(roFd, STDOUT_FILENO)
      waitFor terminal.cleanupAsync()
    finally:
      discard posix.dup2(savedStdout, STDOUT_FILENO)
      discard posix.close(savedStdout)
      discard posix.close(roFd)
    check terminal.alternateScreen
    check terminal.mouseEnabled
    check terminal.bracketedPasteEnabled
    check terminal.focusEventsEnabled
    check terminal.syncOutputEnabled
    discard captureStdout(
      proc() =
        waitFor terminal.cleanupAsync()
    )
    check not terminal.alternateScreen
    check not terminal.mouseEnabled
    check not terminal.bracketedPasteEnabled
    check not terminal.focusEventsEnabled
    check not terminal.syncOutputEnabled

  test "a failed enable can be sent again":
    let terminal = createTestTerminal()
    let savedStdout = posix.dup(STDOUT_FILENO)
    let roFd = posix.open("/dev/null", O_RDONLY)
    require savedStdout >= 0 and roFd >= 0
    try:
      discard posix.dup2(roFd, STDOUT_FILENO)
      terminal.enableMouse()
      terminal.enableBracketedPaste()
      waitFor terminal.enableFocusEventsAsync()
      waitFor terminal.enableSyncOutputAsync()
    finally:
      discard posix.dup2(savedStdout, STDOUT_FILENO)
      discard posix.close(savedStdout)
      discard posix.close(roFd)
    check not terminal.mouseEnabled
    check not terminal.bracketedPasteEnabled
    check not terminal.focusEventsEnabled
    check not terminal.syncOutputEnabled
    let output = captureStdout(
      proc() =
        waitFor terminal.enableMouseAsync()
        waitFor terminal.enableBracketedPasteAsync()
        terminal.enableFocusEvents()
        terminal.enableSyncOutput()
    )
    for sent in [
      enableMouseMode(MouseSGR), BracketedPasteEnable, FocusEventsEnable,
      SyncOutputEnable,
    ]:
      check sent in output

  test "resumeAsync sends the modes a failed suspend left on":
    let terminal = createTestTerminal()
    discard captureStdout(
      proc() =
        terminal.enableAlternateScreen()
        terminal.enableMouse()
        terminal.enableBracketedPaste()
        terminal.enableFocusEvents()
        terminal.enableSyncOutput()
    )
    let savedStdout = posix.dup(STDOUT_FILENO)
    let roFd = posix.open("/dev/null", O_RDONLY)
    require savedStdout >= 0 and roFd >= 0
    try:
      discard posix.dup2(roFd, STDOUT_FILENO)
      waitFor terminal.suspendAsync()
    finally:
      discard posix.dup2(savedStdout, STDOUT_FILENO)
      discard posix.close(savedStdout)
      discard posix.close(roFd)
    check terminal.isSuspended
    check terminal.mouseEnabled
    let output = captureStdout(
      proc() =
        waitFor terminal.resumeAsync()
    )
    check not terminal.isSuspended
    for sent in [
      AlternateScreenEnter,
      enableMouseMode(MouseSGR),
      BracketedPasteEnable,
      FocusEventsEnable,
      SyncOutputEnable,
    ]:
      check sent in output

  test "cleanup keeps mode flags when stdout writes fail":
    let terminal = createTestTerminal()
    discard captureStdout(
      proc() =
        terminal.enableAlternateScreen()
        terminal.enableMouse()
        terminal.enableBracketedPaste()
        terminal.enableFocusEvents()
        terminal.enableSyncOutput()
    )
    let savedStdout = posix.dup(STDOUT_FILENO)
    let roFd = posix.open("/dev/null", O_RDONLY)
    require savedStdout >= 0 and roFd >= 0
    try:
      discard posix.dup2(roFd, STDOUT_FILENO)
      terminal.cleanup()
    finally:
      discard posix.dup2(savedStdout, STDOUT_FILENO)
      discard posix.close(savedStdout)
      discard posix.close(roFd)
    check terminal.alternateScreen
    check terminal.mouseEnabled
    check terminal.bracketedPasteEnabled
    check terminal.focusEventsEnabled
    check terminal.syncOutputEnabled
    discard captureStdout(
      proc() =
        terminal.cleanup()
    )
    check not terminal.alternateScreen
    check not terminal.mouseEnabled
    check not terminal.bracketedPasteEnabled
    check not terminal.focusEventsEnabled
    check not terminal.syncOutputEnabled

  when hasChronos:
    proc enableAllModes(terminal: AsyncTerminal) =
      terminal.enableAlternateScreen()
      terminal.enableMouse()
      terminal.enableBracketedPaste()
      terminal.enableFocusEvents()
      terminal.enableSyncOutput()

    proc checkAllModesOff(terminal: AsyncTerminal) =
      check not terminal.alternateScreen
      check not terminal.mouseEnabled
      check not terminal.bracketedPasteEnabled
      check not terminal.focusEventsEnabled
      check not terminal.syncOutputEnabled

    proc allModesOff(terminal: AsyncTerminal): bool =
      not (
        terminal.alternateScreen or terminal.mouseEnabled or
        terminal.bracketedPasteEnabled or terminal.focusEventsEnabled or
        terminal.syncOutputEnabled
      )

    template waitUntil(cond: untyped) =
      ## A cancel takes several loop turns to land, and chronos drops one sent
      ## before the previous has landed, so wait for the state, not a time.
      for _ in 1 .. 2000:
        if cond:
          break
        waitFor sleepAsync(1.milliseconds)
      doAssert cond

    proc cancelCleanupWhileParked(
        terminal: AsyncTerminal, cancels: int, restoredBeforeUnlock: var bool
    ): Future[void] =
      ## Start cleanupAsync behind a held stdout lock and cancel it once or
      ## twice (`cancels` is 1 or 2), letting each land before the next. The
      ## first cancel moves it to the emergency reset, still parked; a second
      ## one makes it restore with a blocking write and return while the lock
      ## is still held.
      doAssert tryAcquireStdoutLockImmediate()
      try:
        result = terminal.cleanupAsync()
        result.cancelSoon()
        # The reset parks behind the cancelled cursor write's waiter.
        waitUntil(stdoutWriteWaiters.len == 2)
        if cancels >= 2:
          result.cancelSoon()
          waitUntil(result.finished)
        else:
          doAssert not result.finished
        restoredBeforeUnlock = terminal.allModesOff()
      finally:
        releaseStdoutLock()
      waitFor result.join()
      # Let a dropped background reset wind down; it must write nothing.
      waitFor sleepAsync(5.milliseconds)

    proc cancelCleanupWhileParked(
        cancels: int
    ): (AsyncTerminal, Future[void], string, bool) =
      ## Enable every mode, then run the cancelled cleanup with stdout captured.
      let terminal = createTestTerminal()
      var fut: Future[void]
      var restoredBeforeUnlock = false
      let output = captureStdout(
        proc() =
          terminal.enableAllModes()
          fut = terminal.cancelCleanupWhileParked(cancels, restoredBeforeUnlock)
      )
      (terminal, fut, output, restoredBeforeUnlock)

    test "cancelled cleanupAsync restores the terminal and re-raises":
      # The cancel lands on the cursor write. The remaining steps are replaced
      # by the emergency reset, and the cancel reaches the caller.
      let (terminal, fut, output, _) = cancelCleanupWhileParked(1)
      check fut.cancelled
      terminal.checkAllModesOff()
      check output.endsWith(EmergencyResetAltScreenSeq)
      check output.count(ShowCursorSeq) == 1

    test "a second cancel restores the terminal before returning":
      # The second cancel lands while the reset is parked. The caller may exit
      # right away, so cleanupAsync restores with a blocking write first, and
      # the dropped background reset must not write it again.
      let (terminal, fut, output, restoredBeforeUnlock) = cancelCleanupWhileParked(2)
      check restoredBeforeUnlock
      check fut.cancelled
      terminal.checkAllModesOff()
      check output.endsWith(
        EmergencyResetSeq & AbortPartialSeq & EmergencyAltScreenTail
      )
      check output.count(ShowCursorSeq) == 1

    test "a failed emergency reset leaves the mode flags set":
      # With stdout unwritable the reset cannot go out, so the flags must keep
      # saying the modes are on for a later cleanup to retry them.
      let terminal = createTestTerminal()
      discard captureStdout(
        proc() =
          terminal.enableAllModes()
      )
      let savedStdout = posix.dup(STDOUT_FILENO)
      let roFd = posix.open("/dev/null", O_RDONLY)
      require savedStdout >= 0
      require roFd >= 0
      var fut: Future[void]
      try:
        discard posix.dup2(roFd, STDOUT_FILENO)
        var restoredBeforeUnlock: bool
        fut = terminal.cancelCleanupWhileParked(1, restoredBeforeUnlock)
      finally:
        discard posix.dup2(savedStdout, STDOUT_FILENO)
        discard posix.close(savedStdout)
        discard posix.close(roFd)

      check fut.cancelled
      check terminal.alternateScreen
      check terminal.mouseEnabled
      check terminal.syncOutputEnabled
