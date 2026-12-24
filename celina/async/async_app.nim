## Async Application framework
##
## This module provides the main AsyncApp type and async event loop
## implementation using either Chronos or std/asyncdispatch.

import std/[options, monotimes, times, strformat, deques]

import async_backend, async_terminal, async_events, async_renderer
from async_io import
  AsyncInputReader, newAsyncInputReader, closeAsyncInputReader, isLive, isStdoutLocked,
  hasInput, hasPendingInput, ceilMs, StdoutStalledError, TerminalAbortedError,
  untilSent, writeOrRaiseAsync
import
  ../core/[
    geometry, buffer, events, fps, config, tick_common, cursor, terminal,
    terminal_common, errors, windows, app, app_delegation, app_handlers,
  ]

when hasChronos and defined(posix):
  from std/posix import Sigaction

export config
export tick_common.TickResult

type
  AsyncAppHandlers = object
    ## User-supplied callbacks invoked during the async event loop
    event: proc(event: Event, app: AsyncApp): Future[EventResult] {.async.}
    render: proc(buffer: var Buffer, app: AsyncApp)
    frame: proc(area: Rect, app: AsyncApp)
    tick: proc(app: AsyncApp): Future[TickResult] {.async.}
    timeout: proc(app: AsyncApp): Future[TickResult] {.async.}

  AsyncAppTimings* = AppTimings
    ## Alias of AppTimings; async event loop reuses the same timing fields.

  AsyncAppState* = AppState
    ## Alias of AppState; async runtime state is structurally identical.

  ## Main async application context for CLI applications
  AsyncApp* = ref object
    terminal: AsyncTerminal
    renderer: AsyncRenderer
    fpsMonitor: FpsMonitor
    windowManager: WindowManager
    inputReader: AsyncInputReader
      ## Per-app non-blocking stdin reader. Owned by the AsyncApp; lazily
      ## created in `setupAsync` (so a `newAsyncApp` that is never run
      ## does not leak a selector fd) and closed in `runAsyncInner`'s
      ## cleanup so the selector/fd resources do not outlive the app
      ## instance.
    typeahead: Deque[Event]
      ## Events given back by `unreadEvents`; the loop dispatches them before
      ## reading `inputReader`. Dropped when the run ends.
    config: AppConfig
    handlers: AsyncAppHandlers
    timings: AsyncAppTimings
    state: AsyncAppState
    terminalActive: bool
      ## True from `runAsync`'s setup until its final restore. Unlike
      ## `state.running`, it also covers setup.
    resizeOwed: bool ## A write of the last resize failed, so the loop has to redo it.
    resizeEventOwed: bool ## A detected resize has not been reported to handlers yet.
    when hasChronos:
      runFuture: Future[void]
        ## Set on runAsync entry, cleared on exit. shutdownAsync targets
        ## this Future via cancelAndWait. nil before/after runAsync.
      runEnding: bool
        ## Set once the run starts to end (cleanup or `shutdownAsync`).
        ## Reset on each `runAsync` entry.
      when defined(posix):
        signalHandles: seq[tuple[sig: cint, handle: SignalHandle]]
          ## SIGINT/SIGTERM handles registered when
          ## config.installSignalHandler is true. Cleared during runAsync
          ## cleanup so handles do not outlive the AsyncApp instance.
          ## POSIX-only: chronos signal APIs are not available on Windows.
        sigintLent: bool
          ## SIGINT is not watched, because another program has the terminal.
        sigintAction: Sigaction ## The action to put back when `sigintLent` ends.
        caughtSignal: cint
          ## Signal that started the stop, 0 if none. Read via `stopSignal`.
          ## Reset on each `runAsync` entry.

  AsyncAppError* = object of CatchableError

# Generated: `$`
defineShow(AsyncApp)

# AsyncApp Creation and Configuration

proc newAsyncApp*(config: AppConfig = DefaultAppConfig): AsyncApp =
  ## Create a new async CLI application with the specified configuration.
  ## Raises ValueError for an inline viewport shorter than 1 row.
  ##
  ## Example:
  ## ```nim
  ## let config = AppConfig(
  ##   title: "My Async App",
  ##   alternateScreen: true,
  ##   mouseCapture: true,
  ##   targetFps: 30
  ## )
  ## var app = newAsyncApp(config)
  ## ```
  if config.viewport.kind == vkInline and config.viewport.height < 1:
    raise newException(ValueError, "Inline viewport height must be at least 1")
  let terminal = newAsyncTerminal()
  let termSize = terminal.getSize()
  result = AsyncApp(
    terminal: terminal,
    renderer: newAsyncRenderer(terminal),
    fpsMonitor: newFpsMonitor(if config.targetFps > 0: config.targetFps else: 60),
    config: config,
    handlers:
      AsyncAppHandlers(event: nil, render: nil, frame: nil, tick: nil, timeout: nil),
    timings: AsyncAppTimings(
      frameCounter: 0,
      lastFrameTime: getMonoTime(),
      lastEventTime: getMonoTime(),
      applicationTimeout: 0,
    ),
    state: AsyncAppState(
      shouldQuit: false,
      running: false,
      windowMode: config.windowMode,
      resizeState: initResizeState(termSize.width, termSize.height),
    ),
  )

  # Initialize window manager if enabled
  if config.windowMode:
    result.windowManager = newWindowManager()

# Event and render handlers
#
# Dispatch order (window-first fallthrough):
#   1. When `windowMode` is enabled, the focused window's handlers run
#      first via the window manager.
#   2. The global handler set here runs only if the window manager
#      returned `erContinue` (i.e. no window/widget consumed the event).
#
# **Behavior change** (vs. pre-`EventResult` releases): previously the
# global handler ran *before* window dispatch and window dispatch was
# unconditional, so both layers saw every event. Now a window handler
# returning `true` (legacy) / `erConsume` (new) stops the event from
# reaching the global handler. Apps that relied on the global handler
# observing keys already consumed by a focused window must either
# (a) return `false` / `erContinue` from the window handler, or
# (b) move the logic into the window handler.
#
# Apps not using `windowMode` are unaffected.
#
# Backward compatibility: `bool`-returning overloads accept legacy
# handlers where `false` signals quit and `true` signals continue. These
# are wrapped to return `erQuit`/`erContinue` respectively.

# Generated: onEventAsync / onRenderAsync / onFrameAsync / onTickAsync /
# onTimeoutAsync setter families. See `app_handlers.nim` for the template bodies,
# including the legacy `Future[bool]`-returning overloads kept for
# backward compatibility.
defineEventHandlerSettersAsync(AsyncApp)
defineRenderHandlerSettersAsync(AsyncApp)
defineFrameHandlerSettersAsync(AsyncApp)
defineTickHandlerSettersAsync(AsyncApp)
defineTimeoutHandlerSettersAsync(AsyncApp)

# Generated: application timeout setter/getter
defineTimeoutAccessors(AsyncApp)

# Generated: requestRender / renderRequested / invalidate
defineRenderRequests(AsyncApp)

# AsyncApp Lifecycle Management

proc isInputReaderLive*(app: AsyncApp): bool =
  ## Whether the app currently holds a live input reader. Outside an active
  ## run this is false (the reader is created in `setupAsync` and dropped in
  ## `runAsyncInner` cleanup). Mainly useful for tests asserting that a second
  ## `runAsync` re-creates a usable reader instead of reusing a closed one.
  app.inputReader.isLive()

proc isInline(app: AsyncApp): bool {.inline.} =
  app.config.viewport.kind == vkInline

proc setupInTurn(app: AsyncApp, cleanups: int) {.async.} =
  app.terminal.raiseIfCleanedSince(cleanups)
  app.terminal.reclaimForSetup()

  if app.config.alternateScreen and not app.isInline:
    await app.terminal.turnOnInTurn(tmAlternateScreen)
    app.terminal.raiseIfCleanedSince(cleanups)

  if app.config.rawMode:
    app.terminal.enableRawMode(app.inputReader)

  app.terminal.updateSize()

  if app.config.mouseCapture:
    await app.terminal.turnOnInTurn(tmMouse)
    app.terminal.raiseIfCleanedSince(cleanups)

  if app.config.bracketedPaste:
    await app.terminal.turnOnInTurn(tmBracketedPaste)
    app.terminal.raiseIfCleanedSince(cleanups)

  if app.config.focusEvents:
    await app.terminal.turnOnInTurn(tmFocusEvents)

  untilSent:
    app.terminal.raiseIfCleanedSince(cleanups)
    await writeOrRaiseAsync(HideCursorSeq, app.terminal.whileOurs(cleanups))
  await sleepMs(0)
  if app.isInline:
    untilSent:
      app.terminal.raiseIfCleanedSince(cleanups)
      await app.terminal.anchorInlineAsync(app.inputReader, app.config.viewport.height)
    app.renderer.resize()
  # Records the blank screen, so the first frame is a diff against it.
  untilSent:
    app.terminal.raiseIfCleanedSince(cleanups)
    await app.terminal.clearScreenAsync()
  app.terminal.raiseIfCleanedSince(cleanups)

  app.resizeOwed = false
  app.resizeEventOwed = false

  # Idle time counts from this run's start, not from `new` or a previous run.
  app.timings.lastEventTime = getMonoTime()
  app.state.quitDrawn = false
  # The screen was just cleared.
  app.state.renderRequest = true

proc setupAsync(app: AsyncApp) {.async.} =
  ## Raises IOError if a cleanup starts while a step waits for the terminal. A
  ## suspend called meanwhile runs after the setup.
  if app.inputReader.isNil:
    app.inputReader = newAsyncInputReader()

  let cleanups = app.terminal.cleanupCount
  app.terminal.withTurn:
    await app.setupInTurn(cleanups)

proc cleanupAsync(app: AsyncApp) {.async.} =
  ## Internal async cleanup procedure to restore terminal state.
  ##
  ## Delegates the disable sequence to `terminal.cleanupAsync()` so the LIFO
  ## ordering (raw mode before alternate screen) is defined in one place.
  ## Each underlying `disableX` is idempotent and state-gated, so calling
  ## the full sequence is safe regardless of `app.config` flags.
  await app.terminal.cleanupAsync(app.inputReader)

proc handleResizeAsync(app: AsyncApp) {.async.} =
  ## Handle terminal resize events asynchronously. When the terminal does not
  ## drain, or a suspend or a cleanup takes it, `resizeOwed` stays set, so a later
  ## tick does it again. Any other failed write raises.
  app.terminal.updateSize()
  app.resizeOwed = true
  try:
    if app.isInline:
      await app.terminal.reanchorInlineAsync(app.inputReader)
    app.renderer.resize()
    # Clear screen to avoid artifacts from old content
    await app.terminal.clearScreenAsync()
    app.resizeOwed = false
  except StdoutStalledError:
    # As with a cut frame, the loop goes on.
    app.renderer.resize()
    app.terminal.invalidate()
  except TerminalAbortedError:
    # A suspend or a cleanup took the terminal: still owed.
    discard

proc dispatchEventAsync*(app: AsyncApp, event: Event): Future[EventResult] {.async.} =
  ## Invoke the configured async event handler for the given event.
  ##
  ## Returns `erContinue` when no handler is configured. Primarily used
  ## internally by `tickAsync`, but exported so tests and callers can
  ## trigger the handler directly.
  if app.handlers.event != nil:
    return await app.handlers.event(event, app)
  else:
    return erContinue

proc dispatchRenderAsync*(app: AsyncApp) =
  ## Invoke the configured render handler against the app's current buffer.
  ##
  ## Does nothing when no handler is configured. Primarily used internally
  ## by `renderAsync`, but exported so tests and callers can trigger the
  ## handler directly.
  if app.handlers.render != nil:
    {.cast(gcsafe).}:
      {.cast(raises: []).}:
        app.handlers.render(app.renderer.getBuffer(), app)

proc dispatchFrameAsync*(app: AsyncApp) =
  ## Invoke the configured frame handler with the buffer's area, if any.
  if app.handlers.frame != nil:
    app.state.inFrame = true
    try:
      {.cast(gcsafe).}:
        {.cast(raises: []).}:
          app.handlers.frame(app.renderer.getBuffer().area, app)
    finally:
      app.state.inFrame = false

proc dispatchTickAsync*(app: AsyncApp): Future[TickResult] {.async.} =
  ## Invoke the configured async tick handler.
  ##
  ## Returns `trContinue` when no handler is configured. Primarily used
  ## internally by `tickAsync`, but exported so tests and callers can trigger
  ## the handler directly.
  if app.handlers.tick != nil:
    return await app.handlers.tick(app)
  else:
    return trContinue

proc dispatchTimeoutAsync*(app: AsyncApp): Future[TickResult] {.async.} =
  ## Invoke the configured async timeout handler.
  ##
  ## Returns `trContinue` when no handler is configured. Primarily used
  ## internally by `tickAsync`, but exported so tests and callers can trigger
  ## the handler directly.
  if app.handlers.timeout != nil:
    return await app.handlers.timeout(app)
  else:
    return trContinue

proc hasTimeoutHandler(app: AsyncApp): bool {.inline.} =
  app.handlers.timeout != nil

proc fillFrame(app: AsyncApp) =
  ## Fill the renderer's buffer with the next frame.
  app.state.inFrame = true
  try:
    # Clear the buffer
    app.renderer.clear()

    # Call user render handler first (for background content)
    app.dispatchRenderAsync()

    # If window mode is enabled, render windows on top
    if app.state.windowMode and not app.windowManager.isNil:
      app.windowManager.render(app.renderer.getBuffer())
  finally:
    app.state.inFrame = false

proc renderAsync(app: AsyncApp): Future[StreamWrite] {.async.} =
  ## Render the current frame asynchronously
  app.fillFrame()
  # Before the write: another task may call `quit()` while it waits. Not in
  # `renderNow`, whose handler may change the state after it.
  app.state.quitDrawn = app.state.shouldQuit
  let cursor = app.renderer.getCursorManager().getState()
  let outcome = await app.renderer.presentAsync()
  if outcome == swAll:
    app.state.drawnCursor = cursor
  return outcome

proc renderFrameAsync(app: AsyncApp) {.async.} =
  ## Draw a frame, requesting another if it was cut short. Inline, nothing is
  ## drawn while a resize is owed: the viewport may have moved.
  if app.isInline and app.resizeOwed:
    app.state.renderRequest = true
    return
  app.state.renderRequest = false
  app.fpsMonitor.startFrame()
  let outcome = await app.renderAsync()
  app.fpsMonitor.endFrame()
  app.timings.frameCounter.inc()
  app.timings.lastFrameTime = getMonoTime()
  if outcome != swAll:
    app.state.renderRequest = true

proc runFrameAsync(app: AsyncApp) {.async.} =
  ## One frame of the frame clock: the frame handler, then the frame if wanted.
  ## Draws nothing while suspended.
  app.fpsMonitor.beginFrame()
  app.dispatchFrameAsync()
  if app.terminal.isLent:
    return
  if app.config.renderMode == rmContinuous or app.renderRequested():
    await app.renderFrameAsync()

proc frameReady(app: AsyncApp, resized: bool): bool =
  ## Async `App.frameReady`.
  if not app.fpsMonitor.frameDue():
    return false
  if resized or (app.state.shouldQuit and not app.isInline):
    return true
  let size = getTerminalSizeOrDefault()
  not app.state.resizeState.sizeDiffers(size.width, size.height)

proc renderNow*(app: AsyncApp): bool =
  ## Draw a frame now, blocking on the write. For a handler that cannot await
  ## and keeps the loop waiting, such as one that waits for a child process:
  ## the loop draws only between handlers. Call it from that handler, not from
  ## the frame or render handler (which it calls) or another task.
  ##
  ## Draws whatever the render mode, takes the frame request, and runs the frame
  ## handler first when a frame of the frame clock is due. Returns false,
  ## drawing nothing and keeping the request, outside `runAsync`, while
  ## suspended, while another writer holds stdout, in the frame or render
  ## handler, or inline while a resize has yet to be redone. A failed write is
  ## ignored as in the loop; a resize is left for the loop to report, so the
  ## frame keeps the size the app last saw.
  if not app.state.running or app.terminal.isLent or isStdoutLocked() or
      app.state.inFrame:
    return false
  if app.isInline and app.resizeOwed:
    return false
  if app.fpsMonitor.frameDue():
    app.fpsMonitor.beginFrame()
    app.dispatchFrameAsync()
  # After the frame handler, so the request it makes is this frame's.
  app.state.renderRequest = false
  app.fpsMonitor.startFrame()
  app.fillFrame()
  let cursor = app.renderer.getCursorManager().getState()
  let outcome = app.renderer.present()
  app.fpsMonitor.endFrame()
  if outcome.isNone:
    app.state.renderRequest = true
    return false
  app.timings.frameCounter.inc()
  app.timings.lastFrameTime = getMonoTime()
  if outcome.get == swAll:
    app.state.drawnCursor = cursor
  else:
    app.state.renderRequest = true
  true

proc drawLastFrameAsync(app: AsyncApp) {.async.} =
  ## Async `App.drawLastFrame`. Draws nothing while suspended.
  if app.terminal.isLent:
    return
  let (width, height, read) = getTerminalSizeFromSystem()
  let resized =
    (read and app.state.resizeState.checkResize(width, height)) or app.resizeOwed
  if resized:
    await app.handleResizeAsync()
  if resized or not app.state.quitDrawn or app.renderRequested():
    app.dispatchFrameAsync()
    await app.renderFrameAsync()

proc tickSuspendedAsync(app: AsyncApp): Future[bool] {.async.} =
  await sleepMs(clampTimeout(app.fpsMonitor.frameTimeLeft(), 1))
  # Still called: one of them may be what resumes the app.
  if (await app.dispatchTickAsync()) == trQuit:
    return false
  # No drawing even if resumed by now: the next tick checks the size first.
  if app.fpsMonitor.frameDue():
    app.fpsMonitor.beginFrame()
    app.dispatchFrameAsync()
  return not app.state.shouldQuit

proc tickAsync(app: AsyncApp): Future[bool] {.async.} =
  ## Process one async application tick (events + render).
  ##
  ## This method:
  ##   1. Checks for resize events
  ##   2. Calculates time remaining until the next frame
  ##   3. Polls for input events with timeout = remaining time
  ##   4. Processes events (max per tick defined in tick_common)
  ##   5. Runs the frame when it is due, drawing it as the render mode says
  ##      (after a resize during steps 2-4, the next tick runs it instead,
  ##      unless this one handled a resize in step 1 or the app is quitting)
  ##
  ## See tick_common module for details on CPU efficiency and FPS control.
  ##
  ## While suspended, another program owns the terminal, so only the tick and
  ## frame handlers run, at the frame rate.
  ##
  ## Returns:
  ##   true to continue running, false to exit the application loop
  try:
    if app.terminal.isLent:
      return await app.tickSuspendedAsync()

    if app.terminal.owesModes:
      await app.terminal.settleOwedAsync()
      if app.terminal.isLent:
        return await app.tickSuspendedAsync()

    # Check for resize event by polling terminal size
    let currentSize = getTerminalSizeOrDefault()
    let resized =
      app.state.resizeState.checkResize(currentSize.width, currentSize.height)
    if resized:
      app.resizeEventOwed = true
    let owed = app.resizeOwed
    let oldSize = app.terminal.viewportSize
    if resized or owed:
      await app.handleResizeAsync()
      # The screen was cleared.
      app.state.renderRequest = true
      if app.terminal.isLent:
        return await app.tickSuspendedAsync()

    # Redoing a resize can change the inline viewport after its event.
    if app.resizeEventOwed or (owed and app.terminal.viewportSize != oldSize):
      app.resizeEventOwed = false
      let resizeEvent = Event(kind: Resize)

      # Broadcast to per-window resize handlers before the global handler
      # (same ordering as the sync App; see `core/app.nim`).
      if app.state.windowMode and not app.windowManager.isNil:
        {.cast(gcsafe).}:
          app.windowManager.dispatchResize(currentSize)

      # Pass resize event to user handler
      case (await app.dispatchEventAsync(resizeEvent))
      of erQuit:
        return false
      else:
        discard

      # Stamp after dispatch, as for input events.
      app.timings.lastEventTime = getMonoTime()
      # After the handlers, so the request covers what they changed.
      app.state.renderRequest = true

    # Calculate remaining time until the next frame (used as poll timeout)
    let remainingTime = app.fpsMonitor.frameTimeLeft()

    # Calculate poll timeout, integrating application timeout if set
    let (rawTimeout, hasTimeout) = computePollTimeoutWithState(
      remainingTime,
      app.timings.applicationTimeout,
      app.timings.lastEventTime,
      app.hasTimeoutHandler(),
    )
    let timeout = clampTimeout(rawTimeout, 1)

    # Poll for events with timeout - blocks until event arrives OR timeout expires
    var eventsAvailable = app.typeahead.len > 0
    if not eventsAvailable:
      eventsAvailable = await app.inputReader.pollEventsAsync(timeout)

    # Another task, or a handler below, can suspend the app during this tick.
    if not eventsAvailable and hasTimeout and not app.terminal.isLent:
      # Check if enough idle time has passed to fire timeout handler
      let elapsedAfterPoll =
        (getMonoTime() - app.timings.lastEventTime).inMilliseconds.int
      if isTimeoutReached(app.timings.applicationTimeout, elapsedAfterPoll):
        let timeoutResult = (await app.dispatchTimeoutAsync())
        # Reset after the handler so a slow one does not fire again at once.
        app.timings.lastEventTime = getMonoTime()
        app.state.renderRequest = true
        if timeoutResult == trQuit:
          return false

    if eventsAvailable and not app.terminal.isLent:
      var eventCount = 0

      while eventCount < maxEventsPerTick and not app.terminal.isLent:
        var eventOpt: Option[Event]
        if app.typeahead.len > 0:
          eventOpt = some(app.typeahead.popFirst())
        else:
          eventOpt = await app.inputReader.pollKeyAsync()
        if eventOpt.isSome():
          let event = eventOpt.get()
          eventCount.inc()

          # Window-first fallthrough: route through the window manager
          # first; only fall through to the global handler when no
          # window consumed the event. `InputClosed` concerns the whole
          # app, so no window may consume it.
          #
          # `try/except Exception` is required here because window
          # handlers carry no `{.raises.}` annotation, so chronos's
          # `{.async.}` effect inference would otherwise propagate a
          # bare `Exception` raise out of `tickAsync`. A handler that
          # raises is treated as `erContinue` so the global handler can
          # still react. `Defect`s are caught under `--panics:off`
          # (default) and propagate under `--panics:on`.
          var winConsumed = false
          if event.kind != InputClosed and app.state.windowMode and
              not app.windowManager.isNil:
            {.cast(gcsafe).}:
              try:
                if app.windowManager.handleEvent(event) == erConsume:
                  winConsumed = true
              except Exception:
                discard

          if not winConsumed:
            case (await app.dispatchEventAsync(event))
            of erQuit:
              return false
            else:
              discard
        else:
          break

      # Stamp after dispatch: a handler that runs longer than the timeout
      # must not leave the idle clock already expired.
      app.timings.lastEventTime = getMonoTime()
      # After the handlers, so the request covers what they changed.
      if eventCount > 0:
        app.state.renderRequest = true

    # Call tick handler between event processing and rendering
    if (await app.dispatchTickAsync()) == trQuit:
      return false

    if app.frameReady(resized):
      await app.runFrameAsync()

    return not app.state.shouldQuit
  except CancelledError as e:
    # Must precede the CatchableError catch-all so chronos cancellation
    # propagates instead of being silently swallowed. runAsync re-raises
    # after cleanup so callers observe the cancel. Under asyncdispatch
    # this branch is unreachable (the placeholder type is never raised),
    # so re-raising is safe on both backends.
    raise e
  except TerminalError as e:
    raise e
  except CatchableError as e:
    # Surface unexpected errors instead of silently dropping out of the
    # loop (mirrors the sync `App.tick`). The cleanup in
    # `runAsyncInner`'s finally still restores the terminal before the
    # exception reaches the caller.
    logTickFailure("tickAsync", e)
    raise e

proc cleanupQuietly(app: AsyncApp) {.async.} =
  ## Run cleanupAsync, swallowing exceptions. Used so cleanup failures do
  ## not replace whatever exception (CancelledError, TerminalError, etc.)
  ## the caller is propagating. With `-d:celinaDebug`, the failure is
  ## logged to stderr for diagnostics.
  ##
  ## A cancel during cleanup is dropped too: the terminal is restored by then.
  try:
    await app.cleanupAsync()
  except CancelledError:
    discard
  except CatchableError as e:
    when defined(celinaDebug):
      try:
        stderr.writeLine("[celina] cleanupAsync failed: " & e.msg)
      except IOError:
        discard
    discard

when hasChronos and defined(posix):
  proc installSignalHandlersIfRequested(app: AsyncApp) {.gcsafe, raises: [].}
  proc takeBackSigint(app: AsyncApp) {.gcsafe, raises: [].}
  proc removeSignalHandlers(app: AsyncApp) {.gcsafe, raises: [].}

proc runAsyncInner(app: AsyncApp) {.async.} =
  ## Inner body of runAsync. Separated so the outer wrapper can capture the
  ## Future before any await suspends, exposing it via app.runFuture for
  ## shutdownAsync / cancelAndWait.
  ##
  ## The body has no explicit catch — CancelledError, TerminalError, and
  ## any other CatchableError all propagate through `finally` after
  ## cleanup runs, so the caller observes them.
  when hasChronos and defined(posix):
    installSignalHandlersIfRequested(app)
  try:
    app.terminalActive = true
    await app.setupAsync()
    app.state.running = true

    # Main async application loop
    while await app.tickAsync():
      discard
    if app.isInline:
      await app.drawLastFrameAsync()
  finally:
    app.state.running = false
    when hasChronos:
      app.runEnding = true
      when defined(posix):
        app.takeBackSigint() # A Ctrl-C can break a stuck cleanup.
    try:
      await cleanupQuietly(app)
    finally:
      # Run even if the await is cancelled. Statements placed after this
      # try are skipped when the outer finally was entered by an exception.
      # Clear on exit, not entry, so a `quit()` before `runAsync` still
      # counts; after cleanup, so a quit during cleanup belongs to this run.
      app.state.shouldQuit = false
      app.terminal.dropExitMove()
      app.terminal.reclaim()
      app.terminalActive = false
      app.inputReader.closeAsyncInputReader()
      app.inputReader = nil
      app.typeahead.clear()
      when hasChronos and defined(posix):
        removeSignalHandlers(app)

proc runAsync*(app: AsyncApp) {.async.} =
  ## Run the async application main loop
  ##
  ## This will:
  ## 1. Setup terminal state asynchronously using config from newAsyncApp
  ## 2. Enter main async event loop
  ## 3. Cleanup terminal state on exit
  ##
  ## A pending `quit()` is dropped on return, so the same app can be run
  ## again.
  ##
  ## A terminal that stops draining does not block the event loop: on a tty,
  ## celina writes through its own non-blocking description of it, so stdout,
  ## stdin and child processes keep their flags. If the tty cannot be reopened,
  ## or stdout is not one, stdout is non-blocking during each write.
  ##
  ## A frame or a resize gives up after about 2 seconds without progress and is
  ## redone later. The start of a run, `suspendAsync` and `resumeAsync` wait
  ## until the terminal drains; `quit()` does not end that wait, a cancel
  ## (chronos) or `restoreTerminal` does. The cleanup gives up after about 2
  ## seconds, plus about 2 for each write already in progress or queued, so a
  ## run that ends while the terminal is stalled can return with the alternate
  ## screen or another mode still on. `restoreTerminal` tries those again.
  ##
  ## **Behavior change:** an unexpected `CatchableError` raised from
  ## inside the tick loop is now re-raised to the awaiter after
  ## cleanup runs, instead of being swallowed and silently exiting the
  ## loop. `CancelledError` and `TerminalError` continue to propagate
  ## as before. Wrap `await app.runAsync()` in a `try`/`except` if you
  ## need to recover or report.
  ##
  ## With `config.installSignalHandler`, a SIGINT/SIGTERM cancels the run
  ## through `shutdownAsync`, so it usually ends with `CancelledError`
  ## after cleanup (it can also return normally; see `stopSignal`).
  ## `stopSignal` tells which signal it was, and `exitIfStoppedBySignal`
  ## passes it on to the parent process. A SIGINT while the app is suspended
  ## does not stop it, see `suspendAsync`.
  ##
  ## Example:
  ## ```nim
  ## var app = newAsyncApp(AppConfig(mouseCapture: true))
  ##
  ## app.onEventAsync proc(event: Event): Future[bool] {.async.} =
  ##   # Handle events asynchronously
  ##   return true
  ##
  ## app.onRenderAsync proc(buffer: var Buffer) =
  ##   # Render UI
  ##   buffer.setString(0, 0, "Hello Async!", defaultStyle())
  ##
  ## await app.runAsync()
  ## ```
  when hasChronos:
    app.runEnding = false
    when defined(posix):
      app.caughtSignal = 0
    # chronos creates the Future eagerly when runAsyncInner is called, so we
    # can capture it before awaiting. shutdownAsync targets this Future.
    let inner = runAsyncInner(app)
    app.runFuture = inner
    try:
      await inner
    finally:
      app.runFuture = nil
  else:
    await runAsyncInner(app)

proc readAvailableEvents*(app: AsyncApp, timeoutMs: int = 0): seq[Event] =
  ## Take the input events that have arrived, without awaiting. For a handler
  ## that keeps the loop waiting and must still watch input, such as one that
  ## waits for a child process and stops it on Ctrl+C (a `Quit` event).
  ##
  ## Events given back by `unreadEvents` come first. When there are none,
  ## waits up to `timeoutMs` for input. A sequence split by the link is waited
  ## for as the loop does. The loop never sees the events taken: give back the
  ## ones the handler does not act on with `unreadEvents`, once, after it stops
  ## waiting. Events given back come back at once without the wait, so giving
  ## them back on each turn of a polling loop spins it. Unrecognized sequences
  ## are skipped. Empty outside `runAsync`.
  ##
  ## Call it only from a handler: from another task it can take bytes while the
  ## loop is in the middle of reading a sequence.
  ##
  ## Taking events requests a frame, as dispatching them would.
  if app.inputReader.isNil:
    return
  defer:
    if result.len > 0:
      app.state.renderRequest = true
  while app.typeahead.len > 0:
    result.add app.typeahead.popFirst()
  let deadline = getMonoTime() + initDuration(milliseconds = timeoutMs)
  while true:
    let left =
      if result.len > 0:
        0
      else:
        ceilMs(deadline - getMonoTime())
    if not app.inputReader.hasInput(left):
      break
    let event = app.inputReader.readKey()
    if event.kind != Unknown:
      result.add event
    elif left == 0 and not app.inputReader.hasPendingInput():
      # A hung-up terminal can poll readable with no byte to read.
      break

proc unreadEvents*(app: AsyncApp, events: openArray[Event]) =
  ## Give back events for the loop to dispatch next, in order: ahead of input
  ## not yet read and of events given back before. Dropped when `runAsync`
  ## returns; ignored outside it.
  if app.inputReader.isNil:
    return
  for i in countdown(events.high, 0):
    app.typeahead.addFirst(events[i])

proc quit*(app: AsyncApp) =
  ## Signal the async application to quit gracefully
  ##
  ## Dropped when `runAsync` returns; called between runs, it ends the
  ## next `runAsync` after its first tick.
  app.state.shouldQuit = true

proc stopSignal*(app: AsyncApp): cint =
  ## The SIGINT/SIGTERM whose `installSignalHandler` handler stopped the
  ## last `runAsync`, or 0 if none. Only the signal that starts the stop is
  ## recorded; later ones still cancel (a second Ctrl-C can break a stuck
  ## cleanup) but are not recorded. Valid until the next `runAsync`.
  ## Always 0 unless built with chronos on POSIX.
  ##
  ## `runAsync` then usually raises `CancelledError` but can also return
  ## normally; see `exitIfStoppedBySignal`.
  when hasChronos and defined(posix): app.caughtSignal else: 0

when hasChronos:
  proc shutdownAsync*(app: AsyncApp) {.async.} =
    ## Asynchronously cancel a running runAsync and await its cleanup.
    ##
    ## Unlike `app.quit()` (cooperative; sets shouldQuit and waits for the
    ## current tick to finish), `shutdownAsync` requests immediate
    ## cancellation via chronos and returns only after cleanupAsync has
    ## completed, so the terminal is restored by the time it returns.
    ##
    ## Safe to call when runAsync is not active (no-op) and safe to call
    ## twice concurrently.
    ##
    ## **Do NOT `await` this from inside a user event/tick/render/timeout
    ## handler.** Those handlers run as part of `runAsync`'s Future, so
    ## `cancelAndWait(app.runFuture)` would wait for the very handler
    ## that is awaiting it, causing a deadlock. Use `app.quit()` from
    ## inside handlers; reserve `shutdownAsync` for external callers
    ## such as signal handlers or supervisor coroutines.
    ##
    ## Only available with `-d:asyncBackend=chronos`.
    if app.runFuture.isNil or app.runFuture.finished():
      return
    app.runEnding = true
    await cancelAndWait(app.runFuture)

when hasChronos and defined(posix):
  import std/posix

  var installedSignalAppCount: int
    ## Counts AsyncApp instances that currently own SIGINT/SIGTERM
    ## handlers in this process. Bumped by installSignalHandlersIfRequested
    ## on success, decremented by removeSignalHandlers. A second concurrent
    ## installer is rejected so signal delivery to a specific app stays
    ## well-defined (chronos would otherwise register multiple callbacks
    ## with no contract over ordering or udata routing).

  proc onShutdownSignal(app: AsyncApp, sig: cint) {.gcsafe, raises: [].} =
    ## Shared body of the chronos signal callbacks. Runs on the dispatcher
    ## thread; asyncSpawn from here is safe. A signal that arrives once the
    ## run is ending still cancels (a cancelled cleanup falls back to the
    ## emergency reset) but is not recorded.
    if not app.runEnding:
      app.caughtSignal = sig
    if app.runFuture.isNil:
      # Handler registration happens inside runAsyncInner's synchronous
      # prologue (before the first await), so app.runFuture is briefly
      # nil between addSignal and the `app.runFuture = inner` assignment
      # in runAsync. The chronos dispatcher does not invoke callbacks
      # during that prologue — it only fires them while polling — so
      # this branch is essentially unreachable in practice. The
      # cooperative-quit fallback is kept defensively: if a signal does
      # somehow arrive here, the next tick observes shouldQuit and the
      # loop exits at its boundary instead of silently dropping the
      # request.
      app.runEnding = true
      app.state.shouldQuit = true
      return
    try:
      # shutdownAsync sets runEnding before its first await.
      asyncSpawn shutdownAsync(app)
    except CatchableError:
      # asyncSpawn can reject when the dispatcher is shutting down. Fall
      # back to a cooperative quit so the loop still exits at the next
      # tick boundary.
      app.runEnding = true
      app.state.shouldQuit = true

  proc onSigint(udata: pointer) {.gcsafe, raises: [].} =
    ## chronos CallbackFunc for SIGINT.
    if not udata.isNil:
      onShutdownSignal(cast[AsyncApp](udata), SIGINT)

  proc onSigterm(udata: pointer) {.gcsafe, raises: [].} =
    ## chronos CallbackFunc for SIGTERM.
    if not udata.isNil:
      onShutdownSignal(cast[AsyncApp](udata), SIGTERM)

  proc installSignalHandlersIfRequested(app: AsyncApp) {.gcsafe, raises: [].} =
    ## Register SIGINT and SIGTERM handlers if the config opts in.
    ##
    ## POSIX-only: chronos exposes `addSignal` via std/posix on Linux,
    ## macOS, and other POSIX systems. On Windows this proc and the
    ## surrounding signal-handling block are not compiled at all (no
    ## stub is emitted), so `config.installSignalHandler` has no
    ## effect there.
    ##
    ## Only one AsyncApp per process may install handlers at a time.
    ## A second concurrent installer is rejected (and logged under
    ## `-d:celinaDebug`); the loop still runs but ignores SIGINT/SIGTERM.
    if not app.config.installSignalHandler:
      return
    {.cast(gcsafe).}:
      if installedSignalAppCount > 0:
        when defined(celinaDebug):
          try:
            stderr.writeLine(
              "[celina] installSignalHandler skipped: another AsyncApp " &
                "instance already owns SIGINT/SIGTERM handlers in this process"
            )
          except IOError:
            discard
        return
    let udata = cast[pointer](app)
    try:
      {.cast(gcsafe).}:
        # addSignal raises OSError on epoll/kqueue under POSIX. We catch
        # CatchableError to stay backend-agnostic across chronos versions.
        app.signalHandles.add((SIGINT, addSignal(SIGINT, onSigint, udata)))
        app.signalHandles.add((SIGTERM, addSignal(SIGTERM, onSigterm, udata)))
    except CatchableError as e:
      when defined(celinaDebug):
        try:
          stderr.writeLine("[celina] addSignal failed: " & e.msg)
        except IOError:
          discard
      discard
    {.cast(gcsafe).}:
      if app.signalHandles.len > 0:
        # Only claim ownership when at least one handler was registered;
        # partial success (e.g., SIGINT ok, SIGTERM failed) still counts
        # so removeSignalHandlers releases the slot.
        inc installedSignalAppCount

  proc ignoreSigint(sig: cint) {.noconv.} =
    ## Unlike SIG_IGN, an exec resets this to the default action, so the other
    ## program still gets Ctrl-C.
    discard

  proc lendSigint(app: AsyncApp) {.gcsafe, raises: [].} =
    ## Leave Ctrl-C to the program that has the terminal. chronos blocks a signal
    ## it watches, and a child inherits that, so stop watching it.
    for i in 0 ..< app.signalHandles.len:
      if app.signalHandles[i].sig != SIGINT:
        continue
      # One from before the suspend was done is for the app: the next poll
      # reads it. With kqueue it is never pending, and is lost here.
      var pending: Sigset
      if sigpending(pending) == 0 and sigismember(pending, SIGINT) == 1:
        return
      var ignore, before, after: Sigaction
      ignore.sa_handler = ignoreSigint
      ignore.sa_flags = SA_RESTART
      discard sigemptyset(ignore.sa_mask)
      discard sigaction(SIGINT, ignore, before)
      try:
        {.cast(gcsafe).}:
          removeSignal(app.signalHandles[i].handle)
      except CatchableError:
        discard sigaction(SIGINT, before, nil)
        return
      # With kqueue, chronos has just put back the action from before the run.
      discard sigaction(SIGINT, ignore, after)
      app.sigintAction = if after.sa_handler == ignoreSigint: before else: after
      app.signalHandles.delete(i)
      app.sigintLent = true
      return

  proc takeBackSigint(app: AsyncApp) {.gcsafe, raises: [].} =
    ## Undo `lendSigint`.
    if not app.sigintLent:
      return
    app.sigintLent = false
    # Blocked first, so a Ctrl-C from here on waits for the handler. With
    # kqueue, chronos drops one that comes before it watches the signal.
    var mask, oldMask: Sigset
    discard sigemptyset(mask)
    discard sigaddset(mask, SIGINT)
    discard pthread_sigmask(SIG_BLOCK, mask, oldMask)
    discard sigaction(SIGINT, app.sigintAction, nil)
    try:
      {.cast(gcsafe).}:
        app.signalHandles.add((SIGINT, addSignal(SIGINT, onSigint, cast[pointer](app))))
    except CatchableError:
      discard pthread_sigmask(SIG_SETMASK, oldMask, mask)

  proc removeSignalHandlers(app: AsyncApp) {.gcsafe, raises: [].} =
    ## Unregister handles installed by installSignalHandlersIfRequested.
    ## Safe to call when none were installed.
    let hadHandlers = app.signalHandles.len > 0 or app.sigintLent
    if app.sigintLent:
      app.sigintLent = false
      discard sigaction(SIGINT, app.sigintAction, nil)
    for h in app.signalHandles:
      try:
        {.cast(gcsafe).}:
          removeSignal(h.handle)
      except CatchableError:
        discard
    app.signalHandles.setLen(0)
    {.cast(gcsafe).}:
      if hadHandlers and installedSignalAppCount > 0:
        dec installedSignalAppCount

  proc exitIfStoppedBySignal*(app: AsyncApp) =
    ## If `stopSignal` is set, end the process by that signal so the
    ## parent sees it (a shell reports 130 for SIGINT); otherwise return.
    ## `quit(128 + sig)` cannot do this: Nim clamps POSIX exit codes to 127.
    ##
    ## Call it after `runAsync` ends, once nothing else uses the terminal
    ## (it only checks this app, and returns while `runAsync` owns it).
    ## stdout and stderr are flushed; exit procs, `finally` and `defer` do
    ## not run. Falls back to exit status 128 + signal. No-op unless built
    ## with chronos on POSIX.
    ##
    ## ```nim
    ## try:
    ##   await app.runAsync()
    ## except CancelledError as e:
    ##   if app.stopSignal == 0:
    ##     raise e
    ## app.exitIfStoppedBySignal()
    ## ```
    let sig = app.caughtSignal
    if sig == 0 or app.terminalActive:
      # Dying while runAsync owns the terminal would leave it raw.
      return
    try:
      stdout.flushFile()
      stderr.flushFile()
    except IOError:
      discard
    # Default action first, so a pending signal released by the unblock
    # below does not run an app handler (e.g. setControlCHook) instead.
    # sigaction rather than signal: Nim 2.0's posix.signal returns void.
    var dfl: Sigaction
    dfl.sa_handler = SIG_DFL
    discard sigemptyset(dfl.sa_mask)
    discard sigaction(sig, dfl, nil)
    var mask, oldMask: Sigset
    discard sigemptyset(mask)
    discard sigaddset(mask, sig)
    discard pthread_sigmask(SIG_UNBLOCK, mask, oldMask)
    # To this thread: kill(getpid()) may hand it to another thread and
    # return before the process dies.
    discard pthread_kill(pthread_self(), sig)
    exitnow(128 + sig)

else:
  proc exitIfStoppedBySignal*(app: AsyncApp) =
    ## No-op: signals are only handled with chronos on POSIX.
    discard

proc restoreTerminal*(app: AsyncApp) =
  ## Synchronously restore terminal state for use in crash handlers.
  ##
  ## Best-effort, non-async cleanup intended for situations where the async
  ## event loop is unavailable (e.g., unhandled exception hooks). Delegates
  ## to `terminal.cleanup()` (the sync variant on `AsyncTerminal`) so the
  ## disable sequence — and its LIFO ordering — stays defined in one place
  ## alongside `cleanupAsync`.
  ##
  ## From a signal handler, prefer `emergencyRestore`, which also aborts a
  ## half-written escape sequence.
  app.terminal.cleanup()

proc emergencyRestore*(app: AsyncApp) =
  ## Restore the terminal from a signal handler or crash hook. While
  ## `runAsync` owns the terminal, delegates to `terminal.emergencyRestore()`;
  ## otherwise (including while suspended) falls back to `restoreTerminal`
  ## so the full reset stays out of piped output and a child's screen.
  ## Never raises.
  ##
  ## Example:
  ## ```nim
  ## proc onCrash() {.noconv.} =
  ##   app.emergencyRestore()
  ##   quit(1)
  ## setControlCHook(onCrash)
  ## ```
  if app.terminalActive and not (app.terminal.isSuspended and app.terminal.isLent):
    app.terminal.emergencyRestore(app.inputReader)
  else:
    app.restoreTerminal()

# Mouse control
# Generated: mouse runtime toggles
defineMouseDelegation(AsyncApp)

# Suspend/Resume for shell command execution
proc suspendAsync*(app: AsyncApp) {.async.} =
  ## Temporarily suspend the TUI, restoring normal terminal mode.
  ##
  ## Use this to run shell commands or interact with the terminal normally.
  ## Call `resumeAsync()` to return to TUI mode.
  ##
  ## Until then `runAsync` reads no input, reports no resize or timeout and
  ## draws nothing. The tick and frame handlers still run, so resume from one of
  ## them or from another task, not on a key.
  ##
  ## With `config.installSignalHandler`, a SIGINT (Ctrl-C) goes to the other
  ## program and does not stop the app until the resume. A SIGTERM still does,
  ## once the event loop runs again: not during a blocking call like
  ## `execShellCmd`. Before the resume, remove any chronos watch of SIGINT you
  ## added (`waitSignal`, `addSignal`), or the resume can crash. Start threads
  ## before the suspend or after the resume: on Linux, one started in between can
  ## get a later SIGINT, which then ends the process without restoring the
  ## terminal.
  ##
  ## Example:
  ## ```nim
  ## await app.suspendAsync()
  ## discard execShellCmd("vim myfile.txt")
  ## await app.resumeAsync()
  ## ```
  await app.terminal.suspendAsync(app.inputReader)
  when hasChronos and defined(posix):
    # Not when a resume or the end of the run came first.
    if app.terminal.isWithOther and not app.runEnding:
      app.lendSigint()

proc isSuspended*(app: AsyncApp): bool =
  ## Check if the application is currently suspended. `restoreTerminal` does not
  ## end that: the loop leaves the terminal alone until `resumeAsync`.
  app.terminal.isSuspended

proc resumeInTurn(app: AsyncApp) {.async.} =
  let wasSuspended = app.terminal.isSuspended
  when hasChronos and defined(posix):
    app.takeBackSigint()
  # Update the app state even when the terminal resume fails partway.
  try:
    await app.terminal.resumeInTurn(app.inputReader)
  finally:
    if wasSuspended:
      # Returning from the suspended program counts as activity, like the
      # start of a run.
      app.timings.lastEventTime = getMonoTime()
      app.state.renderRequest = true

proc resumeAsync*(app: AsyncApp) {.async.} =
  ## Resume the TUI after a `suspendAsync()` call.
  ##
  ## Restores terminal state. When the app was suspended, the terminal marks
  ## the screen unknown, so the next frame is a full redraw and is drawn in
  ## `rmOnDemand` too, and the application-timeout idle clock restarts.
  app.terminal.withTurn:
    await app.resumeInTurn()

proc hasHalfSuspend(app: AsyncApp): bool =
  app.terminal.isSuspended and not app.terminal.isLent

proc undoFailedSuspendAsync(app: AsyncApp) {.async.} =
  ## Resume after a suspend that stopped halfway, but not one of another task.
  when hasChronos:
    if app.terminalActive and app.runEnding:
      return # The cleanup of the run restores the terminal, without this wait.
  if not app.hasHalfSuspend:
    return # Nothing to undo, so do not wait for a turn.
  try:
    app.terminal.withTurn:
      if app.hasHalfSuspend:
        await app.resumeInTurn()
  except CatchableError:
    discard # The caller raises the error of the suspend.

template withSuspendAsync*(app: AsyncApp, body: untyped) =
  ## Suspend the TUI, execute body, then resume.
  ##
  ## This is the recommended way to run shell commands as it ensures
  ## `resumeAsync()` is always called, even if an exception occurs.
  ##
  ## Note: The body should be synchronous code (like execShellCmd).
  ## For async operations, use suspendAsync/resumeAsync directly.
  ##
  ## A cancel or an error during the suspend skips the body. What the suspend
  ## did is undone first, which waits for a terminal that does not drain; a
  ## cleanup or a second cancel ends that wait. When `shutdownAsync` or a signal
  ## ends the run, nothing is undone: the cleanup of the run follows.
  ##
  ## See `suspendAsync` for signals while suspended.
  ##
  ## Example:
  ## ```nim
  ## app.withSuspendAsync:
  ##   let exitCode = execShellCmd("git commit")
  ##   echo "Press Enter to continue..."
  ##   discard stdin.readLine()
  ## ```
  try:
    await app.suspendAsync()
  except CatchableError as e:
    await app.undoFailedSuspendAsync()
    raise e
  try:
    body
  finally:
    await app.resumeAsync()

# FPS control delegation
# Generated: FPS control delegation
defineFpsDelegation(AsyncApp)

# Cursor control delegation (generated via `defineCursorDelegation`)
defineCursorDelegation(AsyncApp)

# Generated: window management delegation (11 procs)
defineWindowDelegation(AsyncApp)

# State queries + buffer access (generated)
defineStateQueries(AsyncApp)
defineBufferDelegation(AsyncApp)

# Convenience functions

proc quickRunAsync*(
    eventHandler: proc(event: Event): Future[EventResult] {.async.},
    renderHandler: proc(buffer: var Buffer),
    config: AppConfig = DefaultAppConfig,
) {.async.} =
  ## Quick way to run a simple async CLI application.
  ##
  ## With `config.installSignalHandler`, a SIGINT/SIGTERM usually ends it
  ## with `CancelledError`, and the app is not reachable for `stopSignal`.
  ## Use `newAsyncApp` + `runAsync` when the signal matters.
  ##
  ## Example:
  ## ```nim
  ## await quickRunAsync(
  ##   eventHandler = proc(event: Event): Future[EventResult] {.async.} =
  ##     if event.kind == EventKind.Key and
  ##         event.key.code == KeyCode.Char and event.key.char == "q":
  ##       return erQuit
  ##     return erContinue,
  ##
  ##   renderHandler = proc(buffer: var Buffer) =
  ##     buffer.setString(10, 5, "Press 'q' to quit", defaultStyle())
  ## )
  ## ```
  var app = newAsyncApp(config)
  app.onEventAsync(eventHandler)
  app.onRenderAsync(renderHandler)
  await app.runAsync()

proc quickRunAsync*(
    eventHandler: proc(event: Event, app: AsyncApp): Future[EventResult] {.async.},
    renderHandler: proc(buffer: var Buffer, app: AsyncApp),
    config: AppConfig = DefaultAppConfig,
) {.async.} =
  ## Quick way to run a simple async CLI application with AsyncApp context handlers.
  ##
  ## With `config.installSignalHandler`, a SIGINT/SIGTERM usually ends it
  ## with `CancelledError`; keep the `app` passed to a handler to read
  ## `stopSignal` or call `exitIfStoppedBySignal` afterwards.
  ##
  ## Both handlers receive the AsyncApp reference, enabling features like
  ## `app.quit()`, `app.withSuspendAsync`, FPS queries, and window state access.
  ##
  ## Example:
  ## ```nim
  ## import std/strformat
  ##
  ## await quickRunAsync(
  ##   eventHandler = proc(event: Event, app: AsyncApp): Future[EventResult] {.async.} =
  ##     if event.kind == EventKind.Key and
  ##         event.key.code == KeyCode.Char and event.key.char == "q":
  ##       app.quit()
  ##     return erContinue,
  ##
  ##   renderHandler = proc(buffer: var Buffer, app: AsyncApp) =
  ##     let size = app.getTerminalSize()
  ##     buffer.setString(0, 0, &"{size.width}x{size.height}", defaultStyle())
  ## )
  ## ```
  var app = newAsyncApp(config)
  app.onEventAsync(eventHandler)
  app.onRenderAsync(renderHandler)
  await app.runAsync()

proc quickRunAsync*(
    eventHandler: proc(event: Event): Future[bool] {.async.},
    renderHandler: proc(buffer: var Buffer),
    config: AppConfig = DefaultAppConfig,
) {.
    async,
    deprecated: "Use a handler returning Future[EventResult] instead of Future[bool]"
.} =
  ## Legacy `bool`-returning overload. `false` -> `erQuit`,
  ## `true` -> `erContinue`. Prefer the `EventResult`-returning overload.
  var app = newAsyncApp(config)
  let captured = eventHandler
  app.onEventAsync(
    proc(event: Event): Future[EventResult] {.async.} =
      let cont = await captured(event)
      return if cont: erContinue else: erQuit
  )
  app.onRenderAsync(renderHandler)
  await app.runAsync()

proc quickRunAsync*(
    eventHandler: proc(event: Event, app: AsyncApp): Future[bool] {.async.},
    renderHandler: proc(buffer: var Buffer, app: AsyncApp),
    config: AppConfig = DefaultAppConfig,
) {.
    async,
    deprecated: "Use a handler returning Future[EventResult] instead of Future[bool]"
.} =
  ## Legacy `bool`-returning overload with AsyncApp context.
  ## `false` -> `erQuit`, `true` -> `erContinue`. Prefer the
  ## `EventResult`-returning overload.
  var app = newAsyncApp(config)
  let captured = eventHandler
  app.onEventAsync(
    proc(event: Event, app: AsyncApp): Future[EventResult] {.async.} =
      let cont = await captured(event, app)
      return if cont: erContinue else: erQuit
  )
  app.onRenderAsync(renderHandler)
  await app.runAsync()
