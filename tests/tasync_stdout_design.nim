## Regression tests for the stdout driver and terminal handover design.
import std/[unittest, posix, strutils]
from std/times import epochTime
import ../celina/async/async_backend
import ../celina/async/async_terminal
import ../celina/async/async_io {.all.}
import ../celina/core/terminal_common
import ./stdout_capture

suite "Async stdout design":
  test "enabling raw mode while suspended does not survive resume":
    var output: string
    let ran = withRawPty(
      20,
      10,
      output,
      proc(master: cint) =
        let terminal = newAsyncTerminal()
        waitFor terminal.suspendAsync()
        terminal.enableRawMode()
        let during = terminal.rawMode
        waitFor terminal.resumeAsync()
        check during
        check not terminal.rawMode
      ,
    )
    if not ran:
      skip()

  test "blocking writes on a full pipe stop within the wait budget":
    var fds: array[2, cint]
    require pipe(fds) == 0
    stdout.flushFile()
    let saved = dup(STDOUT_FILENO)
    try:
      discard dup2(fds[1], STDOUT_FILENO)
      discard fcntl(STDOUT_FILENO, F_SETFL, fcntl(STDOUT_FILENO, F_GETFL) or O_NONBLOCK)
      var filler = newString(65536)
      while posix.write(STDOUT_FILENO, addr filler[0], filler.len.cint) > 0:
        discard
      discard
        fcntl(STDOUT_FILENO, F_SETFL, fcntl(STDOUT_FILENO, F_GETFL) and not O_NONBLOCK)
      let start = epochTime()
      let n = writeAllBlocking(
        STDOUT_FILENO, "x", maxBlockedWaits = 2, makeNonBlocking = true
      )
      let elapsed = epochTime() - start
      check n == 0
      check elapsed < 1.0
      check (fcntl(STDOUT_FILENO, F_GETFL) and O_NONBLOCK) == 0
    finally:
      discard dup2(saved, STDOUT_FILENO)
      discard close(saved)
      discard close(fds[0])
      discard close(fds[1])

  test "a blocking mode switch does not write while stdout is locked":
    let terminal = newAsyncTerminal()
    let output = captureStdout(
      proc() =
        check tryAcquireStdoutLockImmediate()
        try:
          terminal.enableMouse()
        finally:
          releaseStdoutLock()
    )
    check output.len == 0
    check not terminal.mouseEnabled
    let retried = captureStdout(
      proc() =
        terminal.enableMouse()
    )
    check enableMouseMode(MouseSGR) in retried
    check terminal.mouseEnabled
