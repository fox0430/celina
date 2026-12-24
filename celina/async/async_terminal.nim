## Async Terminal I/O interface
##
## This module provides asynchronous terminal control and rendering capabilities
## using either Chronos or std/asyncdispatch for non-blocking I/O operations.
##
## **Important**: This module exports global cursor functions like `showCursorAsync()`,
## `hideCursorAsync()`, and `setCursorStyleAsync()`. These write directly to the terminal
## and do **not** integrate with the `AsyncApp`/`AsyncRenderer` cursor state.
##
## When using `AsyncApp`, control the cursor via the app instance instead:
## ```nim
## app.onRenderAsync proc(buffer: var Buffer) =
##   app.showCursorAt(x, y)      # Correct - uses renderer state
##   app.setCursorStyle(Bar)     # Correct
##   # await showCursorAsync()   # Wrong - bypasses renderer
## ```

import std/[deques, termios, posix, options, strutils]

import async_backend, async_buffer
import ../core/[geometry, colors, buffer, terminal_common, errors, screen_state]
from async_io import
  AsyncInputReader, clearPendingByteAsync, tryWriteAsync, StdoutStalledError,
  TerminalAbortedError, untilSent, writeOrRaiseAsync, writeStdoutAsync,
  tryWriteOkBlocking, writeOrRaiseBlocking, withStdoutLock, withStdoutLockNow,
  isStdoutLocked, queryCursorPositionOrRaiseAsync, writeStdoutBlocking,
  raiseIfShortWrite
from ../core/output_stream import
  abortWaitingWrite, StreamWrite, swAll, swNone, swPartial, srAbort, srOsc8, srSgr,
  srSyncEnd, outcomeOf, setPendingReset, writeStream, writeStreamLocked, streamFd,
  StreamStop, ssStalled, MayWrite

export StreamWrite

type
  TerminalMode* {.pure.} = enum
    ## In the order they are turned on. They are turned off in reverse.
    tmAlternateScreen
    tmRawMode ## set with `tcsetattr`, so it never waits
    tmMouse
    tmBracketedPaste
    tmFocusEvents
    tmSyncOutput
    tmHiddenCursor ## frames change it too, so its flag is only a hint

  TerminalOwner {.pure.} = enum
    toApp
    toLending ## a suspend in progress
    toOther ## another program has the terminal
    toReturning ## a resume in progress
    toUnsettled
      ## The app has it back, but a suspend or a resume did not finish, so some
      ## modes may not be as wanted.

  AsyncTerminal* = ref object ## Async terminal interface for screen management
    size*: Size
    alternateScreen*: bool
    rawMode*: bool
    mouseEnabled*: bool
    bracketedPasteEnabled*: bool
    focusEventsEnabled*: bool
    syncOutputEnabled*: bool
    screen: ScreenState ## what the screen shows; see screen_state.nim
    inlineHeight: int ## inline: the height asked for; the viewport may be shorter
    cursorReplies: bool ## inline: the last cursor position query was answered
    stdinFd*: AsyncFD
    stdoutFd*: AsyncFD
    rawModeEnabled: bool # Track raw mode state internally
    originalTermios: Termios # Store original terminal settings per instance
    owner: TerminalOwner
      ## Changes only within `withTurn`, except by a cleanup and at the end of a
      ## run.
    wanted: array[TerminalMode, bool]
      ## What the app wants. A suspend does not change it. The flags above tell
      ## what the terminal has; `settleAsync` sends the difference.
    blockingSwitches: array[TerminalMode, int]
      ## Counts them, so an async switch that waited for its turn does not
      ## override a later blocking one.
    cursorHidden: bool ## the last `tmHiddenCursor` sent
    unsure: set[TerminalMode]
      ## Modes whose flag may be wrong, or whose blocking switch did not go out:
      ## to be sent again.
    cleanups: int
      ## Counts the start and the end of each cleanup, so a call made before the
      ## end sees that a cleanup overtook it.
    cleaning: int ## Async cleanups in progress.
    cleanupWaiters: seq[Future[void]]
    turnTaken: bool
    turnWaiters: Deque[Future[void]]
    pendingInlineLines: int ## Line feeds of an inline placement that did not go out yet.
    pendingInlineAnchor: InlineAnchor
    pendingInlineTermSize: Size ## Terminal size the pending anchor was planned for.
    hasPendingInline: bool

  AsyncTerminalError* = object of CatchableError

  WriteBudget = object ## The wait budget shared by the steps of one cleanup.
    maxBlockedWaits: int

proc initWriteBudget(): WriteBudget =
  WriteBudget(maxBlockedWaits: WriteMaxBlockedWaits)

proc degradeWriteBudget(budget: var WriteBudget) {.inline.} =
  ## A step made no progress: try the remaining steps once without waiting.
  budget.maxBlockedWaits = 1

proc noteWrite(budget: var WriteBudget, written, expected: int) {.inline.} =
  if written < expected:
    budget.degradeWriteBudget()

proc lastBuffer*(terminal: AsyncTerminal): var Buffer {.inline.} =
  ## The frame the terminal shows while the screen is known. Writable, as in
  ## v0.13.0: assigning it, or a buffer of another size to force a redraw,
  ## still compiles.
  terminal.screen.lastBuffer

proc `lastBuffer=`*(terminal: AsyncTerminal, buffer: Buffer) {.inline.} =
  ## Assignment half of `lastBuffer`. Needed separately because a `var` return
  ## alone is not an assignment target on Nim 2.0.x.
  terminal.screen.lastBuffer = buffer

proc shownCursorStyle*(terminal: AsyncTerminal): CursorStyle {.inline.} =
  ## Async `Terminal.shownCursorStyle`.
  terminal.screen.cursorStyle

proc invalidate*(terminal: AsyncTerminal) =
  ## Mark the screen unknown, so the next frame is a full render. Call it
  ## after writing to the screen behind celina's back: the free
  ## `clearScreenAsync()`, `clearLineAsync` and `renderCellAsync`, or another
  ## program taking the terminal (`suspendAsync` does it for you). The next
  ## `drawWithCursorAsync` also sends its cursor style again,
  ## `CursorStyle.Default` only if a frame may have left another style.
  terminal.screen.invalidate(cursorStyle = true)

proc getTerminalSizeAsync*(): Size {.inline.} =
  ## Get current terminal size
  return getTerminalSizeWithFallback(80, 24)

proc updateSize*(terminal: AsyncTerminal) {.inline.} =
  ## Update terminal size from current terminal
  terminal.size = getTerminalSizeAsync()

proc viewportSize*(terminal: AsyncTerminal): Size =
  ## The size frames are drawn at: the terminal size, or its width by the
  ## inline viewport's height.
  terminal.screen.viewportSize(terminal.size)

proc newAsyncTerminal*(): AsyncTerminal =
  ## Create a new AsyncTerminal instance
  ## Uses default size if unable to get actual terminal size
  result = AsyncTerminal(
    size: size(80, 24), # Default size
    alternateScreen: false,
    rawMode: false,
    mouseEnabled: false,
    rawModeEnabled: false,
  )

  # Initialize async file descriptors
  result.stdinFd = STDIN_FILENO.AsyncFD
  result.stdoutFd = STDOUT_FILENO.AsyncFD

  # AsyncFD registration is handled automatically by Chronos
  # No manual registration needed

  updateSize(result)

  # A blank `lastBuffer` at the current size. The screen starts out unknown,
  # so the first frame renders in full unless `setupAsync`'s clear made it known
  # (it records a blank screen, which is what a diff then needs).
  result.lastBuffer = newBuffer(rect(0, 0, result.size.width, result.size.height))

proc takeTurn(terminal: AsyncTerminal): bool =
  result = not terminal.turnTaken
  terminal.turnTaken = true

proc waitForTurn(terminal: AsyncTerminal): Future[void] =
  result = newFuture[void]("waitForTurn")
  terminal.turnWaiters.addLast(result)

proc endTurn(terminal: AsyncTerminal) =
  while terminal.turnWaiters.len > 0:
    let waiter = terminal.turnWaiters.popFirst()
    if not waiter.finished: # A cancelled one stays in the queue.
      waiter.complete()
      return
  terminal.turnTaken = false

proc waitForCleanup(terminal: AsyncTerminal): Future[void] =
  result = newFuture[void]("waitForCleanup")
  terminal.cleanupWaiters.add(result)

proc beginCleanup(terminal: AsyncTerminal) =
  inc terminal.cleanups
  inc terminal.cleaning

proc endCleanup(terminal: AsyncTerminal) =
  inc terminal.cleanups
  dec terminal.cleaning
  if terminal.cleaning == 0:
    for waiter in move(terminal.cleanupWaiters):
      if not waiter.finished:
        waiter.complete()

template withTurn*(terminal: AsyncTerminal, body: untyped) =
  ## Run a setup, a suspend, a resume or an async mode switch, one at a time and
  ## in call order: each can wait long for the terminal, and two at once would
  ## undo each other. A cleanup does not take a turn; it ends the wait of the
  ## one that has it, and the next one starts after it. A call made before the
  ## cleanup ended must then leave the terminal alone (`cleanups`), and returns
  ## after it, so that the caller does not write into its steps. Not
  ## reentrant: public procs take the turn, the `...InTurn` ones expect it.
  block:
    let owner = terminal
    var held = false
    try:
      if not owner.takeTurn():
        await owner.waitForTurn()
      held = true
      while owner.cleaning > 0:
        await owner.waitForCleanup()
      body
      while owner.cleaning > 0:
        await owner.waitForCleanup()
    finally:
      if held:
        owner.endTurn()

proc isLent*(terminal: AsyncTerminal): bool {.inline.} =
  ## Whether the app must leave the terminal alone: another program has it, is
  ## about to get it, or is giving it back.
  terminal.owner in {toLending, toOther, toReturning}

proc isWithOther*(terminal: AsyncTerminal): bool {.inline.} =
  ## Whether another program has the terminal: a suspend is done and no resume
  ## has started.
  terminal.owner == toOther

proc whileOurs*(terminal: AsyncTerminal, cleanups: int): MayWrite =
  ## For a write of the app: says no once a cleanup started after `cleanups` was
  ## read, or while the terminal is lent.
  result = proc(): bool =
    terminal.cleanups == cleanups and not terminal.isLent

proc isSuspended*(terminal: AsyncTerminal): bool {.inline.} =
  ## Check if terminal is currently suspended. Also true after a suspend or a
  ## resume that did not finish. A cleanup does not end a suspend; `resumeAsync`
  ## does, and leaves the modes off then.
  terminal.owner in {toOther, toReturning, toUnsettled}

proc reclaim*(terminal: AsyncTerminal) {.inline.} =
  ## Forget that the terminal was lent, when a run ends.
  terminal.owner = toApp

proc clearPendingInline(terminal: AsyncTerminal) {.inline.} =
  terminal.hasPendingInline = false
  terminal.pendingInlineLines = 0

proc applyTermios(t: var Termios): bool =
  ## `TCSAFLUSH` without its wait for the output to drain, which on macOS blocks
  ## while the terminal is stalled. Drops unread input the same way.
  result = tcsetattr(STDIN_FILENO, TCSANOW, addr t) != -1
  if result:
    discard tcflush(STDIN_FILENO, TCIFLUSH)

proc setRawMode(terminal: AsyncTerminal, reader: AsyncInputReader) =
  if terminal.rawModeEnabled:
    return # Already enabled

  if tcgetattr(STDIN_FILENO, addr terminal.originalTermios) == -1:
    when defined(celinaDebug):
      stderr.writeLine("Warning: Failed to get terminal attributes")
    return

  var raw = terminal.originalTermios
  applyTerminalConfig(raw, getRawModeConfig())

  if not applyTermios(raw):
    when defined(celinaDebug):
      stderr.writeLine("Warning: Failed to set raw mode")
    return

  terminal.rawMode = true
  terminal.rawModeEnabled = true
  if not reader.isNil:
    reader.clearPendingByteAsync()

proc unsetRawMode(terminal: AsyncTerminal, reader: AsyncInputReader) =
  if not terminal.rawModeEnabled:
    return # Not enabled

  if not applyTermios(terminal.originalTermios):
    when defined(celinaDebug):
      stderr.writeLine("Warning: Failed to restore terminal settings")
  terminal.rawMode = false
  terminal.rawModeEnabled = false
  if not reader.isNil:
    reader.clearPendingByteAsync()

proc enableRawMode*(terminal: AsyncTerminal, reader: AsyncInputReader = nil) =
  ## Enable raw mode for direct key input
  ## Best effort - logs errors in debug mode but doesn't raise
  ##
  ## When `reader` is non-nil, drops any UTF-8 resync byte buffered before
  ## the mode transition so it cannot leak across modes as a phantom
  ## keypress.
  ##
  ## **If you own an `AsyncInputReader` you MUST pass it**, otherwise a
  ## resync byte stashed in the previous mode will surface as a phantom
  ## keypress after the toggle. The `nil` default exists only for
  ## standalone terminal users who manage no reader at all.
  ##
  ## Unlike the other modes, it changes at once while suspended, for the time of
  ## the suspend only.
  if terminal.cleaning > 0:
    return # as in `switchBlocking`
  if terminal.owner == toLending:
    terminal.wanted[tmRawMode] = true # for the resume
    return
  terminal.setRawMode(reader)
  if terminal.owner != toOther:
    terminal.wanted[tmRawMode] = terminal.rawModeEnabled

proc disableRawMode*(terminal: AsyncTerminal, reader: AsyncInputReader = nil) =
  ## Disable raw mode, restoring original terminal settings
  ## Best effort - doesn't raise on error to ensure cleanup
  ##
  ## When `reader` is non-nil, drops any UTF-8 resync byte buffered before
  ## the mode transition. Same ownership rule as `enableRawMode`: callers
  ## that hold a reader MUST pass it to avoid a phantom keypress after
  ## the toggle.
  if terminal.owner != toOther:
    terminal.wanted[tmRawMode] = false
  terminal.unsetRawMode(reader)

proc modeSeq(mode: TerminalMode, on: bool): string =
  case mode
  of tmAlternateScreen:
    if on: AlternateScreenEnter else: AlternateScreenExit
  of tmMouse:
    if on:
      enableMouseMode(MouseSGR)
    else:
      disableMouseMode(MouseSGR)
  of tmBracketedPaste:
    if on: BracketedPasteEnable else: BracketedPasteDisable
  of tmFocusEvents:
    if on: FocusEventsEnable else: FocusEventsDisable
  of tmSyncOutput:
    if on: SyncOutputEnable else: SyncOutputDisable
  of tmHiddenCursor:
    if on: HideCursorSeq else: ShowCursorSeq
  of tmRawMode:
    ""

proc flag(terminal: AsyncTerminal, mode: TerminalMode): bool =
  case mode
  of tmAlternateScreen: terminal.alternateScreen
  of tmRawMode: terminal.rawModeEnabled
  of tmMouse: terminal.mouseEnabled
  of tmBracketedPaste: terminal.bracketedPasteEnabled
  of tmFocusEvents: terminal.focusEventsEnabled
  of tmSyncOutput: terminal.syncOutputEnabled
  of tmHiddenCursor: terminal.cursorHidden

proc isSet(terminal: AsyncTerminal, mode: TerminalMode, on: bool): bool =
  ## Whether the terminal is known to have `mode` in the state `on`.
  mode notin terminal.unsure and terminal.flag(mode) == on

proc recordMode(terminal: AsyncTerminal, mode: TerminalMode, on: bool) =
  case mode
  of tmAlternateScreen:
    terminal.alternateScreen = on
    # The other screen has other content.
    terminal.screen.invalidate()
  of tmMouse:
    terminal.mouseEnabled = on
  of tmBracketedPaste:
    terminal.bracketedPasteEnabled = on
  of tmFocusEvents:
    terminal.focusEventsEnabled = on
  of tmSyncOutput:
    terminal.syncOutputEnabled = on
  of tmHiddenCursor:
    terminal.cursorHidden = on
  of tmRawMode:
    discard
  terminal.unsure.excl mode

proc goal(terminal: AsyncTerminal, mode: TerminalMode): bool =
  ## The state `mode` must have now: off while another program has the terminal.
  terminal.wanted[mode] and terminal.owner notin {toLending, toOther}

proc reclaimForSetup*(terminal: AsyncTerminal) =
  ## `reclaim` for a setup, which replaces the resume: the modes that a suspend
  ## turned off are not wanted any more.
  if terminal.isSuspended:
    for mode in TerminalMode:
      terminal.wanted[mode] = terminal.flag(mode)
  terminal.reclaim()

proc wantAllOff(terminal: AsyncTerminal) =
  ## A cleanup overrides every switch still waiting, and the modes to restore.
  ## It does not end a suspend: the other program may still be running.
  reset(terminal.wanted)
  if terminal.owner == toUnsettled:
    terminal.owner = toApp

proc sendBlocking(
    terminal: AsyncTerminal,
    mode: TerminalMode,
    on: bool,
    takeLock = true,
    maxBlockedWaits = WriteMaxBlockedWaits,
): bool =
  ## Best effort: the flag changes only when the sequence went out in full.
  if not terminal.isSet(mode, on):
    terminal.unsure.incl mode
    var ok = false
    if takeLock:
      discard withStdoutLockNow:
        ok = tryWriteOkBlocking(modeSeq(mode, on), maxBlockedWaits)
    else:
      ok = tryWriteOkBlocking(modeSeq(mode, on), maxBlockedWaits)
    if ok:
      terminal.recordMode(mode, on)
      return true
    return false
  true

proc switchBlocking(terminal: AsyncTerminal, mode: TerminalMode, on: bool) =
  # Takes no turn, so it can come during a suspend, a resume or a cleanup.
  if on and terminal.cleaning > 0:
    return # It would outlive the cleanup.
  terminal.wanted[mode] = on
  inc terminal.blockingSwitches[mode]
  if terminal.owner in {toLending, toOther}:
    return
  if terminal.goal(mode) == on:
    discard terminal.sendBlocking(mode, on)

# Alternate screen control
proc enableAlternateScreen*(terminal: AsyncTerminal) =
  ## Switch to alternate screen buffer.
  ## Raises IOError if the sequence cannot be written in full, or while a
  ## cleanup is in progress.
  if terminal.cleaning > 0:
    raise newException(IOError, "A cleanup is in progress")
  let before = terminal.wanted[tmAlternateScreen]
  terminal.wanted[tmAlternateScreen] = true
  if terminal.goal(tmAlternateScreen) and not terminal.isSet(tmAlternateScreen, true):
    var ok = false
    var msg = ""
    let locked = withStdoutLockNow:
      try:
        writeOrRaiseBlocking(AlternateScreenEnter)
        ok = true
      except IOError as e:
        msg = e.msg
    if not locked or not ok:
      terminal.wanted[tmAlternateScreen] = before
      if not locked:
        raise newException(IOError, "Terminal is busy")
      raise newException(IOError, msg)
    terminal.recordMode(tmAlternateScreen, true)
  inc terminal.blockingSwitches[tmAlternateScreen]

proc disableAlternateScreen*(terminal: AsyncTerminal) =
  ## Switch back to main screen buffer.
  ## Best effort - doesn't raise on error to ensure cleanup can complete.
  terminal.switchBlocking(tmAlternateScreen, false)

# Mouse control
proc enableMouse*(terminal: AsyncTerminal) =
  ## Enable mouse reporting.
  ## Best effort - doesn't raise on error.
  terminal.switchBlocking(tmMouse, true)

proc disableMouse*(terminal: AsyncTerminal) =
  ## Disable mouse reporting.
  ## Best effort - doesn't raise on error to ensure cleanup can complete.
  terminal.switchBlocking(tmMouse, false)

# Bracketed paste control
proc enableBracketedPaste*(terminal: AsyncTerminal) =
  ## Enable bracketed paste mode for paste detection.
  ## Best effort - doesn't raise on error.
  terminal.switchBlocking(tmBracketedPaste, true)

proc disableBracketedPaste*(terminal: AsyncTerminal) =
  ## Disable bracketed paste mode.
  ## Best effort - doesn't raise on error to ensure cleanup can complete.
  terminal.switchBlocking(tmBracketedPaste, false)

# Focus events control
proc enableFocusEvents*(terminal: AsyncTerminal) =
  ## Enable focus event reporting (terminal sends ESC[I/O on focus change).
  ## Best effort - doesn't raise on error.
  terminal.switchBlocking(tmFocusEvents, true)

proc disableFocusEvents*(terminal: AsyncTerminal) =
  ## Disable focus event reporting.
  ## Best effort - doesn't raise on error to ensure cleanup can complete.
  terminal.switchBlocking(tmFocusEvents, false)

# Synchronized output control
proc enableSyncOutput*(terminal: AsyncTerminal) =
  ## Enable synchronized output mode (DEC private mode 2026).
  ## Terminal buffers output until mode is disabled, preventing flickering.
  ## Best effort - doesn't raise on error.
  terminal.switchBlocking(tmSyncOutput, true)

proc disableSyncOutput*(terminal: AsyncTerminal) =
  ## Disable synchronized output mode, flushing buffered output.
  ## Best effort - doesn't raise on error to ensure cleanup can complete.
  terminal.switchBlocking(tmSyncOutput, false)

# Asynchronous mode toggles. Async twins of the sync toggles above;
# the sync versions remain for the `cleanup` fallback.
#
# These wait, yielding, for as long as the terminal does not drain: a frame that
# gives up is repaired by the next one, but a lost mode change is not. Calls run
# in order, each in its own turn. A call while suspended counts for the resume.
proc settleAsync(
    terminal: AsyncTerminal,
    mode: TerminalMode,
    cleanups: int,
    maxBlockedWaits = WriteMaxBlockedWaits,
    retry = true,
) {.async.} =
  ## Bring `mode` to its `goal`, which a blocking switch or a cleanup may change
  ## meanwhile. Waits for the terminal to drain, or tries once without `retry`.
  ## Gives up on a hard error, and once a cleanup started after `cleanups` was
  ## read, except to undo what it sent itself.
  ##
  ## The flag changes under the stdout lock, and only when the sequence went out
  ## in full, so a later writer sees the flag that matches the terminal.
  if terminal.isSet(mode, terminal.goal(mode)):
    return
  let
    stop = new(StreamStop)
    progress = new(int)
  var
    sent = false
    done = false
  while not done:
    withStdoutLock:
      let on = terminal.goal(mode)
      done = terminal.isSet(mode, on) or (terminal.cleanups != cleanups and not sent)
      if not done:
        let wasOff = on and mode notin terminal.unsure
        terminal.unsure.incl mode
        progress[] = 0
        try:
          let data = modeSeq(mode, on)
          let written = await writeStreamLocked(
            data, {}, maxBlockedWaits, stop, progress = progress
          )
          if written == data.len:
            terminal.recordMode(mode, on)
            sent = true
          else:
            done = not retry or stop[] != ssStalled or terminal.cleanups != cleanups
        finally:
          # Still off when no byte went out, so a cleanup has nothing to undo:
          # leaving an alternate screen never entered moves the cursor. Kept for
          # a blocking switch that came meanwhile and is to be sent again.
          if wasOff and progress[] == 0 and
              (terminal.goal(mode) == on or terminal.cleanups != cleanups):
            terminal.unsure.excl mode

proc settleAlternateScreenAsync(terminal: AsyncTerminal, cleanups: int) {.async.} =
  ## Raises IOError if the alternate screen is wanted but not on at the end.
  let on = terminal.goal(tmAlternateScreen)
  await terminal.settleAsync(tmAlternateScreen, cleanups)
  if on and
      (terminal.cleanups != cleanups or not terminal.isSet(tmAlternateScreen, true)):
    raise newException(IOError, "Could not switch to the alternate screen")

proc turnOnInTurn*(terminal: AsyncTerminal, mode: TerminalMode) {.async.} =
  ## The async enables within `withTurn`. Raises IOError only for the alternate
  ## screen.
  if mode == tmRawMode:
    raise newException(ValueError, "Raw mode is toggled with enableRawMode")
  terminal.wanted[mode] = true
  if mode == tmHiddenCursor:
    terminal.unsure.incl mode
  if mode == tmAlternateScreen:
    await terminal.settleAlternateScreenAsync(terminal.cleanups)
  else:
    await terminal.settleAsync(mode, terminal.cleanups)

proc switchAsync(terminal: AsyncTerminal, mode: TerminalMode, on: bool) {.async.} =
  let
    cleanups = terminal.cleanups
    blockingSwitches = terminal.blockingSwitches[mode]
  terminal.withTurn:
    if terminal.cleanups != cleanups:
      # A cleanup while this waited for its turn turned the modes off.
      if on and mode == tmAlternateScreen:
        raise newException(IOError, "A cleanup came before the alternate screen")
    else:
      if terminal.blockingSwitches[mode] == blockingSwitches:
        terminal.wanted[mode] = on
      elif on and mode == tmAlternateScreen and not terminal.wanted[mode]:
        raise newException(IOError, "The alternate screen was left meanwhile")
      # While suspended that is all: the resume sends it.
      if terminal.owner notin {toLending, toOther} and terminal.goal(mode) == on:
        try:
          if mode == tmAlternateScreen:
            await terminal.settleAlternateScreenAsync(cleanups)
          else:
            await terminal.settleAsync(mode, cleanups)
        except CatchableError as e:
          # Cancelled or failed: the caller does not count on it any more.
          if terminal.cleanups == cleanups and terminal.wanted[mode] == on:
            terminal.wanted[mode] = terminal.flag(mode)
          raise e

proc owesModes*(terminal: AsyncTerminal): bool {.inline.} =
  ## Whether `settleOwedAsync` has something to send.
  terminal.owner == toApp and not terminal.turnTaken and
    terminal.unsure - {tmHiddenCursor} != {}

proc settleOwedAsync*(terminal: AsyncTerminal) {.async.} =
  ## Send the switches that a blocking proc gave up on, without waiting for the
  ## terminal to drain.
  let cleanups = terminal.cleanups
  terminal.withTurn:
    for mode in TerminalMode:
      if mode in terminal.unsure - {tmHiddenCursor} and terminal.owner == toApp and
          terminal.cleanups == cleanups:
        await terminal.settleAsync(mode, cleanups, maxBlockedWaits = 1, retry = false)

proc enableAlternateScreenAsync*(terminal: AsyncTerminal) {.async.} =
  ## Switch to alternate screen buffer asynchronously, waiting as long as the
  ## terminal does not drain. Raises IOError if the sequence cannot be written
  ## in full, or if a cleanup or a blocking call that leaves the alternate screen
  ## comes first.
  await terminal.switchAsync(tmAlternateScreen, true)

proc disableAlternateScreenAsync*(terminal: AsyncTerminal) {.async.} =
  ## Switch back to main screen buffer asynchronously.
  ## Best effort - doesn't raise on error. Waits as long as the terminal does not
  ## drain, or until a cleanup starts.
  await terminal.switchAsync(tmAlternateScreen, false)

proc enableMouseAsync*(terminal: AsyncTerminal) {.async.} =
  ## Enable mouse reporting asynchronously.
  ## Best effort - doesn't raise on error. Waits as long as the terminal does not
  ## drain, or until a cleanup starts.
  await terminal.switchAsync(tmMouse, true)

proc disableMouseAsync*(terminal: AsyncTerminal) {.async.} =
  ## Disable mouse reporting asynchronously.
  ## Best effort - doesn't raise on error. Waits as long as the terminal does not
  ## drain, or until a cleanup starts.
  await terminal.switchAsync(tmMouse, false)

proc enableBracketedPasteAsync*(terminal: AsyncTerminal) {.async.} =
  ## Enable bracketed paste mode asynchronously.
  ## Best effort - doesn't raise on error. Waits as long as the terminal does not
  ## drain, or until a cleanup starts.
  await terminal.switchAsync(tmBracketedPaste, true)

proc disableBracketedPasteAsync*(terminal: AsyncTerminal) {.async.} =
  ## Disable bracketed paste mode asynchronously.
  ## Best effort - doesn't raise on error. Waits as long as the terminal does not
  ## drain, or until a cleanup starts.
  await terminal.switchAsync(tmBracketedPaste, false)

proc enableFocusEventsAsync*(terminal: AsyncTerminal) {.async.} =
  ## Enable focus event reporting asynchronously.
  ## Best effort - doesn't raise on error. Waits as long as the terminal does not
  ## drain, or until a cleanup starts.
  await terminal.switchAsync(tmFocusEvents, true)

proc disableFocusEventsAsync*(terminal: AsyncTerminal) {.async.} =
  ## Disable focus event reporting asynchronously.
  ## Best effort - doesn't raise on error. Waits as long as the terminal does not
  ## drain, or until a cleanup starts.
  await terminal.switchAsync(tmFocusEvents, false)

proc enableSyncOutputAsync*(terminal: AsyncTerminal) {.async.} =
  ## Enable synchronized output mode asynchronously.
  ## Best effort - doesn't raise on error. Waits as long as the terminal does not
  ## drain, or until a cleanup starts.
  await terminal.switchAsync(tmSyncOutput, true)

proc disableSyncOutputAsync*(terminal: AsyncTerminal) {.async.} =
  ## Disable synchronized output mode asynchronously.
  ## Best effort - doesn't raise on error. Waits as long as the terminal does not
  ## drain, or until a cleanup starts.
  await terminal.switchAsync(tmSyncOutput, false)

# Window title control
# Trailing `await sleepMs(0)` keeps tight loops from monopolizing the event loop.
proc setWindowTitleAsync*(title: string) {.async.} =
  ## Set the terminal window title and icon name
  ## Supported by almost all terminal emulators
  await tryWriteAsync(makeWindowTitleSeq(title))
  await sleepMs(0)

proc setIconNameAsync*(name: string) {.async.} =
  ## Set the terminal icon name only
  await tryWriteAsync(makeIconNameSeq(name))
  await sleepMs(0)

proc setTitleOnlyAsync*(title: string) {.async.} =
  ## Set the terminal window title only (not icon name)
  await tryWriteAsync(makeTitleOnlySeq(title))
  await sleepMs(0)

# Async cursor control. Best-effort via `tryWriteAsync`/`writeOrRaiseAsync`.
# Trailing `await sleepMs(0)` keeps tight loops from monopolizing the event loop.
proc hideCursorAsync*() {.async.} =
  ## Hide the cursor asynchronously
  await tryWriteAsync(HideCursorSeq)
  await sleepMs(0)

proc showCursorAsync*() {.async.} =
  ## Show the cursor asynchronously
  await tryWriteAsync(ShowCursorSeq)
  await sleepMs(0)

proc setCursorPositionAsync*(x, y: int) {.async.} =
  ## Set cursor position asynchronously (0-based coordinates; converted to 1-based ANSI coordinates internally)
  await tryWriteAsync(makeCursorPositionSeq(x, y))
  await sleepMs(0)

proc setCursorPositionAsync*(pos: Position) {.async.} =
  ## Set cursor position asynchronously
  await tryWriteAsync(makeCursorPositionSeq(pos))
  await sleepMs(0)

proc showCursorAtAsync*(x, y: int) {.async.} =
  ## Set cursor position and show it asynchronously
  await tryWriteAsync(makeCursorPositionSeq(x, y) & ShowCursorSeq)
  await sleepMs(0)

proc showCursorAtAsync*(pos: Position) {.async.} =
  ## Set cursor position and show it asynchronously
  await tryWriteAsync(makeCursorPositionSeq(pos) & ShowCursorSeq)
  await sleepMs(0)

proc saveCursorAsync*() {.async.} =
  ## Save current cursor position asynchronously
  await tryWriteAsync(SaveCursorSeq)
  await sleepMs(0)

proc restoreCursorAsync*() {.async.} =
  ## Restore previously saved cursor position asynchronously
  await tryWriteAsync(RestoreCursorSeq)
  await sleepMs(0)

proc moveCursorUpAsync*(steps: int = 1) {.async.} =
  ## Move cursor up by specified steps asynchronously
  await tryWriteAsync(makeCursorMoveSeq(CursorUpSeq, steps))
  await sleepMs(0)

proc moveCursorDownAsync*(steps: int = 1) {.async.} =
  ## Move cursor down by specified steps asynchronously
  await tryWriteAsync(makeCursorMoveSeq(CursorDownSeq, steps))
  await sleepMs(0)

proc moveCursorLeftAsync*(steps: int = 1) {.async.} =
  ## Move cursor left by specified steps asynchronously
  await tryWriteAsync(makeCursorMoveSeq(CursorLeftSeq, steps))
  await sleepMs(0)

proc moveCursorRightAsync*(steps: int = 1) {.async.} =
  ## Move cursor right by specified steps asynchronously
  await tryWriteAsync(makeCursorMoveSeq(CursorRightSeq, steps))
  await sleepMs(0)

proc moveCursorAsync*(dx, dy: int) {.async.} =
  ## Move cursor relatively by dx, dy asynchronously.
  ## The vertical and horizontal moves are concatenated into a single
  ## `tryWriteAsync` (one `posix.write`, one trailing yield) rather than
  ## delegating to the per-axis movers, which would emit two writes and yield
  ## the event loop twice for a diagonal move.
  var moveSeq = ""
  if dy < 0:
    moveSeq.add(makeCursorMoveSeq(CursorUpSeq, -dy))
  elif dy > 0:
    moveSeq.add(makeCursorMoveSeq(CursorDownSeq, dy))

  if dx < 0:
    moveSeq.add(makeCursorMoveSeq(CursorLeftSeq, -dx))
  elif dx > 0:
    moveSeq.add(makeCursorMoveSeq(CursorRightSeq, dx))

  if moveSeq.len > 0:
    await tryWriteAsync(moveSeq)
    await sleepMs(0)

proc setCursorStyleAsync*(style: CursorStyle) {.async.} =
  ## Set cursor appearance style asynchronously. Not tracked, like the sync
  ## `setCursorStyle`: when drawing through celina, pass the style to
  ## `drawWithCursorAsync` or `app.setCursorStyle` instead.
  await tryWriteAsync(getCursorStyleSeq(style))
  await sleepMs(0)

# Async screen control. Full clears are critical (`writeOrRaiseAsync`);
# partial-line clear is best-effort (mirrors the sync split).
proc clearScreenAsync*() {.async.} =
  ## Clear the entire screen asynchronously.
  ## Does not move the cursor (matches the synchronous `clearScreen`).
  ##
  ## Does not update an `AsyncTerminal`'s `lastBuffer`, so a later draw diffs
  ## against content that is gone. Use `terminal.clearScreenAsync()` when
  ## drawing, or `terminal.invalidate()` when the next frame must not be a diff.
  await writeOrRaiseAsync(ClearScreenSeq)
  await sleepMs(0)

proc clearScreenAsync*(terminal: AsyncTerminal) {.async.} =
  ## Clear the entire screen asynchronously and record it as blank, so the
  ## next draw writes only the cells that are not blank. Resets SGR first, and
  ## the output stream sends the reset of a cut write first. Does not move the
  ## cursor (matches the synchronous `Terminal.clearScreen`). An inline
  ## viewport is cleared from its first row down instead, and the cursor is
  ## left there.
  ##
  ## Raises IOError if the clear cannot be written in full. A clear that sent
  ## nothing keeps the screen known; a partial one leaves it unknown, so the
  ## next draw is a full render. A cancel propagates and has the same effect.
  ## Also raises IOError, writing nothing, while another program has the terminal
  ## or when a cleanup starts before the clear goes out.
  let
    stop = new(StreamStop)
    mayWrite = terminal.whileOurs(terminal.cleanups)
  withStdoutLock:
    var plan = terminal.screen.planClear(terminal.viewportSize)
    var outcome = swPartial # a cancel mid-write counts as partial
    try:
      let written = await writeStreamLocked(
        plan.bytes, plan.onPartial, stop = stop, mayWrite = mayWrite
      )
      outcome = outcomeOf(written, plan.bytes.len)
      raiseIfShortWrite(written, plan.bytes.len, stop[])
    finally:
      terminal.screen.finishClear(plan, outcome)
  # Yield, as the other write helpers do: a clear that neither blocks nor finds
  # the lock held would otherwise never suspend.
  await sleepMs(0)

proc clearLineAsync*() {.async.} =
  ## Clear the current line asynchronously
  ##
  ## Does not update an `AsyncTerminal`'s `lastBuffer`: call
  ## `terminal.invalidate()` if the next draw must not be a diff against it.
  await writeOrRaiseAsync(ClearLineSeq)
  await sleepMs(0)

proc clearToEndOfLineAsync*() {.async.} =
  ## Clear from cursor to end of line asynchronously
  await writeOrRaiseAsync(ClearToEndOfLineSeq)
  await sleepMs(0)

proc clearToStartOfLineAsync*() {.async.} =
  ## Clear from start of line to cursor asynchronously
  await tryWriteAsync(ClearToStartOfLineSeq)
  await sleepMs(0)

# Async buffer rendering
proc renderCellAsync*(cell: Cell, x, y: int) {.async.} =
  ## Render a single cell at the specified position asynchronously.
  ## Best-effort (matching the sync `renderCell`): a transient tty hiccup is
  ## logged under `-d:celinaDebug` rather than raising. The cursor move, style,
  ## symbol and reset are concatenated into one `tryWriteAsync` so the cell is
  ## emitted atomically (one `posix.write`) instead of four separately-awaited
  ## fragments that another task's output could interleave with.
  ##
  ## Ends with a cooperative `await sleepMs(0)` so a tight loop of cell renders
  ## does not monopolize the event loop (restores the yield that the previous
  ## `setCursorPositionAsync`-based implementation provided).
  let styleSeq = cell.style.toAnsiSequence()

  var output = makeCursorPositionSeq(x, y)
  if styleSeq.len > 0:
    output.add(styleSeq)
  output.addSanitizedCellSymbol(cell.symbol)
  if styleSeq.len > 0:
    output.add(resetSequence())

  await tryWriteAsync(output)
  await sleepMs(0)

# The frame protocol, in one place per backend: plan, write, record. Each public
# entry point is a wrapper that picks its options and maps the outcome (raise, or
# ignore and keep the previous cursor style).
#
# Planning, writing and recording happen under one hold of the stdout lock, so a
# frame is built against the screen state the previous writer left: a writer that
# failed partway makes the frame that waited behind it a full render, and two
# concurrent draws cannot leave a diff built against a `lastBuffer` that another
# task has since replaced. There is no `except` here, so a chronos cancel
# propagates to the caller; the screen state still records the partial write.

proc presentFrame(
    terminal: AsyncTerminal, buffer: Buffer, cursor: CursorRequest, force: bool
): Future[Presented] {.async.} =
  ## Plan, write and record one frame of `buffer`, whose content the caller
  ## keeps (copy semantics). `force` marks the screen unknown first, so the
  ## frame is a full render. A failed write comes back as the outcome; only a
  ## cancel raises.
  var
    outcome = swPartial # a cancel mid-write counts as a partial write
    style: CursorStyle # set under the lock
  withStdoutLock:
    if force:
      terminal.screen.invalidate()
    var plan = terminal.screen.planFrame(buffer, cursor, not terminal.syncOutputEnabled)
    terminal.screen.markSent(plan)
    try:
      let written = await writeStreamLocked(plan.bytes, plan.onPartial)
      outcome = outcomeOf(written, plan.bytes.len)
    finally:
      # No `await` in here: a `finally` that suspends cannot be nested in
      # `withStdoutLock`'s own.
      terminal.screen.finish(plan, buffer, outcome)
    style = plan.appliedStyle(outcome)
  Presented(outcome: outcome, style: style)

proc presentFrameAdopt(
    terminal: AsyncTerminal,
    asyncBuffer: async_buffer.AsyncBuffer,
    cursor: CursorRequest,
    force: bool,
): Future[Presented] {.async.} =
  ## `presentFrame` for the live grid of a renderer-owned `AsyncBuffer`, which
  ## the caller re-fills every frame. The frame is staged before the write (see
  ## `stage` and `finishAdopt`), so a task that mutates the grid during a
  ## flow-controlled write cannot desync `lastBuffer` from the bytes that went
  ## out. Writes nothing (`swNone`) while another program has the terminal.
  var
    outcome = swPartial # a cancel mid-write counts as a partial write
    style: CursorStyle # set under the lock
  withStdoutLock:
    # Under the lock: a suspend can start while this waits for it.
    if terminal.isLent:
      return Presented(outcome: swNone, style: terminal.screen.cursorStyle)
    asyncBuffer.withBuffer:
      if force:
        terminal.screen.invalidate()
      var plan =
        terminal.screen.planFrame(buffer, cursor, not terminal.syncOutputEnabled)
      terminal.screen.markSent(plan)
      terminal.screen.stage(plan, buffer)
      try:
        let written = await writeStreamLocked(plan.bytes, plan.onPartial)
        outcome = outcomeOf(written, plan.bytes.len)
      finally:
        terminal.screen.finishAdopt(plan, buffer, outcome)
      style = plan.appliedStyle(outcome)
  Presented(outcome: outcome, style: style)

proc renderAsync*(terminal: AsyncTerminal, buffer: Buffer) {.async.} =
  ## Render a buffer to the terminal asynchronously using differential updates
  ## Output is automatically wrapped with synchronized output sequences (DEC mode 2026)
  ## to prevent flickering on supported terminals, unless the app enabled that
  ## mode itself.
  ##
  ## Low-level API: raises `TerminalError` if the frame cannot be written in full
  ## (a truncated frame on a wedged tty), matching the sync `render`. A partial
  ## or cancelled write leaves the screen unknown, so the next frame renders in
  ## full; one that sent nothing keeps it known. The high-level `AsyncApp` render
  ## path goes through `drawWithCursorAdoptAsync`, which ignores the failure and
  ## retries instead of propagating.
  let presented = await terminal.presentFrame(buffer, noCursor, false)
  if presented.outcome != swAll:
    raise newTerminalError("Failed to render buffer: terminal write truncated")

proc renderFullAsync*(terminal: AsyncTerminal, buffer: Buffer) {.async.} =
  ## Force a full async render of the buffer
  ## Output is automatically wrapped with synchronized output sequences (DEC mode 2026)
  ## to prevent flickering on supported terminals, unless the app enabled that
  ## mode itself.
  ##
  ## Low-level API: raises `TerminalError` if the frame cannot be written in full,
  ## matching the sync `renderFull`. A partial or cancelled write leaves the
  ## screen unknown.
  let presented = await terminal.presentFrame(buffer, noCursor, true)
  if presented.outcome != swAll:
    raise newTerminalError("Failed to render full buffer: terminal write truncated")

# Terminal setup and cleanup
proc cleanupAsync*(terminal: AsyncTerminal, reader: AsyncInputReader = nil) {.async.}

proc storePendingInline(
    terminal: AsyncTerminal, anchor: InlineAnchor, lines: int
) {.inline.} =
  terminal.pendingInlineAnchor = anchor
  terminal.pendingInlineLines = lines
  terminal.pendingInlineTermSize = terminal.size
  terminal.hasPendingInline = true

proc writeInlineLinesAsync(
    terminal: AsyncTerminal,
    lines: int,
    cleanups: int,
    waitOnStall: bool,
    writtenTotal: ref int,
): Future[void] {.async.} =
  ## Write line feeds for an inline placement, resuming from the bytes already
  ## sent. Adds the newlines written to `writtenTotal`, also when cancelled or
  ## aborted; stops after a stalled try when `waitOnStall` is false.
  let mayWrite = terminal.whileOurs(cleanups)
  var remaining = lines
  while remaining > 0:
    let
      stop = new(StreamStop)
      progress = new(int)
    try:
      withStdoutLock:
        discard await writeStreamLocked(
          "\n".repeat(remaining),
          {},
          stop = stop,
          progress = progress,
          mayWrite = mayWrite,
        )
    except CatchableError as e:
      writtenTotal[] += progress[]
      raise e
    writtenTotal[] += progress[]
    remaining -= progress[]
    if not mayWrite():
      raise newException(TerminalAbortedError, "Inline placement was aborted")
    if remaining > 0:
      if stop[] != ssStalled:
        raiseIfShortWrite(progress[], progress[] + remaining, stop[])
      if not waitOnStall:
        break

proc placeInlineAsync(
    terminal: AsyncTerminal, anchor: InlineAnchor, cleanups: int, waitOnStall: bool
) {.async.} =
  let written = new(int)
  if anchor.lines > 0:
    try:
      await terminal.writeInlineLinesAsync(anchor.lines, cleanups, waitOnStall, written)
    except CatchableError as e:
      if written[] < anchor.lines:
        storePendingInline(terminal, anchor, anchor.lines - written[])
      raise e
  if written[] < anchor.lines:
    storePendingInline(terminal, anchor, anchor.lines - written[])
    raise newException(StdoutStalledError, "Inline placement stalled")
  if terminal.cleanups != cleanups or terminal.isLent:
    raise newException(TerminalAbortedError, "Inline placement was aborted")
  clearPendingInline(terminal)
  terminal.screen.enterInline(anchor)

proc anchorInlineAsync*(
    terminal: AsyncTerminal, reader: AsyncInputReader, height: int
) {.async.} =
  ## Async `Terminal.anchorInline`, reading the reply through `reader`.
  ## Raises `IOError` if the terminal does not drain, a cleanup starts, or the
  ## terminal is handed over meanwhile.
  terminal.inlineHeight = height
  let cleanups = terminal.cleanups
  if terminal.isLent:
    raise newException(TerminalAbortedError, "Terminal was lent")
  let reply = await reader.queryCursorPositionOrRaiseAsync(
    InlineQueryTimeoutMs, terminal.whileOurs(cleanups)
  )
  if terminal.cleanups != cleanups or terminal.isLent:
    raise newException(TerminalAbortedError, "Inline anchor was aborted")
  terminal.cursorReplies = reply.isSome
  await terminal.placeInlineAsync(
    planStart(reply, terminal.size.height, height), cleanups, waitOnStall = true
  )

proc reanchorInlineAsync*(terminal: AsyncTerminal, reader: AsyncInputReader) {.async.} =
  ## Async `Terminal.reanchorInline`, reading the reply through `reader`.
  ## Raises IOError when the query cannot be sent, which says nothing about
  ## whether the terminal answers.
  let cleanups = terminal.cleanups
  if terminal.isLent:
    raise newException(TerminalAbortedError, "Terminal was lent")
  try:
    if terminal.hasPendingInline:
      let desiredHeight = max(min(terminal.inlineHeight, terminal.size.height), 1)
      if terminal.pendingInlineAnchor.height == desiredHeight and
          terminal.pendingInlineTermSize == terminal.size:
        # Another width can reflow the lines above and move the cursor.
        let anchor = terminal.pendingInlineAnchor
        let lines = terminal.pendingInlineLines
        let written = new(int)
        try:
          await terminal.writeInlineLinesAsync(lines, cleanups, false, written)
        except CatchableError as e:
          terminal.pendingInlineLines = max(lines - written[], 0)
          if terminal.pendingInlineLines == 0:
            clearPendingInline(terminal)
          raise e
        terminal.pendingInlineLines = lines - written[]
        if terminal.pendingInlineLines > 0:
          raise newException(StdoutStalledError, "Inline placement stalled")
        clearPendingInline(terminal)
        if terminal.cleanups != cleanups or terminal.isLent:
          raise newException(TerminalAbortedError, "Inline reanchor was aborted")
        terminal.screen.enterInline(anchor)
        return
      clearPendingInline(terminal)
    let termHeight = terminal.size.height
    if terminal.cursorReplies:
      let reply = await reader.queryCursorPositionOrRaiseAsync(
        InlineQueryTimeoutMs, terminal.whileOurs(cleanups)
      )
      if terminal.cleanups != cleanups or terminal.isLent:
        raise newException(TerminalAbortedError, "Inline reanchor was aborted")
      terminal.cursorReplies = reply.isSome
      if reply.isSome:
        await terminal.placeInlineAsync(
          planInline(
            reply, terminal.screen.cursorRow, termHeight, terminal.inlineHeight
          ),
          cleanups,
          waitOnStall = false,
        )
        return
    await terminal.placeInlineAsync(
      planBottom(terminal.screen.cursorRow, termHeight, terminal.inlineHeight),
      cleanups,
      waitOnStall = false,
    )
  except TerminalAbortedError as e:
    clearPendingInline(terminal)
    raise e

proc dropExitMove*(terminal: AsyncTerminal) =
  ## Forget an exit move that did not go out: after the run, other output may
  ## have moved the viewport.
  discard terminal.screen.takeExitMove()

proc cleanupCount*(terminal: AsyncTerminal): int {.inline.} =
  ## Changes when a cleanup starts or ends, for `raiseIfCleanedSince`.
  terminal.cleanups

proc raiseIfCleanedSince*(terminal: AsyncTerminal, cleanups: int) =
  ## Raises IOError if a cleanup ran after `cleanups` was read. A setup
  ## calls it before each step: one that waited for the terminal must not go on
  ## after the terminal was handed back.
  if terminal.cleanups != cleanups:
    raise newException(IOError, "A cleanup ended the terminal setup")

proc setupInTurn(
    terminal: AsyncTerminal,
    reader: AsyncInputReader,
    cleanups: int,
    extraModes: set[TerminalMode] = {},
) {.async.} =
  terminal.raiseIfCleanedSince(cleanups)
  terminal.reclaimForSetup()
  clearPendingInline(terminal)
  try:
    await terminal.turnOnInTurn(tmAlternateScreen)
    terminal.raiseIfCleanedSince(cleanups)
    terminal.enableRawMode(reader)
    # Size first: the clear records a blank screen at the current size.
    terminal.updateSize()
    untilSent:
      terminal.raiseIfCleanedSince(cleanups)
      await terminal.clearScreenAsync()
    terminal.raiseIfCleanedSince(cleanups)
    for mode in extraModes:
      await terminal.turnOnInTurn(mode)
      await sleepMs(0)
      terminal.raiseIfCleanedSince(cleanups)
  except CatchableError as e:
    # Report the setup error, not a cancel from cleanup. A cleanup that ended
    # the setup did the rollback already.
    if terminal.cleanups == cleanups:
      try:
        await terminal.cleanupAsync(reader)
      except CatchableError:
        discard
    raise e

proc setupAsync*(terminal: AsyncTerminal, reader: AsyncInputReader = nil) {.async.} =
  ## Setup terminal for CLI mode asynchronously.
  ##
  ## Best-effort atomicity: if a step fails after an earlier one already took
  ## effect, the applied steps are rolled back via `cleanupAsync` before the
  ## error propagates. This keeps the shell from being stranded in the
  ## alternate screen or raw mode after a failed setup.
  ##
  ## Waits as long as the terminal does not drain, and for a suspend or a resume
  ## in progress. Raises IOError if a cleanup starts meanwhile.
  let cleanups = terminal.cleanups
  terminal.withTurn:
    await terminal.setupInTurn(reader, cleanups)

proc setupWithHiddenCursorAsync*(
    terminal: AsyncTerminal, reader: AsyncInputReader = nil
) {.async.} =
  ## Setup terminal for CLI mode with cursor hidden asynchronously
  let cleanups = terminal.cleanups
  terminal.withTurn:
    await terminal.setupInTurn(reader, cleanups, {tmHiddenCursor})

proc setupWithMouseAsync*(
    terminal: AsyncTerminal, reader: AsyncInputReader = nil
) {.async.} =
  ## Setup terminal for CLI mode with mouse support asynchronously
  let cleanups = terminal.cleanups
  terminal.withTurn:
    await terminal.setupInTurn(reader, cleanups, {tmMouse})

proc setupWithPasteAsync*(
    terminal: AsyncTerminal, reader: AsyncInputReader = nil
) {.async.} =
  ## Setup terminal for CLI mode with bracketed paste support asynchronously
  let cleanups = terminal.cleanups
  terminal.withTurn:
    await terminal.setupInTurn(reader, cleanups, {tmBracketedPaste})

proc setupWithMouseAndPasteAsync*(
    terminal: AsyncTerminal, reader: AsyncInputReader = nil
) {.async.} =
  ## Setup terminal for CLI mode with mouse and bracketed paste support asynchronously
  let cleanups = terminal.cleanups
  terminal.withTurn:
    await terminal.setupInTurn(reader, cleanups, {tmMouse, tmBracketedPaste})

proc writeCursorResetAsync(
    terminal: AsyncTerminal,
    maxBlockedWaits = WriteMaxBlockedWaits,
    stop: ref StreamStop = nil,
): Future[bool] {.async.} =
  ## Returns whether nothing is owed any more. Frames mark their style before
  ## the write, so nothing owed means no wait behind a frame in flight.
  if terminal.screen.cursorReset().len == 0:
    terminal.screen.recordCursorReset(swAll)
    return true
  var outcome = swPartial # a cancel mid-write leaves the reset owed
  withStdoutLock:
    let bytes = terminal.screen.cursorReset()
    try:
      let written = await writeStreamLocked(bytes, {}, maxBlockedWaits, stop)
      outcome = outcomeOf(written, bytes.len)
    finally:
      terminal.screen.recordCursorReset(outcome)
  return outcome == swAll

proc runDisableSequence(
    terminal: AsyncTerminal, reader: AsyncInputReader, budget: var WriteBudget
) =
  ## LIFO disable sequence of the sync `cleanup`. A mode added here belongs in
  ## `EmergencyResetSeq` too. Goes by what the terminal has, also while
  ## suspended.
  ##
  ## Each step is guarded individually so one failure cannot skip the rest. The
  ## steps are all best-effort and do not raise, but the guard is kept
  ## defensively so a future change to one (or an unexpected exception from a
  ## system call) cannot abort the rest of cleanup.
  for mode in countdown(tmSyncOutput, tmAlternateScreen):
    try:
      if mode == tmRawMode:
        terminal.unsetRawMode(reader)
      else:
        if not terminal.sendBlocking(
          mode, false, takeLock = false, maxBlockedWaits = budget.maxBlockedWaits
        ):
          budget.degradeWriteBudget()
    except CatchableError:
      discard

proc cleanup*(terminal: AsyncTerminal, reader: AsyncInputReader = nil) =
  ## Synchronous cleanup variant for a crash hook or an unhandled-exception
  ## hook, where the event loop is unavailable.
  ##
  ## Mirrors `cleanupAsync` but uses blocking writes. Uses the sync
  ## `runDisableSequence` and one shared wait budget across its steps. The
  ## blocking writes are best-effort and never raise, so no `try/except` is
  ## needed around the cursor restore. The first write sends the reset a cut
  ## frame needs, so nothing has to be prepended here.
  ##
  ## A signal handler must use `emergencyRestore` instead: it writes straight to
  ## the fd, which a signal handler needs. See `Terminal.emergencyRestore`.
  inc terminal.cleanups
  abortWaitingWrite()
  terminal.wantAllOff()
  clearPendingInline(terminal)
  # A frame waiting mid-write has not marked the reset it needs yet.
  if isStdoutLocked():
    setPendingReset({srAbort, srOsc8, srSgr, srSyncEnd})
  var budget = initWriteBudget()
  let exitMove = terminal.screen.takeExitMove()
  if not tryWriteOkBlocking(exitMove, budget.maxBlockedWaits):
    terminal.screen.rearmExitMove()
    budget.degradeWriteBudget()
  let resetBytes = terminal.screen.cursorReset()
  let resetWritten = writeStdoutBlocking(resetBytes, budget.maxBlockedWaits)
  terminal.screen.recordCursorReset(outcomeOf(resetWritten, resetBytes.len))
  budget.noteWrite(resetWritten, resetBytes.len)
  terminal.unsure.incl tmHiddenCursor
  if not terminal.sendBlocking(
    tmHiddenCursor, false, takeLock = false, maxBlockedWaits = budget.maxBlockedWaits
  ):
    budget.degradeWriteBudget()
  runDisableSequence(terminal, reader, budget)

proc clearModeFlags(terminal: AsyncTerminal) =
  ## Mark the modes `EmergencyResetSeq` turns off as disabled.
  for mode in tmMouse .. tmHiddenCursor:
    terminal.recordMode(mode, false)

proc disableRawModeQuietly(terminal: AsyncTerminal, reader: AsyncInputReader) =
  # unsetRawMode can raise from its celinaDebug stderr warnings.
  try:
    terminal.unsetRawMode(reader)
  except CatchableError:
    discard

const AbortedAltScreenTail = AbortPartialSeq & EmergencyAltScreenTail
  ## The reset or cursor reset before the tail may have stopped partway.

proc emergencyRestore*(terminal: AsyncTerminal, reader: AsyncInputReader = nil) =
  ## Restore the terminal from a signal handler or crash hook, where a frame
  ## may have been cut off mid-write. See `Terminal.emergencyRestore`.
  ## Keeps the LIFO order: the modes go off first, then raw mode, then the
  ## alternate screen. A mode flag is cleared only once its disable went out
  ## in full, so a later cleanup retries a failed one. The screen is marked
  ## unknown, so a caller that keeps drawing after this redraws in full. Never
  ## raises. The alternate-screen exit starts with its own abort. As with
  ## `cleanup`, a setup, suspend, resume or mode switch still waiting ends.
  inc terminal.cleanups
  abortWaitingWrite()
  terminal.wantAllOff()
  clearPendingInline(terminal)
  terminal.screen.invalidate()
  terminal.unsure.incl tmHiddenCursor
  let fd = streamFd()
  if writeAllBlocking(fd, EmergencyResetSeq, makeNonBlocking = true) ==
      EmergencyResetSeq.len:
    terminal.clearModeFlags()
    if terminal.screen.cursorResetOwed:
      terminal.screen.recordCursorReset(
        outcomeOf(
          writeAllBlocking(fd, CursorStyleDefault, makeNonBlocking = true),
          CursorStyleDefault.len,
        )
      )
  terminal.disableRawModeQuietly(reader)
  if not terminal.isSet(tmAlternateScreen, false):
    if writeAllBlocking(fd, AbortedAltScreenTail, makeNonBlocking = true) ==
        AbortedAltScreenTail.len:
      terminal.recordMode(tmAlternateScreen, false)

when hasChronos:
  proc emergencyRestoreAsync(
      terminal: AsyncTerminal, reader: AsyncInputReader
  ) {.async.} =
    ## `emergencyRestore` through the async stdout lock, for a cancelled
    ## `cleanupAsync`. Like the blocking twin it marks the screen unknown, so a
    ## caller that keeps drawing after this redraws in full — it matters most
    ## here, where the alternate screen is left. Waits one budget at most, as
    ## `cleanupStepsAsync` does. Never raises.
    clearPendingInline(terminal)
    terminal.screen.invalidate()
    terminal.unsure.incl tmHiddenCursor
    var waits = 1
    try:
      if (await writeStdoutAsync(EmergencyResetSeq)) == EmergencyResetSeq.len:
        terminal.clearModeFlags()
        if await terminal.writeCursorResetAsync():
          waits = WriteMaxBlockedWaits
    except CatchableError:
      discard
    terminal.disableRawModeQuietly(reader)
    # Rechecked: a blocking fallback in `cleanupAsync` may have left it already.
    if not terminal.isSet(tmAlternateScreen, false):
      try:
        if (await writeStdoutAsync(EmergencyAltScreenTail, waits)) ==
            EmergencyAltScreenTail.len:
          terminal.recordMode(tmAlternateScreen, false)
      except CatchableError:
        discard

proc cleanupStepsAsync(terminal: AsyncTerminal, reader: AsyncInputReader) {.async.} =
  ## The ordered steps of `cleanupAsync`. Each is guarded so a failure cannot
  ## skip the rest; only `CancelledError` propagates. Once a write gives up, the
  ## later ones are tried once without waiting, so a stalled terminal holds up
  ## the exit for one wait budget, not one per step.
  var budget = initWriteBudget()

  template step(body: untyped) =
    try:
      body
    except CancelledError as e:
      raise e
    except CatchableError:
      discard

  template send(data: string, onSent: untyped) =
    let bytes = data
    if (await writeStdoutAsync(bytes, budget.maxBlockedWaits)) == bytes.len:
      onSent
    else:
      budget.degradeWriteBudget()

  step:
    let exitMove = terminal.screen.takeExitMove()
    var sent = false
    try:
      send(exitMove):
        sent = true
    finally:
      if not sent:
        terminal.screen.rearmExitMove()
  step:
    if not await terminal.writeCursorResetAsync(budget.maxBlockedWaits):
      budget.degradeWriteBudget()
  step:
    terminal.unsure.incl tmHiddenCursor
    send(ShowCursorSeq):
      terminal.recordMode(tmHiddenCursor, false)
  for mode in countdown(tmSyncOutput, tmAlternateScreen):
    step:
      if mode == tmRawMode:
        terminal.unsetRawMode(reader)
      elif not terminal.isSet(mode, false):
        terminal.unsure.incl mode
        send(modeSeq(mode, false)):
          terminal.recordMode(mode, false)

proc cleanupAsync*(terminal: AsyncTerminal, reader: AsyncInputReader = nil) {.async.} =
  ## Cleanup and restore terminal asynchronously.
  ##
  ## Disable order is the reverse of `setupAsync` (LIFO): raw mode is
  ## restored before leaving the alternate screen so the final `tcsetattr`
  ## runs while the program-mode screen is still active. Mirrors the sync
  ## `terminal.cleanup()` policy — app-level wrappers should delegate here.
  ## A mode added here belongs in `EmergencyResetSeq` too. The first write
  ## sends the reset a cut frame needs, so nothing has to be prepended here.
  ## After an inline viewport, the cursor first goes below it, once.
  ##
  ## Raises only on cancellation. A chronos cancel replaces the remaining
  ## steps with the emergency reset, then re-raises. A second cancel during
  ## that reset falls back to blocking writes (up to ~2s each, for the modes and
  ## for the alternate screen, bypassing the stdout lock), since the caller may exit
  ## before a background reset runs.

  terminal.beginCleanup()
  terminal.wantAllOff()
  clearPendingInline(terminal)
  try:
    when hasChronos:
      try:
        await cleanupStepsAsync(terminal, reader)
      except CancelledError as e:
        let restore = terminal.emergencyRestoreAsync(reader)
        try:
          await restore.join()
        except CancelledError:
          restore.cancelSoon()
          terminal.emergencyRestore(reader)
        raise e
    else:
      await cleanupStepsAsync(terminal, reader)
  finally:
    terminal.endCleanup()

  # AsyncFD cleanup is handled automatically by Chronos
  # No manual unregistration needed

proc suspendInTurn(
    terminal: AsyncTerminal, reader: AsyncInputReader, cleanups: int
) {.async.} =
  # Another program gets the terminal, so whatever it does with it is not
  # `lastBuffer`.
  clearPendingInline(terminal)
  terminal.screen.invalidate()
  # Before the first wait: a cleanup that comes meanwhile records the cursor.
  terminal.unsure.incl tmHiddenCursor

  # Return to shell mode. A mode added here belongs in `EmergencyResetSeq` too.
  # The first write sends the reset a cut frame needs, so nothing is prepended.
  let stop = new(StreamStop)
  while not (await terminal.writeCursorResetAsync(stop = stop)):
    if stop[] != ssStalled or terminal.cleanups != cleanups:
      break
  for mode in countdown(TerminalMode.high, TerminalMode.low):
    if terminal.cleanups != cleanups:
      return # The cleanup does the rest.
    if mode == tmRawMode:
      terminal.unsetRawMode(reader)
    else:
      await terminal.settleAsync(mode, cleanups)
    if mode == tmHiddenCursor:
      await sleepMs(0) # other tasks run even when nothing blocks

proc raiseIfModesLeft(terminal: AsyncTerminal) =
  for mode in TerminalMode:
    if mode != tmRawMode and not terminal.isSet(mode, false):
      raise newException(IOError, "The cleanup could not turn off all modes")

proc suspendAsync*(terminal: AsyncTerminal, reader: AsyncInputReader = nil) {.async.} =
  ## Suspend terminal to return to shell mode temporarily
  ##
  ## Saves current terminal state and restores normal shell mode.
  ## Use `resumeAsync()` to return to program mode.
  ##
  ## Waits, yielding, while the terminal does not drain, so that the other
  ## program does not start in the alternate screen or with a mode still on. A
  ## setup, suspend, resume or async mode switch still in progress finishes
  ## first. When a cleanup overtakes it, it returns once that is done, since a
  ## cleanup returns to shell mode as well, but raises `IOError` when the cleanup
  ## gave up and left a mode on or the cursor hidden: the terminal does not count
  ## as suspended then. A mode switched while suspended changes at the resume.
  ## After a cancel some modes may be off already: the terminal counts as
  ## suspended then, so call `resumeAsync` or this again.
  ##
  ## Example:
  ## ```nim
  ## await terminal.suspendAsync()
  ## discard execShellCmd("ls ./")
  ## await terminal.resumeAsync()
  ## ```
  let cleanups = terminal.cleanups
  terminal.withTurn:
    if terminal.owner notin {toOther, toReturning}:
      if terminal.cleanups == cleanups:
        # The resume hides the cursor, unless a cleanup comes first.
        terminal.wanted[tmHiddenCursor] = true
      # First, so an app tick between the steps does not draw over them.
      terminal.owner = toLending
      var done = false
      try:
        # A cleanup while this waited for its turn did the work already.
        if terminal.cleanups == cleanups:
          await terminal.suspendInTurn(reader, cleanups)
          while terminal.cleaning > 0:
            await terminal.waitForCleanup()
        if terminal.cleanups != cleanups:
          terminal.raiseIfModesLeft()
        done = true
      finally:
        # Not when the run ended meanwhile (`reclaim`).
        if terminal.owner == toLending:
          terminal.owner =
            if done:
              toOther
            elif terminal.cleanups == cleanups:
              toUnsettled
            else:
              toApp

proc resumeInTurn*(terminal: AsyncTerminal, reader: AsyncInputReader) {.async.} =
  ## `resumeAsync` within `withTurn`. Turns on only the modes asked for since the
  ## last cleanup.
  if not terminal.isSuspended:
    return # Not suspended

  # Another program had the terminal, so whatever it showed is not
  # `lastBuffer`. Marked again rather than only in `suspendAsync`: a frame
  # drawn while the terminal was handed over would otherwise put the screen
  # and the cursor style back to known, and the epoch bump also stops a frame
  # in flight across this point from claiming the screen.
  terminal.screen.invalidate(cursorStyle = true)

  # Another program had the terminal and may have left a sequence or an OSC 8
  # link open, may have left attributes set, or may have left a synchronized
  # output block celina wrapped open, so the first write after this resets all
  # of that. The SGR reset is what a hand back without a frame in between needs:
  # nothing else restores the attributes, and the next frame is not guaranteed.
  setPendingReset({srAbort, srOsc8, srSgr, srSyncEnd})

  # Send a mode again whose flag is still set because its disable in
  # `suspendAsync` failed: the other program may have turned it off since. The
  # other wanted modes are sent anyway, and stay known to be off until then.
  for mode in TerminalMode:
    if mode != tmRawMode and terminal.flag(mode):
      terminal.unsure.incl mode

  let cleanups = terminal.cleanups
  terminal.owner = toReturning
  var done = false
  try:
    for mode in TerminalMode:
      if terminal.cleanups != cleanups:
        break
      case mode
      of tmAlternateScreen:
        try:
          await terminal.settleAlternateScreenAsync(cleanups)
        except IOError as e:
          # Not when a blocking switch left it meanwhile.
          if terminal.cleanups == cleanups and terminal.goal(mode):
            raise e
      of tmRawMode:
        if terminal.wanted[mode]:
          terminal.setRawMode(nil)
        else:
          terminal.unsetRawMode(nil)
      else:
        await terminal.settleAsync(mode, cleanups)
    await sleepMs(0)
    done = true
    # Not cleared by the `setRawMode` above, which gets no reader.
    if not reader.isNil:
      reader.clearPendingByteAsync()
  finally:
    # A failed resume can be tried again, unless a cleanup came in between.
    if terminal.owner == toReturning:
      terminal.owner = if done or terminal.cleanups != cleanups: toApp else: toUnsettled

proc resumeAsync*(terminal: AsyncTerminal, reader: AsyncInputReader = nil) {.async.} =
  ## Resume terminal after suspend, restoring program mode
  ##
  ## Restores terminal state that was saved by `suspendAsync()`. The screen is
  ## marked unknown here, so the next `drawAsync` is a full redraw; no `force`
  ## needed. A suspend still in progress finishes first. After a cleanup the
  ## modes stay off, except those switched on after it.
  ##
  ## When `reader` is non-nil, drops any UTF-8 resync byte that may have
  ## accumulated during suspend, mirroring the `enableRawMode(reader)`
  ## contract so the pending-byte invariant survives the round trip.
  terminal.withTurn:
    await terminal.resumeInTurn(reader)

# High-level async rendering interface
#
# Every draw path is a wrapper around `presentFrame`/`presentFrameAdopt`: it
# picks the options (cursor handling, force, the DEC 2026 wrap, copy vs adopt)
# and maps the outcome. A failed write is ignored here, so a transient terminal
# hiccup never crashes the async render loop; the screen state records it, so
# the next frame is a full render. The blocking `drawWithCursorAdopt` is the
# exception: it repeats the protocol with a blocking write, unstaged as in the
# sync `presentFrame`.

proc drawAsync*(
    terminal: AsyncTerminal, buffer: Buffer, force: bool = false
): Future[void] {.async.} =
  ## Draw a buffer to the terminal asynchronously.
  ##
  ## Output is wrapped with synchronized output sequences (DEC mode 2026) unless
  ## the app enabled that mode itself.
  ##
  ## Raises `TerminalError` if the frame cannot be written in full, as
  ## `renderAsync` does (unlike `drawWithCursorAsync`, which ignores it).
  let presented = await terminal.presentFrame(buffer, noCursor, force)
  if presented.outcome != swAll:
    raise newTerminalError("Failed to draw buffer: terminal write truncated")

proc drawAsync*(
    terminal: AsyncTerminal, asyncBuffer: async_buffer.AsyncBuffer, force: bool = false
): Future[void] {.async.} =
  ## Draw an AsyncBuffer to the terminal asynchronously.
  ## Passes the live grid by reference (no per-frame snapshot copy); the
  ## underlying `drawAsync(Buffer)` keeps copy semantics for `lastBuffer`.
  asyncBuffer.withBuffer:
    await terminal.drawAsync(buffer, force)

proc drawWithCursorAsync*(
    terminal: AsyncTerminal,
    buffer: Buffer,
    cursorX, cursorY: int,
    cursorVisible: bool,
    cursorStyle: CursorStyle = CursorStyle.Default,
    force: bool = false,
) {.async.} =
  ## Draw a buffer with cursor positioning in a single write operation.
  ## This prevents cursor flickering by including cursor commands in the same output
  ##
  ## Output is automatically wrapped with synchronized output sequences (DEC mode 2026)
  ## to prevent flickering on supported terminals.
  ##
  ## The style is sent when the terminal does not show it
  ## (`shownCursorStyle`, checked under the stdout lock), and again after the
  ## events the sync `Terminal.drawWithCursor` lists.
  ##
  ## The buffer's contents are preserved across the call (copy semantics). For a
  ## zero-copy renderer-owned hot path, use `drawWithCursorAdoptAsync`.
  ##
  ## A truncated frame on a wedged tty is ignored so a transient hiccup never
  ## crashes the async render loop (mirrors the sync `Terminal.drawWithCursor`);
  ## a write that stopped partway marks the screen unknown, so the next frame is
  ## a full render. One that sent nothing keeps the screen known, and the next
  ## frame is the same diff again.
  ##
  ## A chronos cancel is not a hiccup: it propagates, so a `cancelAndWait`
  ## shutdown sees it, and the screen state records the partial write.
  let presented = await terminal.presentFrame(
    buffer, cursorRequest(cursorX, cursorY, cursorVisible, cursorStyle), force
  )
  when defined(celinaDebug):
    if presented.outcome == swPartial:
      stderr.writeLine("Warning: drawWithCursorAsync() left the screen unknown")
  else:
    discard presented # Avoid "declared but not used" warning

proc presentWithCursorAdoptAsync*(
    terminal: AsyncTerminal,
    asyncBuffer: async_buffer.AsyncBuffer,
    cursorX, cursorY: int,
    cursorVisible: bool,
    cursorStyle: CursorStyle = CursorStyle.Default,
    force: bool = false,
): Future[StreamWrite] {.async.} =
  ## `drawWithCursorAdoptAsync` that reports how much of the frame went out,
  ## for a loop that draws only on request and has to ask again after a cut
  ## frame.
  let presented = await terminal.presentFrameAdopt(
    asyncBuffer, cursorRequest(cursorX, cursorY, cursorVisible, cursorStyle), force
  )
  when defined(celinaDebug):
    if presented.outcome == swPartial:
      stderr.writeLine("Warning: drawWithCursorAdoptAsync() left the screen unknown")
  return presented.outcome

proc drawWithCursorAdoptAsync*(
    terminal: AsyncTerminal,
    asyncBuffer: async_buffer.AsyncBuffer,
    cursorX, cursorY: int,
    cursorVisible: bool,
    cursorStyle: CursorStyle = CursorStyle.Default,
    force: bool = false,
) {.async.} =
  ## Zero-copy variant of `drawWithCursorAsync` for renderer-owned AsyncBuffers.
  ##
  ## The freshly rendered grid is swapped into the terminal's `lastBuffer` and
  ## the previous frame's storage is recycled back into `asyncBuffer` (no
  ## per-frame snapshot copy). The caller must therefore fully re-fill
  ## `asyncBuffer` each frame — `AsyncApp.renderAsync` does this via
  ## `renderer.clear()`. The buffer is passed as a `ref` (an `AsyncBuffer`)
  ## rather than `var Buffer` because `{.async.}` procs cannot capture `var`
  ## parameters.
  ##
  ## The frame is adopted before the write (copied on the first frame and after
  ## a resize), so a concurrent task that mutates `asyncBuffer` during a
  ## flow-controlled write cannot desync `lastBuffer` from the bytes actually
  ## emitted. A write that did not go out in full hands a swap back (unless
  ## `asyncBuffer` was resized meanwhile) and makes the next frame a full render.
  ## Writes nothing while another program has the terminal.
  discard await terminal.presentWithCursorAdoptAsync(
    asyncBuffer, cursorX, cursorY, cursorVisible, cursorStyle, force
  )

proc drawWithCursorAsync*(
    terminal: AsyncTerminal,
    buffer: Buffer,
    cursorX, cursorY: int,
    cursorVisible: bool,
    cursorStyle: CursorStyle = CursorStyle.Default,
    lastCursorStyle: CursorStyle,
    force: bool = false,
): Future[CursorStyle] {.
    async, deprecated: "Drop `lastCursorStyle`: the terminal tracks the cursor style"
.} =
  ## `drawWithCursorAsync` that also sends the style when it differs from
  ## `lastCursorStyle`. Returns the updated lastCursorStyle value on success,
  ## or the style the terminal showed before on failure.
  let presented = await terminal.presentFrame(
    buffer,
    cursorRequest(cursorX, cursorY, cursorVisible, cursorStyle, some(lastCursorStyle)),
    force,
  )
  when defined(celinaDebug):
    if presented.outcome == swPartial:
      stderr.writeLine("Warning: drawWithCursorAsync() left the screen unknown")
  presented.style

proc drawWithCursorAdoptAsync*(
    terminal: AsyncTerminal,
    asyncBuffer: async_buffer.AsyncBuffer,
    cursorX, cursorY: int,
    cursorVisible: bool,
    cursorStyle: CursorStyle = CursorStyle.Default,
    lastCursorStyle: CursorStyle,
    force: bool = false,
): Future[CursorStyle] {.
    async, deprecated: "Drop `lastCursorStyle`: the terminal tracks the cursor style"
.} =
  ## `drawWithCursorAdoptAsync` with the deprecated `drawWithCursorAsync`'s
  ## `lastCursorStyle` and return value.
  let presented = await terminal.presentFrameAdopt(
    asyncBuffer,
    cursorRequest(cursorX, cursorY, cursorVisible, cursorStyle, some(lastCursorStyle)),
    force,
  )
  when defined(celinaDebug):
    if presented.outcome == swPartial:
      stderr.writeLine("Warning: drawWithCursorAdoptAsync() left the screen unknown")
  presented.style

proc presentWithCursorAdopt*(
    terminal: AsyncTerminal,
    asyncBuffer: async_buffer.AsyncBuffer,
    cursorX, cursorY: int,
    cursorVisible: bool,
    cursorStyle: CursorStyle = CursorStyle.Default,
    force: bool = false,
): Option[StreamWrite] =
  ## Blocking `presentWithCursorAdoptAsync`, for code that cannot await. None,
  ## writing nothing, while another writer holds the stdout lock or another
  ## program has the terminal. The write blocks, so the frame is adopted after it
  ## rather than staged.
  if terminal.isLent:
    return none(StreamWrite)
  var outcome = swNone
  let locked = withStdoutLockNow:
    asyncBuffer.withBuffer:
      if force:
        terminal.screen.invalidate()
      let plan = terminal.screen.planFrame(
        buffer,
        cursorRequest(cursorX, cursorY, cursorVisible, cursorStyle),
        not terminal.syncOutputEnabled,
      )
      terminal.screen.markSent(plan)
      let written = writeStream(plan.bytes, plan.onPartial, makeNonBlocking = true)
      outcome = outcomeOf(written, plan.bytes.len)
      terminal.screen.finishAdopt(plan, buffer, outcome)
      when defined(celinaDebug):
        if outcome == swPartial:
          stderr.writeLine("Warning: drawWithCursorAdopt() left the screen unknown")
  if locked:
    some(outcome)
  else:
    none(StreamWrite)

proc drawWithCursorAdopt*(
    terminal: AsyncTerminal,
    asyncBuffer: async_buffer.AsyncBuffer,
    cursorX, cursorY: int,
    cursorVisible: bool,
    cursorStyle: CursorStyle = CursorStyle.Default,
    force: bool = false,
): bool =
  ## Blocking `drawWithCursorAdoptAsync`, for code that cannot await. Returns
  ## false, writing nothing, while another writer holds the stdout lock or another
  ## program has the terminal. The write blocks, so the frame is adopted after it
  ## rather than staged.
  terminal.presentWithCursorAdopt(
    asyncBuffer, cursorX, cursorY, cursorVisible, cursorStyle, force
  ).isSome

# Terminal state queries
# Note: getSize and getArea need explicit proc definitions to avoid conflicts
# with async_buffer.getSize in async_app.nim.

proc getSize*(terminal: AsyncTerminal): Size {.inline.} =
  ## Get current terminal size
  terminal.size

proc getArea*(terminal: AsyncTerminal): Rect {.inline.} =
  ## Get terminal area as a Rect
  rect(0, 0, terminal.size.width, terminal.size.height)

# Async utility templates
template withAsyncTerminal*(terminal: AsyncTerminal, body: untyped): untyped =
  ## Template for convenient async terminal usage with automatic cleanup.
  ##
  ## A cancel during cleanup is dropped if the body raised, so it cannot
  ## replace the body's error; otherwise it propagates, so code after this
  ## block does not keep running.
  await terminal.setupAsync()
  var bodyRaised = false
  try:
    body
  except CatchableError as e:
    bodyRaised = true
    raise e
  finally:
    if bodyRaised:
      try:
        await terminal.cleanupAsync()
      except CancelledError:
        discard
    else:
      await terminal.cleanupAsync()
