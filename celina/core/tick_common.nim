## Tick Common Module
## ==================
##
## Shared logic and constants for application tick processing.
## Used by both sync (App) and async (AsyncApp) implementations
## to eliminate code duplication in event loop handling.
##
## Overview
## --------
##
## The tick loop is the heart of the application, responsible for:
## 1. Detecting and handling terminal resize events
## 2. Polling and processing input events efficiently
## 3. Controlling frame rate for consistent rendering
##
## CPU Efficiency
## --------------
##
## The key to low CPU usage is the dynamic timeout for event polling.
## Instead of polling rapidly, we calculate exactly when the next
## frame is due and use that as the timeout, rounded up. This means:
##
## * The process sleeps (blocked in select()) until an event arrives
## * OR until the next frame is due
## * At 60 FPS with no input, the loop runs only 60 times/second
##
## FPS Control
## -----------
##
## The frame clock (`frameDue` / `beginFrame`) ticks at the target FPS
## whether or not a frame is drawn. `RenderMode` decides which frames are
## drawn: all, or only those something asked for.

import std/[monotimes, times]

const maxEventsPerTick* = 5
  ## Maximum events processed per tick to ensure smooth rendering.
  ## Processing too many events in one tick can cause visible frame drops.

type
  TickResult* = enum
    ## Outcome of a tick / timeout handler.
    ##
    ## Returned by `onTick` and `onTimeout` callbacks to signal whether
    ## the application loop should keep running:
    ## - `trContinue`: keep running.
    ## - `trQuit`: exit the application loop on the next iteration.
    trContinue
    trQuit

  ResizeState* = object ## State for tracking resize events across ticks
    lastWidth*: int
    lastHeight*: int

proc initResizeState*(width, height: int): ResizeState =
  ## Initialize resize state with the current terminal size
  ResizeState(lastWidth: width, lastHeight: height)

proc sizeDiffers*(state: ResizeState, currentWidth, currentHeight: int): bool =
  ## Whether the terminal size differs from the last one `checkResize` saw.
  currentWidth != state.lastWidth or currentHeight != state.lastHeight

proc checkResize*(state: var ResizeState, currentWidth, currentHeight: int): bool =
  ## Check if a resize occurred since last check by comparing terminal size.
  ## Updates the state and returns true if resize detected.
  ##
  ## This approach avoids signal handlers entirely by polling the terminal
  ## size each tick. The ioctl cost is negligible at typical frame rates.
  if state.sizeDiffers(currentWidth, currentHeight):
    state.lastWidth = currentWidth
    state.lastHeight = currentHeight
    return true
  return false

proc clampTimeout*(timeout: int, minTimeout: int = 0): int {.inline.} =
  ## Clamp timeout to a minimum value.
  ## Useful for async implementations that need minimum 1ms timeout
  ## to avoid busy waiting.
  if timeout > minTimeout: timeout else: minTimeout

proc calculatePollTimeout*(
    remainingFrameTime, applicationTimeout, elapsedSinceLastEvent: int
): int {.inline.} =
  ## Calculate the poll timeout integrating application timeout with FPS timing.
  ##
  ## When applicationTimeout is active (> 0), the poll sleeps for the shorter of:
  ## - Time until next frame render (remainingFrameTime)
  ## - Time until application timeout fires (applicationTimeout - elapsed)
  ##
  ## This ensures the event loop wakes up precisely when either the next
  ## render is due or the timeout has elapsed.
  if applicationTimeout > 0:
    let remainingUntilTimeout = max(applicationTimeout - elapsedSinceLastEvent, 0)
    min(remainingFrameTime, remainingUntilTimeout)
  else:
    remainingFrameTime

proc isTimeoutReached*(
    applicationTimeout, elapsedSinceLastEvent: int
): bool {.inline.} =
  ## Check if the application timeout has been reached.
  ##
  ## Returns true when applicationTimeout is active and enough idle time
  ## has passed since the last event.
  applicationTimeout > 0 and elapsedSinceLastEvent >= applicationTimeout

proc logTickFailure*(label: string, e: ref CatchableError) =
  ## Best-effort stderr report for an unexpected tick error.
  ##
  ## Always writes the one-line summary `[celina] <label> failed: <msg>`.
  ## Under `-d:celinaDebug`, the captured stack trace is also emitted —
  ## guarded because release builds that opted into `--stackTrace:on`
  ## would otherwise dump a noisy multi-line trace into the user's
  ## terminal on every tick failure. Applications that need the trace
  ## in production can either rebuild with `-d:celinaDebug` or rely on
  ## the re-raise (`tick` / `tickAsync` propagate the exception, so the
  ## awaiter sees the full trace anyway).
  ##
  ## Swallows `IOError` so that diagnostic logging cannot itself crash
  ## the crash handler. Shared by `App.tick` and `AsyncApp.tickAsync` so
  ## the two loops emit consistent output.
  try:
    stderr.writeLine("[celina] " & label & " failed: " & e.msg)
    when defined(celinaDebug):
      let trace = e.getStackTrace()
      if trace.len > 0:
        stderr.writeLine(trace)
  except IOError:
    discard

proc computePollTimeoutWithState*(
    remainingFrameTime: int,
    applicationTimeout: int,
    lastEventTime: MonoTime,
    hasTimeoutHandler: bool,
): tuple[timeout: int, hasTimeout: bool] {.inline.} =
  ## Compute the poll timeout and report whether timeout tracking is active.
  ##
  ## Returns the same value as `calculatePollTimeout`, plus the `hasTimeout`
  ## flag callers need to decide whether to fire the idle-timeout handler
  ## after the poll returns. Centralizes the elapsed/appTimeout derivation
  ## so the sync and async tick loops cannot drift.
  let hasTimeout = applicationTimeout > 0 and hasTimeoutHandler
  let elapsed =
    if hasTimeout:
      (getMonoTime() - lastEventTime).inMilliseconds.int
    else:
      0
  let appTimeout = if hasTimeout: applicationTimeout else: 0
  (calculatePollTimeout(remainingFrameTime, appTimeout, elapsed), hasTimeout)
