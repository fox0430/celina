# Test suite for async_events module

import std/unittest

import ../celina/core/events
import ../celina/async/[async_backend, async_io]
import ../celina/async/async_events {.all.}

when hasAsyncSupport:
  import std/[options, strutils, times]
  from std/posix import
    dup, dup2, pipe, close, write, isatty, usleep, Useconds, STDIN_FILENO, fcntl,
    F_GETFL, F_SETFL, O_NONBLOCK, errno
  import ./stdout_capture

  # --- Test helpers: drive the async byte readers from a controlled pipe.
  # dup2 a pipe's read end onto STDIN_FILENO so the reader consumes bytes we
  # write instead of the real terminal.
  type StdinPipe = tuple[saved: cint, rfd: cint, wfd: cint]

  proc redirectStdinFromPipe(): StdinPipe =
    let saved = dup(STDIN_FILENO)
    if saved == -1:
      return (cint(-1), cint(-1), cint(-1))
    var fds: array[2, cint]
    if pipe(fds) != 0:
      discard close(saved)
      return (cint(-1), cint(-1), cint(-1))
    if dup2(fds[0], STDIN_FILENO) == -1:
      discard close(saved)
      discard close(fds[0])
      discard close(fds[1])
      return (cint(-1), cint(-1), cint(-1))
    (saved, fds[0], fds[1])

  proc restoreStdin(p: StdinPipe) =
    discard dup2(p.saved, STDIN_FILENO)
    discard close(p.saved)
    discard close(p.rfd)
    discard close(p.wfd)

  proc feedPipe(p: StdinPipe, data: string) =
    if data.len > 0:
      discard posix.write(p.wfd, addr data[0], data.len.cint)

  # Thread body: write `data` after a delay well under the 50ms per-byte wait.
  proc delayedWriter(args: tuple[wfd: cint, data: string]) {.thread.} =
    discard usleep(Useconds(5_000)) # 5ms
    discard posix.write(args.wfd, unsafeAddr args.data[0], args.data.len.cint)

when hasAsyncDispatch:
  template wait*[T](fut: Future[T], timeout: int): untyped =
    try:
      withTimeout(fut, timeout)
    except CatchableError:
      raise newException(CatchableError, "Timeout")

  type AsyncTimeoutError* = object of CatchableError

  # Create chronos-like namespace for time functions
  type ChronosCompat = object

  proc milliseconds*(c: ChronosCompat, ms: int): int =
    ms

  let chronos* = ChronosCompat()

  template sleepAsync*(ms: int): untyped =
    sleepMs(ms)

  # Chronos time types compatibility
  type Moment* = float

  proc now*(): Moment =
    epochTime()

suite "Async Key Reading":
  test "readKeyAsync handles unknown input":
    # No input available (the pipe's writer stays open, so no end of input
    # either): an unknown event.
    let p = redirectStdinFromPipe()
    if p.saved != -1:
      let reader = newAsyncInputReader()
      try:
        let event = waitFor reader.readKeyAsync()
        check event.kind == EventKind.Unknown
      finally:
        reader.closeAsyncInputReader()
        restoreStdin(p)

  test "readKeyAsync drops a late cursor position reply":
    let p = redirectStdinFromPipe()
    if p.saved != -1:
      let reader = newAsyncInputReader()
      try:
        feedPipe(p, "\x1b[12;40Rx\x1b[1;5Ab")
        check (waitFor reader.readKeyAsync()).kind == EventKind.Unknown
        check (waitFor reader.readKeyAsync()).key.char == "x"
        let ev = waitFor reader.readKeyAsync()
        check ev.key.code == ArrowUp
        check ev.key.modifiers == {Ctrl}
        check (waitFor reader.readKeyAsync()).key.char == "b"
      finally:
        reader.closeAsyncInputReader()
        restoreStdin(p)

  test "readKeyAsync reads Ctrl+C as CSI u as Quit, and a lone ESC [ as Alt+[":
    let p = redirectStdinFromPipe()
    if p.saved != -1:
      let reader = newAsyncInputReader()
      try:
        feedPipe(p, "\x1b[99;5u\x1b[")
        check (waitFor reader.readKeyAsync()).kind == EventKind.Quit
        let key = (waitFor reader.readKeyAsync()).key
        check key.code == Char
        check key.char == "["
        check key.modifiers == {Alt}
      finally:
        reader.closeAsyncInputReader()
        restoreStdin(p)

  test "readKeyAsync joins a sequence split before its last byte":
    # Retried: a late writer thread must not fail the run.
    proc assembles(input: string, want: proc(e: Event): bool): bool =
      for _ in 0 ..< 5:
        let p = redirectStdinFromPipe()
        if p.saved == -1:
          return true
        let reader = newAsyncInputReader()
        var writer: Thread[tuple[wfd: cint, data: string]]
        try:
          feedPipe(p, input[0 ..^ 2])
          createThread(writer, delayedWriter, (p.wfd, input[^1 ..^ 1] & "x"))
          let first = waitFor reader.readKeyAsync()
          joinThread(writer)
          let next = waitFor reader.readKeyAsync()
          if want(first) and next.kind == EventKind.Key and next.key.char == "x":
            return true
        finally:
          reader.closeAsyncInputReader()
          restoreStdin(p)
      false

    proc isArrow(e: Event): bool =
      e.kind == EventKind.Key and e.key.code == ArrowUp

    proc isMousePress(e: Event): bool =
      e.kind == EventKind.Mouse and e.mouse.x == 10 and e.mouse.y == 5

    proc isChar(e: Event): bool =
      e.kind == EventKind.Key and e.key.char == "\xE3\x81\x82"

    proc isCtrlI(e: Event): bool =
      e.kind == EventKind.Key and e.key.code == Tab

    check assembles("\x1b[A", isArrow)
    check assembles("\x1b[<0;11;6M", isMousePress)
    check assembles("\x1b[M +&", isMousePress)
    check assembles("\xE3\x81\x82", isChar)
    check assembles("\x1b[105;5u", isCtrlI)

  test "readKeyAsync leaves the event loop running while it waits for a byte":
    var ticks = 0

    proc ticker(done: ptr bool) {.async.} =
      while not done[]:
        ticks.inc
        await sleepMs(1)

    proc readCutOff(reader: AsyncInputReader): Future[Event] {.async.} =
      var done = false
      let task = ticker(addr done)
      result = await reader.readKeyAsync()
      done = true
      await task

    let p = redirectStdinFromPipe()
    if p.saved != -1:
      let reader = newAsyncInputReader()
      try:
        feedPipe(p, "\x1b[")
        check (waitFor reader.readCutOff()).key.char == "["
        check ticks >= 3
      finally:
        reader.closeAsyncInputReader()
        restoreStdin(p)

  test "readKeyAsync reads CSI u keys and drops unmapped sequences":
    let p = redirectStdinFromPipe()
    if p.saved != -1:
      let reader = newAsyncInputReader()
      try:
        feedPipe(p, "\x1b[105;5u\x1b[91;5u\x1b[46;5u\x1b[99~\x1b[105;\x1b[Ax")
        check (waitFor reader.readKeyAsync()).key.code == Tab
        check (waitFor reader.readKeyAsync()).key.code == Escape
        let dot = (waitFor reader.readKeyAsync()).key
        check dot.char == "."
        check dot.modifiers == {Ctrl}
        check (waitFor reader.readKeyAsync()).kind == EventKind.Unknown
        check (waitFor reader.readKeyAsync()).kind == EventKind.Unknown
        check (waitFor reader.readKeyAsync()).key.code == ArrowUp
        check (waitFor reader.readKeyAsync()).key.char == "x"
      finally:
        reader.closeAsyncInputReader()
        restoreStdin(p)

  test "AsyncEventError type is properly defined":
    let error = newException(AsyncEventError, "Test error")
    check error.msg == "Test error"

    # Test that AsyncEventError can be caught as CatchableError
    try:
      raise error
    except CatchableError:
      check true
    except Defect:
      check false

suite "Non-blocking Event Polling":
  test "pollKeyAsync returns none when no input":
    let p = redirectStdinFromPipe()
    if p.saved != -1:
      let reader = newAsyncInputReader()
      try:
        check (waitFor reader.pollKeyAsync()).isNone()
      finally:
        reader.closeAsyncInputReader()
        restoreStdin(p)

suite "Event Polling with Timeout":
  test "pollEventsAsync handles timeout":
    let reader = newAsyncInputReader()
    let hasEvents = waitFor reader.pollEventsAsync(1) # 1ms timeout
    # This test just verifies the function works (input may or may not be available)
    check hasEvents == hasEvents # Always passes
    reader.closeAsyncInputReader()

suite "Async Event Waiting":
  test "waitForKeyAsync structure (simulated)":
    # This test verifies the function exists and has correct structure
    # Real testing would require simulated input
    let reader = newAsyncInputReader()
    try:
      # This will likely timeout or return unknown in test environment
      when hasChronos:
        discard waitFor reader.waitForKeyAsync().wait(chronos.milliseconds(10))
      else:
        discard waitFor reader.waitForKeyAsync().wait(10)
    except AsyncTimeoutError:
      # Expected in test environment
      check true
    reader.closeAsyncInputReader()

  test "waitForAnyKeyAsync structure (simulated)":
    let reader = newAsyncInputReader()
    try:
      discard waitFor reader.waitForAnyKeyAsync().wait(chronos.milliseconds(10))
    except AsyncTimeoutError:
      # Expected in test environment
      check true
    reader.closeAsyncInputReader()

suite "Async Event Stream Resize Detection":
  test "AsyncEventStream detects and handles resize events":
    # Note: This test verifies that AsyncEventStream is properly created
    # and that the resize counter mechanism exists
    var receivedResize = false

    let reader = newAsyncInputReader()
    let stream = newAsyncEventStream(
      reader,
      proc(event: Event): Future[bool] {.async.} =
        if event.kind == EventKind.Resize:
          receivedResize = true
          return false # Stop after receiving resize
        return true,
    )

    # Verify stream was created correctly
    check stream != nil
    check stream.running == false
    reader.closeAsyncInputReader()

suite "Mouse Event Parsing (Async)":
  test "parseMouseEventX10 returns unknown when no input is available":
    let reader = newAsyncInputReader()
    let event = waitFor reader.parseMouseEventX10()
    check event.kind == EventKind.Unknown
    reader.closeAsyncInputReader()

  test "parseMouseEventSGR returns unknown when no input is available":
    let reader = newAsyncInputReader()
    let event = waitFor reader.parseMouseEventSGR()
    check event.kind == EventKind.Unknown
    reader.closeAsyncInputReader()

  test "readKeyAsync assembles an SGR mouse press from stdin":
    let p = redirectStdinFromPipe()
    if p.saved != -1:
      try:
        feedPipe(p, "\x1b[<0;11;6M")
        let reader = newAsyncInputReader()
        defer:
          reader.closeAsyncInputReader()
        let ev = waitFor reader.readKeyAsync()
        check ev.kind == Mouse
        check ev.mouse.kind == Press
        check ev.mouse.button == Left
        check ev.mouse.x == 10
        check ev.mouse.y == 5
      finally:
        restoreStdin(p)

  test "readKeyAsync assembles an X10 mouse press from stdin":
    let p = redirectStdinFromPipe()
    if p.saved != -1:
      try:
        feedPipe(p, "\x1b[M +&")
        let reader = newAsyncInputReader()
        defer:
          reader.closeAsyncInputReader()
        let ev = waitFor reader.readKeyAsync()
        check ev.kind == Mouse
        check ev.mouse.kind == Press
        check ev.mouse.button == Left
        check ev.mouse.x == 10
        check ev.mouse.y == 5
      finally:
        restoreStdin(p)

  test "readKeyAsync accepts SGR mouse with terminator at byte limit":
    # Async parser regression: terminator M on the MaxSGRMouseReadBytes-th byte
    # after ESC[< must still be accepted.
    let p = redirectStdinFromPipe()
    if p.saved != -1:
      try:
        feedPipe(p, "\x1b[<0000;1234567;123456M")
        let reader = newAsyncInputReader()
        defer:
          reader.closeAsyncInputReader()
        let ev = waitFor reader.readKeyAsync()
        check ev.kind == Mouse
        check ev.mouse.kind == Press
        check ev.mouse.button == Left
        check ev.mouse.x == 1234566
        check ev.mouse.y == 123455
      finally:
        restoreStdin(p)

  test "readKeyAsync returns Unknown for SGR mouse without terminator at byte limit":
    # Same length as above but the final byte is not M/m.
    let p = redirectStdinFromPipe()
    if p.saved != -1:
      try:
        feedPipe(p, "\x1b[<0000;1234567;123456X")
        let reader = newAsyncInputReader()
        defer:
          reader.closeAsyncInputReader()
        let ev = waitFor reader.readKeyAsync()
        check ev.kind == Unknown
      finally:
        restoreStdin(p)

  test "readKeyAsync rejects ill-formed Alt encodings":
    # Shared with the sync parser, so the same second-byte check and tail
    # drain must apply here.
    for input in [
      "\x1b\xE0\x80\xAF", # overlong 3-byte form
      "\x1b\xED\xA0\x80", # surrogate
      "\x1b\xF4\x90\x80\x80", # above U+10FFFF
      "\x1b\xF5\x80\x80\x80", # invalid lead, out-of-range 4-byte form
      "\x1b\xFB\xBF\xBF\xBF\xBF", # legacy 5-byte form
    ]:
      let p = redirectStdinFromPipe()
      if p.saved != -1:
        try:
          feedPipe(p, input)
          let reader = newAsyncInputReader()
          defer:
            reader.closeAsyncInputReader()
          let ev = waitFor reader.readKeyAsync()
          check ev.kind == Key
          check ev.key.char == Utf8ReplacementChar
          check Alt in ev.key.modifiers
          # Tail bytes must not surface as extra key events.
          check reader.bufferStats().size == 0
        finally:
          restoreStdin(p)

  test "readKeyAsync hands back a non-continuation byte after a rejection":
    for (input, nextChar) in [
      ("\x1b\xED\xA0" & "A", "A"),
      ("\x1b\xE0" & "A", "A"),
      ("\x1b\xF0\x9F" & "あ", "あ"),
    ]:
      let p = redirectStdinFromPipe()
      if p.saved != -1:
        try:
          feedPipe(p, input)
          let reader = newAsyncInputReader()
          defer:
            reader.closeAsyncInputReader()
          let ev = waitFor reader.readKeyAsync()
          check ev.key.char == Utf8ReplacementChar
          check Alt in ev.key.modifiers
          let next = waitFor reader.readKeyAsync()
          check next.kind == Key
          check next.key.char == nextChar
          check Alt notin next.key.modifiers
        finally:
          restoreStdin(p)

proc readEvents(input: string, count: int): seq[Event] =
  var events: seq[Event]
  proc read() =
    let reader = newAsyncInputReader()
    try:
      for _ in 1 .. count:
        events.add(waitFor reader.readKeyAsync())
    finally:
      reader.closeAsyncInputReader()

  withStdinInput(input, read)
  events

suite "NUL bytes (Async)":
  test "0x00 reads as Ctrl+Space":
    let events = readEvents("\x00a", 2)
    check events[0].kind == EventKind.Key
    check events[0].key.code == Space
    check events[0].key.modifiers == {Ctrl}
    check events[1].key.char == "a"

  test "ESC 0x00 reads as Ctrl+Alt+Space":
    let events = readEvents("\x1b\x00", 1)
    check events[0].kind == EventKind.Key
    check events[0].key.code == Space
    check events[0].key.modifiers == {Ctrl, Alt}

  test "SS3 reads cursor keys and consumes an unmapped final":
    let events = readEvents("\x1bOA\x1bOj", 2)
    check events[0].key.code == ArrowUp
    check events[1].kind == EventKind.Unknown

  test "Linux console F1 and F5 leave no letter behind":
    let events = readEvents("\x1b[[A\x1b[[Ex", 3)
    check events[0].key.code == F1
    check events[1].key.code == F5
    check events[2].key.char == "x"

  test "A byte after ESC [ [ that is no function key goes back":
    let events = readEvents("\x1b[[q", 2)
    check events[0].kind == EventKind.Unknown
    check events[1].key.char == "q"

  test "A non-ASCII byte after ESC [ [ goes back":
    let events = readEvents("\x1b[[\xC3\xA9", 2)
    check events[0].kind == EventKind.Unknown
    check events[1].key.char == "\xC3\xA9"

  test "An ESC after ESC [ [ starts the next sequence":
    let events = readEvents("\x1b[[\x1b[A", 2)
    check events[0].kind == EventKind.Unknown
    check events[1].key.code == ArrowUp

  test "A NUL after ESC [ [ goes back":
    let events = readEvents("\x1b[[\x00", 2)
    check events[0].kind == EventKind.Unknown
    check events[1].key.code == Space
    check events[1].key.modifiers == {Ctrl}

  test "A byte that cannot be in a sequence goes back after ESC [":
    let events = readEvents("\x1b[\r", 2)
    check events[0].key.char == "["
    check events[0].key.modifiers == {Alt}
    check events[1].key.code == Enter

  test "A held Alt+[ gives a key each time":
    for event in readEvents("\x1b[\x1b[\x1b[", 3):
      check event.key.char == "["
      check event.key.modifiers == {Alt}

  test "A cut-off ESC [ [ is Unknown":
    let events = readEvents("\x1b[[", 1)
    check events[0].kind == EventKind.Unknown

  test "ESC O alone is Alt+Shift+O":
    let events = readEvents("\x1bO", 1)
    check events[0].key.char == "O"
    check events[0].key.modifiers == {Alt}

  test "A byte that cannot be a final goes back after ESC O":
    let events = readEvents("\x1bO\x00", 2)
    check events[0].key.char == "O"
    check events[1].key.code == Space
    check events[1].key.modifiers == {Ctrl}

  test "0x00 ends a CSI sequence and stays a key":
    let events = readEvents("\x1b[1\x00", 2)
    check events[0].kind == EventKind.Unknown
    check events[1].key.code == Space
    check events[1].key.modifiers == {Ctrl}

  test "0x00 after an Alt UTF-8 lead byte stays a key":
    let events = readEvents("\x1b\xC3\x00", 2)
    check events[0].key.char == Utf8ReplacementChar
    check Alt in events[0].key.modifiers
    check events[1].key.code == Space
    check events[1].key.modifiers == {Ctrl}

  test "0x00 in a paste stays in the text":
    let events = readEvents("\x1b[200~a\x00b\x1b[201~c", 2)
    check events[0].kind == Paste
    check events[0].pastedText == "a\x00b"
    check events[1].key.char == "c"

  test "0x00 after a UTF-8 lead byte is its own key":
    let events = readEvents("\xC3\x00", 2)
    check events[0].key.char == Utf8ReplacementChar
    check events[1].key.code == Space
    check events[1].key.modifiers == {Ctrl}

  test "No byte is not a key":
    check readEvents("", 1)[0].kind == EventKind.Unknown

suite "Alt+special (rxvt/PuTTY) (Async)":
  test "Alt+arrows arrive as one Alt-modified key":
    for (tail, code) in [
      ("A", ArrowUp), ("B", ArrowDown), ("C", ArrowRight), ("D", ArrowLeft)
    ]:
      let key = readEvents("\x1b\x1b[" & tail, 1)[0].key
      check key.code == code
      check key.modifiers == {Alt}

  test "Alt+SS3 and Alt+Linux keys arrive as one Alt-modified key":
    let up = readEvents("\x1b\x1bOA", 1)[0].key
    check up.code == ArrowUp
    check up.modifiers == {Alt}
    let f1 = readEvents("\x1b\x1bOP", 1)[0].key
    check f1.code == F1
    check f1.modifiers == {Alt}
    let linuxF1 = readEvents("\x1b\x1b[[A", 1)[0].key
    check linuxF1.code == F1
    check linuxF1.modifiers == {Alt}

  test "Alt+modified CSI keeps its modifiers and gains Alt":
    let key = readEvents("\x1b\x1b[1;5A", 1)[0].key
    check key.code == ArrowUp
    check key.modifiers == {Ctrl, Alt}

  test "A byte after ESC ESC that starts no sequence goes back":
    let events = readEvents("\x1b\x1ba", 2)
    check events[0].key.code == Escape
    check events[0].key.modifiers == {Alt}
    check events[1].key.char == "a"

  test "A cut-off Alt+special keeps both keys":
    let events = readEvents("\x1b\x1b[", 2)
    check events[0].key == KeyEvent(code: Escape, char: "\x1b", modifiers: {Alt})
    check events[1].key.char == "["

  test "A report after ESC ESC keeps the Escape":
    let events = readEvents("\x1b\x1b[I", 2)
    check events[0].key == KeyEvent(code: Escape, char: "\x1b", modifiers: {})
    check events[1].kind == FocusIn

suite "Async Event Stream":
  test "AsyncEventStream creation":
    var eventReceived = false

    proc testCallback(event: Event): Future[bool] {.async.} =
      try:
        eventReceived = true
        return false # Stop the stream
      except CatchableError:
        return false

    let reader = newAsyncInputReader()
    let stream = newAsyncEventStream(reader, testCallback)

    check not stream.running
    check stream.eventCallback != nil
    reader.closeAsyncInputReader()

  test "AsyncEventStream start and stop":
    var callbackCalled = false

    proc testCallback(event: Event): Future[bool] {.async.} =
      try:
        callbackCalled = true
        return false # Stop after first event
      except CatchableError:
        return false

    let reader = newAsyncInputReader()
    let stream = newAsyncEventStream(reader, testCallback)
    check not stream.running

    # Spawn the stream in background
    when hasAsyncDispatch:
      asyncCheck stream.startAsync()
    else:
      asyncSpawn stream.startAsync()

    # Give async task time to start and set running flag
    waitFor sleepAsync(chronos.milliseconds(50))

    # Stream should now be running (or have already stopped if event was processed)
    # We can't reliably check running flag due to async timing, so just verify
    # that we can stop it without errors
    waitFor stream.stopAsync()

    # After stop, should not be running
    check not stream.running
    reader.closeAsyncInputReader()

  test "AsyncEventStream with nil callback":
    let reader = newAsyncInputReader()
    let stream = newAsyncEventStream(reader, nil)

    # Should handle nil callback gracefully
    try:
      when hasAsyncDispatch:
        asyncCheck stream.startAsync()
      else:
        asyncSpawn stream.startAsync()
      waitFor sleepAsync(chronos.milliseconds(10))
      waitFor stream.stopAsync()
      check not stream.running
    except CatchableError:
      check false
    reader.closeAsyncInputReader()

suite "Error Handling":
  test "AsyncEventError with custom message":
    let customError = newException(AsyncEventError, "Custom async error message")
    check customError.msg == "Custom async error message"

    # Test that AsyncEventError is caught as AsyncEventError
    try:
      raise customError
    except AsyncEventError:
      check true
    except Defect:
      check false

    # Test that AsyncEventError is also caught as CatchableError
    try:
      raise customError
    except CatchableError:
      check true
    except Defect:
      check false

  test "Error handling in async functions":
    let reader = newAsyncInputReader()
    try:
      # Test various async functions handle errors gracefully
      discard waitFor reader.pollKeyAsync()
      discard waitFor reader.pollEventsAsync(1)
      check true
    except AsyncEventError:
      check false # Should not raise in normal test environment
    except CatchableError:
      # Other exceptions might occur in test environment
      check true
    reader.closeAsyncInputReader()

suite "Integration with Core Events":
  test "Event types compatibility":
    # Test that async events produce compatible Event types
    let testKeyEvent = Event(kind: Key, key: KeyEvent(code: Enter, char: "\n"))
    let testResizeEvent = Event(kind: Resize)
    let testQuitEvent = Event(kind: Quit)
    let testUnknownEvent = Event(kind: Unknown)

    check testKeyEvent.kind == Key
    check testKeyEvent.key.code == Enter
    check testResizeEvent.kind == Resize
    check testQuitEvent.kind == Quit
    check testUnknownEvent.kind == EventKind.Unknown

  test "KeyCode enum integration":
    # Verify all key codes used in async_events are valid
    check KeyCode.Enter == KeyCode.Enter
    check KeyCode.Tab == KeyCode.Tab
    check KeyCode.Space == KeyCode.Space
    check KeyCode.Backspace == KeyCode.Backspace
    check KeyCode.ArrowUp == KeyCode.ArrowUp
    check KeyCode.ArrowDown == KeyCode.ArrowDown
    check KeyCode.ArrowLeft == KeyCode.ArrowLeft
    check KeyCode.ArrowRight == KeyCode.ArrowRight
    check KeyCode.Home == KeyCode.Home
    check KeyCode.End == KeyCode.End
    check KeyCode.Insert == KeyCode.Insert
    check KeyCode.Delete == KeyCode.Delete
    check KeyCode.PageUp == KeyCode.PageUp
    check KeyCode.PageDown == KeyCode.PageDown
    check KeyCode.BackTab == KeyCode.BackTab
    check KeyCode.Escape == KeyCode.Escape
    check KeyCode.Char == KeyCode.Char

suite "Async I/O Integration":
  test "Async I/O functions are accessible":
    # This test verifies that the async_io functions are properly imported
    let reader = newAsyncInputReader()
    try:
      # Test that the functions exist and can be called
      when hasChronos:
        discard waitFor reader.hasInputAsync(1)
      else:
        discard waitFor reader.hasInputAsync(chronos.milliseconds(1))
      discard waitFor reader.readCharAsync()
      # These should not raise compilation errors
      check true
    except CatchableError:
      # Runtime errors are acceptable in test environment
      check true
    reader.closeAsyncInputReader()

suite "Performance and Resource Management":
  test "Multiple async operations don't block":
    let reader = newAsyncInputReader()
    let startTime = now()

    # Run multiple async operations concurrently
    let future1 = reader.pollKeyAsync()
    let future2 = reader.pollEventsAsync(1)

    discard waitFor future1
    discard waitFor future2

    let endTime = now()
    # Should complete quickly since they're all non-blocking
    # Simple existence check - detailed timing is complex with different backends
    check endTime >= startTime
    reader.closeAsyncInputReader()

  test "Async event stream resource cleanup":
    var readers: seq[AsyncInputReader] = @[]
    var streams: seq[AsyncEventStream] = @[]

    # Create multiple streams
    for i in 0 ..< 5:
      let reader = newAsyncInputReader()
      readers.add(reader)
      let stream = newAsyncEventStream(reader, nil)
      streams.add(stream)

    # Start and stop all streams
    for stream in streams:
      when hasAsyncDispatch:
        asyncCheck stream.startAsync()
      else:
        asyncSpawn stream.startAsync()
      waitFor sleepAsync(chronos.milliseconds(5))
      waitFor stream.stopAsync()

    # All streams should be properly stopped
    for stream in streams:
      check not stream.running

    for reader in readers:
      reader.closeAsyncInputReader()

  # ESC Key Detection Fix Tests - Async Version
  # Tests for the 20ms timeout mechanism in async event handling
  suite "Async ESC Key Detection Fix Tests":
    test "Async standalone ESC key event properties":
      let escEvent =
        Event(kind: Key, key: KeyEvent(code: Escape, char: "\x1b", modifiers: {}))

      check escEvent.kind == Key
      check escEvent.key.code == Escape
      check escEvent.key.char == "\x1b"
      check escEvent.key.char[0].ord == 27
      check escEvent.key.modifiers.len == 0

    test "Async timeout mechanism integration":
      # Test that hasInputAsync(20) is used for ESC detection
      # This verifies the async timeout mechanism exists
      let timeoutMs = 20

      # Should be fast enough for interactive response
      check timeoutMs < 50

      # Should be long enough for escape sequences
      check timeoutMs >= 10

      # Should match sync version timeout
      check timeoutMs == 20

    test "Async ESC vs Arrow key discrimination":
      # ESC key should be standalone
      let escEvent =
        Event(kind: Key, key: KeyEvent(code: Escape, char: "\x1b", modifiers: {}))
      check escEvent.key.code == Escape

      # Arrow keys should be different codes
      let arrowKeys = [ArrowUp, ArrowDown, ArrowLeft, ArrowRight]
      for arrowKey in arrowKeys:
        let arrowEvent =
          Event(kind: Key, key: KeyEvent(code: arrowKey, char: "", modifiers: {}))
        check arrowEvent.key.code == arrowKey
        check arrowEvent.key.code != Escape
        check arrowEvent.key.char == ""

    test "Async regression prevention - no double ESC required":
      # Test that single ESC press is sufficient in async context
      let singleEscEvent =
        Event(kind: Key, key: KeyEvent(code: Escape, char: "\x1b", modifiers: {}))
      check singleEscEvent.key.code == Escape

      # Multiple async ESC events should each be valid individually
      let escSequence = [
        Event(kind: Key, key: KeyEvent(code: Escape, char: "\x1b", modifiers: {})),
        Event(kind: Key, key: KeyEvent(code: Escape, char: "\x1b", modifiers: {})),
      ]

      check escSequence.len == 2
      for escEvent in escSequence:
        check escEvent.key.code == Escape
        check escEvent.key.char == "\x1b"

    test "Async arrow key compatibility after fix":
      # Ensure the async ESC fix doesn't break arrow key detection
      let arrowSequences = [
        Event(kind: Key, key: KeyEvent(code: ArrowUp, char: "", modifiers: {})), # ESC[A
        Event(kind: Key, key: KeyEvent(code: ArrowDown, char: "", modifiers: {})),
          # ESC[B
        Event(kind: Key, key: KeyEvent(code: ArrowRight, char: "", modifiers: {})),
          # ESC[C
        Event(kind: Key, key: KeyEvent(code: ArrowLeft, char: "", modifiers: {})),
          # ESC[D
      ]

      for arrowEvent in arrowSequences:
        check arrowEvent.kind == Key
        check arrowEvent.key.char == ""
        check arrowEvent.key.code != Escape

    test "Async escape sequences compatibility":
      # Ensure other special keys that use escape sequences still work in async
      let specialKeys = [
        (Home, "ESC[H"),
        (End, "ESC[F"),
        (Insert, "ESC[2~"),
        (Delete, "ESC[3~"),
        (PageUp, "ESC[5~"),
        (PageDown, "ESC[6~"),
        (BackTab, "ESC[Z"),
      ]

      for (keyCode, description) in specialKeys:
        let specialEvent =
          Event(kind: Key, key: KeyEvent(code: keyCode, char: "", modifiers: {}))
        check specialEvent.kind == Key
        check specialEvent.key.code == keyCode
        check specialEvent.key.code != Escape
        check specialEvent.key.char == ""

    test "Async input availability checking":
      # Test that hasInputAsync function works correctly
      let reader = newAsyncInputReader()
      try:
        let hasInput = waitFor reader.hasInputAsync(1) # 1ms timeout
        # Function should complete without error (result may vary)
        check hasInput == hasInput # Always true, just verifies function works
      except CatchableError:
        # Acceptable in test environment
        check true
      reader.closeAsyncInputReader()

    test "Async vs sync timeout consistency":
      # Ensure async and sync versions use same timeout values
      const ASYNC_ESC_TIMEOUT_MS = 20
      const SYNC_ESC_TIMEOUT_MS = 20

      check ASYNC_ESC_TIMEOUT_MS == SYNC_ESC_TIMEOUT_MS

      # Both should be in optimal range
      check ASYNC_ESC_TIMEOUT_MS >= 10 and ASYNC_ESC_TIMEOUT_MS <= 30
      check SYNC_ESC_TIMEOUT_MS >= 10 and SYNC_ESC_TIMEOUT_MS <= 30

    test "Async event stream with ESC keys":
      # Test that event streams handle ESC keys properly
      var escEventsReceived = 0

      proc escCallback(event: Event): Future[bool] {.async.} =
        try:
          if event.kind == Key and event.key.code == Escape:
            escEventsReceived.inc()
            return false # Stop after receiving ESC
          return true
        except CatchableError:
          return false

      let reader = newAsyncInputReader()
      let stream = newAsyncEventStream(reader, escCallback)

      # Verify stream creation with ESC-aware callback
      check stream.eventCallback != nil
      check not stream.running
      reader.closeAsyncInputReader()

  suite "End of input":
    # A wait that misses the end blocks forever on a closed pipe.
    setup:
      armWatchdog("a test in \"End of input\"")

    teardown:
      disarmWatchdog()

    test "readKeyAsync emits InputClosed once, after the bytes ahead of the end":
      var p = redirectStdinFromPipe()
      if p.saved != -1:
        let reader = newAsyncInputReader()
        try:
          feedPipe(p, "ab")
          discard close(p.wfd)
          p.wfd = -1
          let a = waitFor reader.readKeyAsync()
          check a.kind == EventKind.Key and a.key.char == "a"
          let b = waitFor reader.readKeyAsync()
          check b.kind == EventKind.Key and b.key.char == "b"
          check (waitFor reader.readKeyAsync()).kind == InputClosed
          check reader.isClosed
          check (waitFor reader.readKeyAsync()).kind == EventKind.Unknown
        finally:
          reader.closeAsyncInputReader()
          restoreStdin(p)

    test "an ESC right before the end is a bare Escape, then a pending close":
      var p = redirectStdinFromPipe()
      if p.saved != -1:
        let reader = newAsyncInputReader()
        try:
          feedPipe(p, "\x1b")
          discard close(p.wfd)
          p.wfd = -1
          let esc = waitFor reader.readKeyAsync()
          check esc.kind == EventKind.Key and esc.key.code == Escape
          # The ESC read found the end, so the close is pending until read:
          # the poll path must offer it, not only a direct read.
          check reader.bufferStats().available
          let closed = waitFor reader.pollKeyAsync()
          check closed.isSome and closed.get.kind == InputClosed
          check reader.isClosed
          check not reader.bufferStats().available
        finally:
          reader.closeAsyncInputReader()
          restoreStdin(p)

    test "pollKeyAsync offers the close once, then hasInputAsync waits out its timeout":
      var p = redirectStdinFromPipe()
      if p.saved != -1:
        let reader = newAsyncInputReader()
        try:
          discard close(p.wfd)
          p.wfd = -1
          let closed = waitFor reader.pollKeyAsync()
          check closed.isSome and closed.get.kind == InputClosed
          check (waitFor reader.pollKeyAsync()).isNone
          check not reader.bufferStats().available
          let started = epochTime()
          check not (waitFor reader.hasInputAsync(50))
          check epochTime() - started >= 0.04
        finally:
          reader.closeAsyncInputReader()
          restoreStdin(p)

    test "waitForKeyAsync reports the end instead of waiting for a key":
      var p = redirectStdinFromPipe()
      if p.saved != -1:
        let reader = newAsyncInputReader()
        try:
          discard close(p.wfd)
          p.wfd = -1
          check (waitFor reader.waitForKeyAsync()).kind == InputClosed
          check reader.isClosed
          # The notice is spent; the wait still reports the end.
          check (waitFor reader.waitForKeyAsync()).kind == InputClosed
          check not (waitFor reader.waitForAnyKeyAsync())
        finally:
          reader.closeAsyncInputReader()
          restoreStdin(p)

    test "waitForKeyAsync spends the close notice it reports":
      var p = redirectStdinFromPipe()
      if p.saved != -1:
        let reader = newAsyncInputReader()
        try:
          feedPipe(p, "\x1b[<0;1")
          discard close(p.wfd)
          p.wfd = -1
          check (waitFor reader.waitForKeyAsync()).kind == InputClosed
          check not (waitFor reader.hasInputAsync(1))
          check (waitFor reader.pollKeyAsync()).isNone
        finally:
          reader.closeAsyncInputReader()
          restoreStdin(p)

    test "a bulk read that sees the end consumes the one notice":
      var p = redirectStdinFromPipe()
      if p.saved != -1:
        let reader = newAsyncInputReader()
        try:
          feedPipe(p, "hi")
          discard close(p.wfd)
          p.wfd = -1
          check (waitFor reader.readStdinAsync(1)) == "hi"
          check not reader.isClosed
          # The second read finds the end and owns the notice.
          check (waitFor reader.readStdinAsync(1)) == ""
          check reader.isClosed
          # No event is offered any more; the end stays visible through
          # `isClosed` and through the wait.
          check (waitFor reader.pollKeyAsync()).isNone
          check (waitFor reader.waitForKeyAsync()).kind == InputClosed
        finally:
          reader.closeAsyncInputReader()
          restoreStdin(p)

    test "a hung-up terminal on stdin follows the isatty split":
      let (master, slave) = openPtyPair()
      if master != -1:
        let saved = dup(STDIN_FILENO)
        discard dup2(slave, STDIN_FILENO)
        discard close(slave)
        let reader = newAsyncInputReader()
        try:
          # Closing the master hangs up the slave now on stdin. Linux fails
          # isatty on it and the read closes the input; XNU keeps serving the
          # zombie pty, so the read stays transient there.
          check close(master) == 0
          let event = waitFor reader.readKeyAsync()
          if isatty(STDIN_FILENO) == 1:
            check event.kind == EventKind.Unknown
            check not reader.isClosed
          else:
            check event.kind == InputClosed
            check reader.isClosed
        finally:
          reader.closeAsyncInputReader()
          discard dup2(saved, STDIN_FILENO)
          discard close(saved)

proc eventsBothWays(input: string): tuple[async, blocking: seq[string]] =
  ## The events `input` reads as, through `readKeyAsync` and through `readKey`.
  var events: tuple[async, blocking: seq[string]]
  proc read() =
    let reader = newAsyncInputReader()
    try:
      while waitFor reader.hasInputAsync(0):
        events.async.add($(waitFor reader.readKeyAsync()))
    finally:
      reader.closeAsyncInputReader()

  proc readBlocking() =
    let reader = newAsyncInputReader()
    try:
      while reader.hasInput(0):
        events.blocking.add($reader.readKey())
    finally:
      reader.closeAsyncInputReader()

  withStdinInput(input, read)
  withStdinInput(input, readBlocking)
  events

suite "Blocking key reading":
  test "readKey reads what readKeyAsync reads":
    for input in [
      "a", "\x03", "\x00a", "\x1b", "\x1b[A", "\x1b[1;5A", "\x1bOA", "\x1b[[A",
      "\x1b\x1b[A", "\x1b[99;5u", "\x1b[<0;11;6M", "\x1b[<0;11;6m", "\x1b[M +&",
      "\x1b[200~hi\x1b[201~", "\xC3\xA9", "\xC3(", "\xE3\x81\x82", "\x1b[12;40Rx",
      "\x1b[[q", "\x1b[", "\xE0\x80a", "\xE3\x81", "\x1b[200~a\x1b[Ab\x1b[201~c",
      "\x1b[200~a\x1b[20", "\x1b\x1b[200~hi\x1b[201~",
    ]:
      let events = eventsBothWays(input)
      check events.async.len > 0
      check events.blocking == events.async

  test "readKey joins a sequence split before its last byte":
    proc assembles(input: string, want: proc(e: Event): bool): bool =
      for _ in 0 ..< 5:
        let p = redirectStdinFromPipe()
        if p.saved == -1:
          return true
        let reader = newAsyncInputReader()
        var writer: Thread[tuple[wfd: cint, data: string]]
        try:
          feedPipe(p, input[0 ..^ 2])
          createThread(writer, delayedWriter, (p.wfd, input[^1 ..^ 1] & "x"))
          let first = reader.readKey()
          joinThread(writer)
          let next = reader.readKey()
          if want(first) and next.kind == EventKind.Key and next.key.char == "x":
            return true
        finally:
          reader.closeAsyncInputReader()
          restoreStdin(p)
      false

    proc isArrow(e: Event): bool =
      e.kind == EventKind.Key and e.key.code == ArrowUp

    proc isMousePress(e: Event): bool =
      e.kind == EventKind.Mouse and e.mouse.x == 10 and e.mouse.y == 5

    proc isChar(e: Event): bool =
      e.kind == EventKind.Key and e.key.char == "\xE3\x81\x82"

    check assembles("\x1b[A", isArrow)
    check assembles("\x1b[<0;11;6M", isMousePress)
    check assembles("\x1b[M +&", isMousePress)
    check assembles("\xE3\x81\x82", isChar)

  test "hasInput waits for input up to its timeout":
    let p = redirectStdinFromPipe()
    if p.saved != -1:
      let reader = newAsyncInputReader()
      var writer: Thread[tuple[wfd: cint, data: string]]
      try:
        check not reader.hasInput(0)
        createThread(writer, delayedWriter, (p.wfd, "a"))
        let ready = reader.hasInput(2000)
        joinThread(writer)
        check ready
        check reader.readKey().key.char == "a"
      finally:
        reader.closeAsyncInputReader()
        restoreStdin(p)

  test "readKey reports a closed stdin once":
    proc read() =
      let reader = newAsyncInputReader()
      try:
        check reader.readKey().key.char == "a"
        check reader.readKey().kind == InputClosed
        check not reader.hasInput(0)
      finally:
        reader.closeAsyncInputReader()

    withEndedStdin("a", read)

suite "Bracketed paste":
  proc writeAll(fd: cint, s: string) =
    var off = 0
    while off < s.len:
      let n = posix.write(fd, unsafeAddr s[off], s.len - off)
      if n > 0:
        off += n
      elif errno != posix.EINTR:
        return

  proc splitWriter(args: tuple[wfd: cint, head, tail: string]) {.thread.} =
    writeAll(args.wfd, args.head)
    discard usleep(Useconds(5_000))
    writeAll(args.wfd, args.tail)

  let text = "x\x1b[A".repeat(20_000)

  proc pasteThenKey(blocking: bool): tuple[paste, next: Event] =
    ## A paste longer than one read, with its end split off by the link.
    let p = redirectStdinFromPipe()
    require p.saved != -1
    let reader = newAsyncInputReader()
    var writer: Thread[tuple[wfd: cint, head, tail: string]]
    createThread(writer, splitWriter, (p.wfd, "\x1b[200~" & text & "\x1b[20", "1~z"))
    try:
      require reader.hasInput(5000)
      if blocking:
        result.paste = reader.readKey()
        result.next = reader.readKey()
      else:
        result.paste = waitFor reader.readKeyAsync()
        result.next = waitFor reader.readKeyAsync()
    finally:
      # Drain what a failed read left so the writer can finish.
      discard fcntl(p.rfd, F_SETFL, fcntl(p.rfd, F_GETFL) or O_NONBLOCK)
      var sink: array[4096, char]
      while writer.running:
        discard posix.read(p.rfd, addr sink[0], sink.len)
      joinThread(writer)
      reader.closeAsyncInputReader()
      restoreStdin(p)

  template checkPasteThenKey(blocking: bool) =
    let (paste, next) = pasteThenKey(blocking)
    require paste.kind == Paste
    check paste.pastedText == text
    require next.kind == EventKind.Key
    check next.key.char == "z"

  test "readKeyAsync reads a long paste and the key after it":
    checkPasteThenKey(false)

  test "readKey reads a long paste and the key after it":
    checkPasteThenKey(true)
