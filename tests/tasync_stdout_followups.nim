## Regression tests for the stdout driver and inline placement state.
import std/[atomics, unittest, posix, importutils, strutils, options]
from std/os import sleep

import ../celina/async/async_backend
import ../celina/async/async_app {.all.}
import ../celina/async/async_terminal {.all.}
import ../celina/async/async_io {.all.}
from ../celina/async/async_buffer import newAsyncBuffer
import
  ../celina/core/
    [events, config, geometry, screen_state, buffer, colors, terminal_common]
from ../celina/core/tick_common import initResizeState
from ../celina/core/output_stream import streamFd, writeStream, sendPendingReset, swNone
import ./stdout_capture

when hasAsyncSupport:
  privateAccess(AsyncApp)
  privateAccess(AsyncTerminal)

  proc drainLater(fd: cint) {.thread.} =
    sleep(200)
    var buf {.global.}: array[65536, char]
    discard posix.read(fd, addr buf[0], buf.len)

  var draining: Atomic[bool]

  proc drainUntilStopped(fd: cint) {.thread.} =
    sleep(200)
    var buf {.global.}: array[4096, char]
    var p = TPollfd(fd: fd, events: POLLIN)
    while draining.load:
      if posix.poll(addr p, 1, 10) > 0:
        discard posix.read(fd, addr buf[0], buf.len)

  proc settleWith(fut: FutureBase, master: cint, output: var string) =
    ## Drain the terminal until `fut` is done.
    for _ in 0 ..< 400:
      drainPty(master, output)
      if fut.finished:
        break
      waitFor sleepMs(5)
    drainPty(master, output)

  suite "Async stdout followups":
    test "only a write that asks for it gives up on a blocking stdout":
      var fds: array[2, cint]
      require pipe(fds) == 0
      stdout.flushFile()
      let saved = dup(STDOUT_FILENO)
      var gaveUp, waited = -1
      try:
        discard dup2(fds[1], STDOUT_FILENO)
        let flags = fcntl(STDOUT_FILENO, F_GETFL)
        discard fcntl(STDOUT_FILENO, F_SETFL, flags or O_NONBLOCK)
        var filler = newString(4096)
        while posix.write(STDOUT_FILENO, addr filler[0], filler.len) > 0:
          discard
        discard fcntl(STDOUT_FILENO, F_SETFL, flags)
        gaveUp = writeStream("x", {}, maxBlockedWaits = 2, makeNonBlocking = true)
        var drainer: Thread[cint]
        createThread(drainer, drainLater, fds[0])
        # The sync terminal's write.
        waited = writeStream("x", {}, maxBlockedWaits = 2)
        joinThread(drainer)
      finally:
        discard dup2(saved, STDOUT_FILENO)
        for fd in [saved, fds[0], fds[1]]:
          discard close(fd)
      check gaveUp == 0
      check waited == 1

    test "app frames and clears write nothing while the terminal is lent":
      let terminal = newAsyncTerminal()
      let buf = newAsyncBuffer(rect(0, 0, 4, 1))
      var outcome = swNone
      var blocking, raised = false
      discard captureStdout(
        proc() =
          waitFor terminal.suspendAsync()
      )
      let output = captureStdout(
        proc() =
          outcome = waitFor terminal.presentWithCursorAdoptAsync(buf, 0, 0, false)
          blocking = terminal.presentWithCursorAdopt(buf, 0, 0, false).isSome
          try:
            waitFor terminal.clearScreenAsync()
          except IOError:
            raised = true
      )
      check output == ""
      check outcome == swNone
      check not blocking
      check raised

    test "a suspend during the last resize keeps the last frame off the screen":
      let app = newAsyncApp(
        AppConfig(targetFps: 60).withViewport(Viewport(kind: vkInline, height: 2))
      )
      app.onRenderAsync proc(buffer: var Buffer, app: AsyncApp) =
        buffer.setString(0, 0, "LASTFRAME", defaultStyle())
      app.resizeOwed = true
      let output = captureStdout(
        proc() =
          check tryAcquireStdoutLockImmediate()
          let last = app.drawLastFrameAsync()
          let suspend = app.suspendAsync()
          releaseStdoutLock()
          waitFor last
          waitFor suspend
      )
      check "LASTFRAME" notin output
      check app.terminal.isSuspended

    test "a cleanup during an inline resize does not fail the run":
      var output: string
      var raised, running = false
      let ran = withRawPty(
        20,
        10,
        output,
        proc(master: cint) =
          let app = newAsyncApp(
            AppConfig(targetFps: 60).withViewport(Viewport(kind: vkInline, height: 2))
          )
          app.inputReader = newAsyncInputReader()
          typeInto(master, "\e[1;1R")
          waitFor app.setupAsync()
          app.state.resizeState = initResizeState(20, 10)
          resizePty(master, 25, 12)
          armWatchdog("a cleanup during an inline resize", 20000)
          let tick = app.tickAsync() # waits for the cursor reply
          app.restoreTerminal()
          app.quit()
          typeInto(master, "\e[1;1R")
          try:
            running = waitFor tick
          except IOError:
            raised = true
          disarmWatchdog()
          app.inputReader.closeAsyncInputReader()
          app.inputReader = nil,
      )
      if not ran:
        skip()
      else:
        check not raised
        check not running

    test "a late switch of the alternate screen redraws in full":
      let terminal = newAsyncTerminal()
      var frame = newBuffer(rect(0, 0, 8, 1))
      frame.setString(0, 0, "content", defaultStyle())
      var late, after: string
      discard captureStdout(
        proc() =
          terminal.enableAlternateScreen()
          check tryAcquireStdoutLockImmediate()
          terminal.disableAlternateScreen()
          releaseStdoutLock()
          waitFor terminal.drawAsync(frame)
      )
      late = captureStdout(
        proc() =
          waitFor terminal.settleOwedAsync()
      )
      after = captureStdout(
        proc() =
          waitFor terminal.drawAsync(frame)
      )
      check AlternateScreenExit in late
      check "content" in after

    test "a blocking restore ends a frame that waits mid-write":
      for emergency in [false, true]:
        var output: string
        var waiting, finished = false
        let ran = withRawPty(
          20,
          10,
          output,
          proc(master: cint) =
            let terminal = newAsyncTerminal()
            waitFor terminal.enableAlternateScreenAsync()
            var frame = newBuffer(300, 300) # larger than the pty buffer
            for y in 0 ..< 300:
              for x in 0 ..< 300:
                frame[x, y] = cell("Q")
            armWatchdog("a restore during a frame", 20000)
            let draw = terminal.drawWithCursorAsync(frame, 0, 0, false)
            waitFor sleepMs(20)
            waiting = not draw.finished
            drainPty(master, output)
            if emergency:
              terminal.emergencyRestore()
            else:
              terminal.cleanup()
            for _ in 0 ..< 200:
              drainPty(master, output)
              if draw.finished:
                break
              waitFor sleepMs(5)
            finished = draw.finished
            disarmWatchdog(),
        )
        if not ran:
          skip()
        else:
          check waiting
          check finished
          let exit = output.find(AlternateScreenExit)
          check exit != -1
          check "Q" in output[0 ..< max(exit, 0)]
          check "Q" notin output[max(exit, 0) .. ^1]

    test "a blocking restore during a stalled resize does not fail the run":
      var output: string
      var waiting, finished = false
      var error = ""
      let ran = withRawPty(
        20,
        10,
        output,
        proc(master: cint) =
          let app = newAsyncApp(AppConfig(alternateScreen: true, targetFps: 60))
          app.inputReader = newAsyncInputReader()
          waitFor app.setupAsync()
          app.state.resizeState = initResizeState(20, 10)
          resizePty(master, 25, 12)
          stallPty()
          armWatchdog("a restore during a stalled resize", 20000)
          let tick = app.tickAsync()
          waitFor sleepMs(20)
          waiting = not tick.finished
          app.restoreTerminal()
          app.quit()
          settleWith(tick, master, output)
          finished = tick.finished
          if tick.failed:
            error = $tick.error.name & ": " & tick.error.msg
          disarmWatchdog()
          app.inputReader.closeAsyncInputReader()
          app.inputReader = nil,
      )
      if not ran:
        skip()
      else:
        check waiting
        check finished
        check error == ""

    test "a blocking restore ends a cursor query that waits for the terminal":
      var output: string
      var waiting, aborted = false
      let ran = withRawPty(
        20,
        10,
        output,
        proc(master: cint) =
          let terminal = newAsyncTerminal()
          let reader = newAsyncInputReader()
          discard waitFor writeStdoutAsync("one")
          stallPty()
          armWatchdog("a restore during a cursor query", 20000)
          let query = reader.queryCursorPositionOrRaiseAsync(50)
          waitFor sleepMs(20)
          waiting = not query.finished
          terminal.cleanup()
          settleWith(query, master, output)
          aborted = query.failed and query.error of TerminalAbortedError
          disarmWatchdog()
          reader.closeAsyncInputReader(),
      )
      if not ran:
        skip()
      else:
        check waiting
        check aborted
        check CursorPositionQuerySeq notin output

    test "nothing goes out once the terminal is gone while waiting for the lock":
      for lend in [false, true]:
        for resize in [false, true]:
          var output: string
          var aborted = false
          let ran = withRawPty(
            20,
            10,
            output,
            proc(master: cint) =
              let terminal = newAsyncTerminal()
              let reader = newAsyncInputReader()
              terminal.inlineHeight = 2
              terminal.cursorReplies = true
              check tryAcquireStdoutLockImmediate()
              armWatchdog("a write behind the lock", 20000)
              let waiting =
                if resize:
                  terminal.reanchorInlineAsync(reader)
                else:
                  terminal.clearScreenAsync()
              if lend:
                terminal.owner = TerminalOwner.toOther
              else:
                terminal.cleanup()
              releaseStdoutLock()
              settleWith(waiting, master, output)
              aborted = waiting.failed and waiting.error of TerminalAbortedError
              disarmWatchdog()
              reader.closeAsyncInputReader(),
          )
          if not ran:
            skip()
          else:
            checkpoint "lend " & $lend & ", resize " & $resize
            check aborted
            check CursorPositionQuerySeq notin output
            check "\e[2J" notin output

    test "a blocking write leaves the fd of a waiting async write open":
      var output: string
      let ran = withRawPty(
        20,
        10,
        output,
        proc(master: cint) =
          discard waitFor writeStdoutAsync("one")
          let own = streamFd()
          check own > 2
          let saved = dup(STDOUT_FILENO)
          let devNull = posix.open("/dev/null", O_WRONLY)
          discard dup2(devNull, STDOUT_FILENO)
          discard close(devNull)
          try:
            check sendPendingReset()
            check streamFd() == STDOUT_FILENO
            check fcntl(own, F_GETFD) != -1
          finally:
            discard dup2(saved, STDOUT_FILENO)
            discard close(saved),
      )
      if not ran:
        skip()

    test "a pending inline anchor is dropped when the terminal width changes":
      let terminal = newAsyncTerminal()
      terminal.size = size(80, 20)
      terminal.inlineHeight = 5
      terminal.pendingInlineAnchor =
        InlineAnchor(origin: 7, height: 5, lines: 2, cursorRow: 4)
      terminal.pendingInlineLines = 2
      terminal.pendingInlineTermSize = terminal.size
      terminal.hasPendingInline = true
      terminal.size = size(60, 20)
      discard captureStdout(
        proc() =
          waitFor terminal.reanchorInlineAsync(nil)
      )
      check terminal.screen.originRow == 15
      check not terminal.hasPendingInline

    test "a pending inline anchor is dropped when the terminal height changes":
      let saved = dup(STDOUT_FILENO)
      let devNull = posix.open("/dev/null", O_WRONLY)
      require saved >= 0 and devNull >= 0
      var origin = -1
      var pending = true
      try:
        discard dup2(devNull, STDOUT_FILENO)
        discard close(devNull)
        let terminal = newAsyncTerminal()
        terminal.size = size(80, 20)
        terminal.inlineHeight = 5
        terminal.pendingInlineAnchor =
          InlineAnchor(origin: 15, height: 5, lines: 2, cursorRow: 4)
        terminal.pendingInlineLines = 2
        terminal.pendingInlineTermSize = size(80, 20)
        terminal.hasPendingInline = true
        terminal.size = size(80, 30)
        waitFor terminal.reanchorInlineAsync(nil)
        origin = terminal.screen.originRow
        pending = terminal.hasPendingInline
      finally:
        discard dup2(saved, STDOUT_FILENO)
        discard close(saved)
      check origin == 25
      check not pending

    test "turnOnInTurn rejects raw mode":
      let terminal = newAsyncTerminal()
      expect ValueError:
        waitFor terminal.turnOnInTurn(tmRawMode)

    test "a resize during suspend is still reported once":
      var output: string
      let ran = withRawPty(
        20,
        10,
        output,
        proc(master: cint) =
          let app = newAsyncApp(
            AppConfig(
              alternateScreen: false,
              rawMode: false,
              mouseCapture: false,
              bracketedPaste: false,
              focusEvents: false,
              targetFps: 60,
            )
          )
          app.inputReader = newAsyncInputReader()
          var resizes = 0
          app.onEventAsync(
            proc(event: Event): Future[EventResult] {.async.} =
              if event.kind == Resize:
                inc resizes
              return erContinue
          )
          app.state.resizeState = initResizeState(20, 10)
          resizePty(master, 25, 12)
          armWatchdog("a resize during suspend", 20000)
          let tick = app.tickAsync()
          let suspend = app.suspendAsync()
          discard waitFor tick
          waitFor suspend
          waitFor app.resumeAsync()
          discard waitFor app.tickAsync()
          disarmWatchdog()
          app.inputReader.closeAsyncInputReader()
          app.inputReader = nil
          check resizes == 1
        ,
      )
      if not ran:
        skip()

    test "closing stdout drops the own tty description":
      var output: string
      let ran = withRawPty(
        20,
        10,
        output,
        proc(master: cint) =
          discard waitFor writeStdoutAsync("one")
          let own = streamFd()
          check own > 2
          let saved = dup(STDOUT_FILENO)
          check saved >= 0
          discard close(STDOUT_FILENO)
          try:
            check waitFor(writeStdoutAsync("x")) == 0
            check fcntl(own, F_GETFD) == -1
          finally:
            discard dup2(saved, STDOUT_FILENO)
            discard close(saved),
      )
      if not ran:
        skip()

    test "a low-numbered own tty description is close-on-exec":
      var output: string
      let ran = withRawPty(
        20,
        10,
        output,
        proc(master: cint) =
          discard close(STDIN_FILENO)
          discard waitFor writeStdoutAsync("x")
          let own = streamFd()
          check own > 2
          check (fcntl(own, F_GETFD) and FD_CLOEXEC) != 0
          check fcntl(STDIN_FILENO, F_GETFD) == -1
        ,
      )
      if not ran:
        skip()

    test "an aborted terminal write is not a stalled write":
      let e = newException(TerminalAbortedError, "aborted")
      check not (e of StdoutStalledError)
      check e of IOError

    test "a sync write waits on a stalled tty after an async write":
      var output: string
      var waited = -1
      let ran = withRawPty(
        20,
        10,
        output,
        proc(master: cint) =
          discard waitFor writeStdoutAsync("one")
          doAssert streamFd() != STDOUT_FILENO
          stallPty()
          armWatchdog("a sync write on a stalled tty", 20000)
          var drainer: Thread[cint]
          draining.store(true)
          createThread(drainer, drainUntilStopped, master)
          waited = writeStream("x", {}, maxBlockedWaits = 2)
          draining.store(false)
          joinThread(drainer)
          disarmWatchdog(),
      )
      if not ran:
        skip()
      else:
        check waited == 1

    test "a blocking enable during a cleanup is dropped":
      let terminal = newAsyncTerminal()
      var raised = false
      let output = captureStdout(
        proc() =
          check tryAcquireStdoutLockImmediate()
          let cleanup = terminal.cleanupAsync()
          releaseStdoutLock()
          doAssert not cleanup.finished
          terminal.enableMouse()
          terminal.enableRawMode()
          try:
            terminal.enableAlternateScreen()
          except IOError:
            raised = true
          waitFor cleanup
          waitFor terminal.suspendAsync()
          waitFor terminal.resumeAsync()
          waitFor terminal.settleOwedAsync()
      )
      check raised
      check enableMouseMode(MouseSGR) notin output
      check AlternateScreenEnter notin output
      check not terminal.mouseEnabled
      check not terminal.rawModeEnabled

    test "leaving the alternate screen during a resume does not fail it":
      let terminal = newAsyncTerminal()
      discard captureStdout(
        proc() =
          waitFor terminal.enableAlternateScreenAsync()
          waitFor terminal.enableMouseAsync()
          waitFor terminal.suspendAsync()
          check tryAcquireStdoutLockImmediate()
          let resume = terminal.resumeAsync()
          terminal.disableAlternateScreen()
          releaseStdoutLock()
          waitFor resume
      )
      check not terminal.isSuspended
      check not terminal.alternateScreen
      check terminal.mouseEnabled

    test "a blocking switch wins over an async one that waited for its turn":
      let terminal = newAsyncTerminal()
      var raised = false
      discard captureStdout(
        proc() =
          waitFor terminal.enableFocusEventsAsync()
          waitFor terminal.suspendAsync()
          let resume = terminal.resumeAsync()
          let mouse = terminal.enableMouseAsync()
          let focus = terminal.disableFocusEventsAsync()
          let screen = terminal.enableAlternateScreenAsync()
          check not mouse.finished
          terminal.disableMouse()
          terminal.enableFocusEvents()
          terminal.disableAlternateScreen()
          waitFor resume
          waitFor mouse
          waitFor focus
          try:
            waitFor screen
          except IOError:
            raised = true
      )
      check not terminal.mouseEnabled
      check terminal.focusEventsEnabled
      check not terminal.alternateScreen
      check raised

    test "a setup after a suspend forgets the modes from before it":
      let app = newAsyncApp(
        AppConfig(
          alternateScreen: false, rawMode: false, mouseCapture: false, targetFps: 60
        )
      )
      let terminal = newAsyncTerminal()
      var mouse = false
      discard captureStdout(
        proc() =
          app.enableMouse()
          waitFor app.suspendAsync()
          waitFor app.setupAsync()
          waitFor app.suspendAsync()
          waitFor app.resumeAsync()

          terminal.enableMouse()
          waitFor terminal.suspendAsync()
          waitFor terminal.setupAsync()
          waitFor terminal.suspendAsync()
          waitFor terminal.resumeAsync()
          mouse = terminal.mouseEnabled
          waitFor terminal.cleanupAsync()
      )
      check not app.terminal.mouseEnabled
      check not mouse

    when hasChronos:
      test "a cancelled withSuspendAsync that never started does not wait":
        let app = newAsyncApp(AppConfig(targetFps: 60))
        let bodyRan = new(bool)
        var ended = false
        proc shell(app: AsyncApp, bodyRan: ref bool) {.async.} =
          app.withSuspendAsync:
            bodyRan[] = true

        discard captureStdout(
          proc() =
            check tryAcquireStdoutLockImmediate()
            let enable = app.terminal.enableMouseAsync()
            let task = shell(app, bodyRan)
            task.cancelSoon()
            waitFor sleepMs(20)
            ended = task.finished
            releaseStdoutLock()
            waitFor enable
            waitFor task.cancelAndWait()
        )
        check ended
        check not bodyRan[]
        check app.terminal.mouseEnabled
        check not app.isSuspended

      test "a cancelled enable that sent nothing leaves nothing to undo":
        var output: string
        let ran = withRawPty(
          20,
          10,
          output,
          proc(master: cint) =
            let terminal = newAsyncTerminal()
            stallPty()
            armWatchdog("a cancelled enable", 20000)
            let enable = terminal.enableAlternateScreenAsync()
            waitFor sleepMs(20)
            waitFor enable.cancelAndWait()
            drainPty(master, output)
            waitFor terminal.cleanupAsync()
            disarmWatchdog(),
        )
        if not ran:
          skip()
        else:
          check AlternateScreenExit notin output

      test "a cancelled withSuspendAsync puts the app back":
        var output: string
        var bodyRan, cancelled = false
        let ran = withRawPty(
          20,
          10,
          output,
          proc(master: cint) =
            let app = newAsyncApp(AppConfig(targetFps: 60))
            waitFor app.terminal.enableMouseAsync()
            waitFor app.terminal.enableFocusEventsAsync()
            app.terminal.enableRawMode()
            stallPty()
            armWatchdog("a cancelled withSuspendAsync", 30000)
            proc shell() {.async.} =
              app.withSuspendAsync:
                bodyRan = true

            let task = shell()
            waitFor sleepMs(20)
            task.cancelSoon()
            waitFor sleepMs(20)
            drainPty(master, output)
            try:
              waitFor task
            except CancelledError:
              cancelled = true
            disarmWatchdog()
            drainPty(master, output)
            let state = (
              app.isSuspended, app.terminal.mouseEnabled,
              app.terminal.focusEventsEnabled, app.terminal.rawModeEnabled,
            )
            check state == (false, true, true, true)
            waitFor(app.terminal.cleanupAsync()),
        )
        if not ran:
          skip()
        else:
          check cancelled
          check not bodyRan

      test "one shutdown ends a withSuspendAsync on a stalled terminal":
        var output: string
        var bodyRan, ended, cancelled, restored = false
        let ran = withRawPty(
          20,
          10,
          output,
          proc(master: cint) =
            let app = newAsyncApp(AppConfig(targetFps: 60))
            waitFor app.terminal.enableMouseAsync()
            stallPty()
            armWatchdog("a shutdown during withSuspendAsync", 30000)
            proc shell() {.async.} =
              app.withSuspendAsync:
                bodyRan = true

            let task = shell()
            app.terminalActive = true
            app.runFuture = task
            waitFor sleepMs(20)
            let shutdown = app.shutdownAsync()
            for _ in 0 ..< 200:
              if shutdown.finished:
                break
              waitFor sleepMs(5)
            ended = shutdown.finished
            drainPty(master, output)
            waitFor shutdown
            cancelled = task.cancelled
            waitFor app.terminal.cleanupAsync()
            restored = not app.terminal.mouseEnabled
            disarmWatchdog(),
        )
        if not ran:
          skip()
        else:
          check ended
          check restored
          check cancelled
          check not bodyRan

      test "a Ctrl-C breaks a stalled cleanup of a run that ended suspended":
        var output: string
        var lent, stuck, reset, ended = false
        let ran = withRawPty(
          20,
          10,
          output,
          proc(master: cint) =
            let app = newAsyncApp(
              AppConfig(
                alternateScreen: false,
                rawMode: false,
                targetFps: 60,
                installSignalHandler: true,
              )
            )
            let run = app.runAsync()
            waitFor sleepMs(50)
            # Before the suspend: its thread must not take the SIGINT.
            armWatchdog("a Ctrl-C during a stalled cleanup", 30000)
            waitFor app.suspendAsync()
            lent = app.sigintLent
            drainPty(master, output)
            output.setLen(0)
            stallPty()
            app.quit()
            for _ in 0 ..< 200:
              if app.runEnding:
                break
              waitFor sleepMs(5)
            waitFor sleepMs(20)
            stuck = app.runEnding and not run.finished
            discard posix.kill(getpid(), SIGINT)
            waitFor sleepMs(50)
            run.settleWith(master, output)
            ended = run.finished
            # Only the emergency reset turns off modes that were never on.
            reset = FocusEventsDisable in output
            disarmWatchdog(),
        )
        if not ran:
          skip()
        else:
          check lent
          check stuck
          check ended
          check reset

      test "a cancelled withSuspendAsync keeps the suspend of another task":
        var output: string
        var bodyRan = false
        let ran = withRawPty(
          20,
          10,
          output,
          proc(master: cint) =
            let app = newAsyncApp(AppConfig(targetFps: 60))
            waitFor app.terminal.enableMouseAsync()
            stallPty()
            armWatchdog("a cancelled second suspend", 30000)
            let first = app.suspendAsync()
            proc shell() {.async.} =
              app.withSuspendAsync:
                bodyRan = true

            let second = shell()
            waitFor sleepMs(20)
            second.cancelSoon()
            waitFor sleepMs(20)
            drainPty(master, output)
            waitFor first
            waitFor second.cancelAndWait()
            disarmWatchdog()
            let state = (app.isSuspended, app.terminal.mouseEnabled)
            check state == (true, false)
            waitFor app.resumeAsync()
            waitFor(app.terminal.cleanupAsync()),
        )
        if not ran:
          skip()
        else:
          check not bodyRan
