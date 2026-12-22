## Async I/O implementation
##
## This module provides non-blocking I/O for terminal input/output
## that works with both Chronos and std/asyncdispatch.

import std/[options, posix, selectors, deques, monotimes]
from std/times import initDuration, inMilliseconds, inNanoseconds

import async_backend
# The write loops live in core/output_stream.nim (which owns the shared
# EINTR/EAGAIN/short-write policy in terminal_common and the pending reset);
# this module only serializes them through the stdout lock.
from ../core/output_stream import
  writeStream, writeStreamLocked, waitWritableLocked, flushStdio, resetPending,
  writeAbortCount, StreamStop, MayWrite, ssDone, ssStalled, ssAborted, ssFailed
from ../core/terminal_common import
  ReadOutcome, classifyReadResult, canQueryCursor, CursorPositionQuerySeq,
  WriteMaxBlockedWaits
from ../core/escape_sequence_logic import
  extractCursorReply, PasteEndState, feedPasteEnd
from ../core/geometry import Position, pos

type
  AsyncIOError* = object of CatchableError

  ## Non-blocking input reader using selectors
  AsyncInputReader* = ref object
    selector: Selector[int]
    stdinFd: int
    buffer: string
    bufPos: int ## Where the unread part of `buffer` starts.
    pendingByte: Option[byte]
      ## One-byte pushback slot for a UTF-8 resync byte (Unicode §3.9). Set
      ## by `readKeyAsync` after an `assembleUtf8Char` failure; consumed by
      ## `readCharNonBlocking` before checking `buffer` or stdin.
    usePolling: bool # Use polling instead of selector for raw mode
    selectorRegistered: bool # Track if selector registration succeeded
    closed: bool
      ## Set once a read finds stdin gone (`roClosed`); the fd is not polled or
      ## read after that.
    closeReported: bool ## Whether the one `InputClosed` event has gone out.

proc newAsyncInputReader*(): AsyncInputReader =
  ## Create a new async input reader
  result = AsyncInputReader()
  result.selector = newSelector[int]()
  result.stdinFd = STDIN_FILENO
  result.buffer = ""
  result.pendingByte = none(byte)
  result.usePolling = false
  result.selectorRegistered = false

  # Try to register stdin for reading - fall back to polling if it fails
  try:
    result.selector.registerHandle(result.stdinFd, {Read}, 0)
    result.selectorRegistered = true
  except Exception:
    result.usePolling = true
    result.selectorRegistered = false

proc isLive*(reader: AsyncInputReader): bool =
  ## Whether `reader` can still observe input. False for a nil reader or one
  ## that has been through `closeAsyncInputReader` (which nils `selector`).
  ## A polling-mode reader stays usable via direct `poll()`, so it is live as
  ## long as the object exists.
  not reader.isNil and (reader.usePolling or reader.selector != nil)

proc closeAsyncInputReader*(reader: AsyncInputReader) =
  ## Close the async input reader. Safe to call on a nil reader and safe
  ## to call repeatedly: after the first call `reader.selector` is set to
  ## nil so a second call cannot double-close the underlying fd.
  if reader.isNil:
    return
  if reader.selector != nil:
    if reader.selectorRegistered:
      try:
        reader.selector.unregister(reader.stdinFd)
      except Exception:
        discard
      reader.selectorRegistered = false

    try:
      reader.selector.close()
    except Exception:
      discard
    reader.selector = nil

# Non-blocking I/O Operations

proc hasDataAvailable*(reader: AsyncInputReader, timeoutMs: int = 0): bool =
  ## Check if data is available for reading (non-blocking)
  if reader.closed:
    # Nothing will arrive; wait out the timeout as an idle fd would.
    discard posix.poll(nil, 0, timeoutMs.cint)
    return false
  if reader.usePolling:
    # Polling mode: use direct POSIX poll() for raw terminal mode
    try:
      var pollfd: Tpollfd
      pollfd.fd = reader.stdinFd.cint
      pollfd.events = POLLIN.cshort
      pollfd.revents = 0

      let r = posix.poll(addr pollfd, 1, timeoutMs.cint)
      # Hang-up and error bits count too, so the read that follows sees the end
      # instead of the poll returning at once without data.
      let readable = POLLIN.int or POLLHUP.int or POLLERR.int or POLLNVAL.int
      return r > 0 and (pollfd.revents.int and readable) != 0
    except Exception:
      return false
  else:
    # Selector mode: original implementation
    if reader.selector == nil:
      return false
    try:
      let events = reader.selector.select(timeoutMs)
      return events.len > 0
    except OSError:
      return false

proc readInto(reader: AsyncInputReader, dest: pointer, maxBytes: int): int =
  ## Read up to `maxBytes` into `dest` non-blocking; how many came. Marks the
  ## reader closed when the read finds stdin gone.
  if reader.closed or maxBytes <= 0:
    return 0
  try:
    let bytesRead = posix.read(reader.stdinFd.cint, dest, maxBytes)
    case classifyReadResult(bytesRead, reader.stdinFd.cint)
    of roData:
      result = bytesRead
    of roNoData:
      result = 0
    of roClosed:
      reader.closed = true
      result = 0
  except CatchableError:
    result = 0

proc readNonBlocking*(reader: AsyncInputReader): string =
  ## Read available data non-blocking. Marks the reader closed when the read
  ## finds stdin gone.
  var buffer: array[256, char]
  let bytesRead = reader.readInto(addr buffer[0], buffer.len)
  result = newString(bytesRead)
  if bytesRead > 0:
    copyMem(addr result[0], addr buffer[0], bytesRead)

proc isClosed*(reader: AsyncInputReader): bool =
  ## Whether stdin has ended for `reader` (see `EventKind.InputClosed`). Once
  ## true it stays true.
  not reader.isNil and reader.closed

proc takeCloseNotice*(reader: AsyncInputReader): bool =
  ## True exactly once after stdin closes; the caller then emits the one
  ## `InputClosed` event.
  if reader.isNil or not reader.closed or reader.closeReported:
    return false
  reader.closeReported = true
  true

proc dropBuffer(reader: AsyncInputReader) {.inline.} =
  reader.buffer.setLen(0)
  reader.bufPos = 0

proc trimBuffer*(reader: AsyncInputReader) =
  ## Let go of the room a paste read took; the unread bytes stay.
  if reader.isNil:
    return
  reader.buffer =
    if reader.bufPos == reader.buffer.len:
      ""
    else:
      reader.buffer[reader.bufPos ..^ 1]
  reader.bufPos = 0

proc takeBuffered(reader: AsyncInputReader): string =
  ## The unread part of the buffer, which is left empty.
  if reader.bufPos == 0:
    result = move reader.buffer
  else:
    result = reader.buffer[reader.bufPos ..^ 1]
  reader.dropBuffer()

proc readMoreInput*(reader: AsyncInputReader, maxBytes: int): int =
  ## Read what stdin has now, up to `maxBytes`, onto the end of the buffer; how
  ## many bytes came.
  if reader.isNil or maxBytes <= 0 or not reader.hasDataAvailable(0):
    return 0
  if reader.bufPos == reader.buffer.len:
    reader.dropBuffer()
  let start = reader.buffer.len
  when compiles(reader.buffer.setLenUninit(0)):
    reader.buffer.setLenUninit(start + maxBytes)
  else:
    reader.buffer.setLen(start + maxBytes)
  result = reader.readInto(addr reader.buffer[start], maxBytes)
  reader.buffer.setLen(start + result)

proc feedPasteBuffered*(
    reader: AsyncInputReader,
    state: var PasteEndState,
    pending: var string,
    text: var string,
): bool =
  ## Feed the input already taken from stdin to `feedPasteEnd`. True once the
  ## end sequence ESC[201~ is found; the bytes after it stay unread.
  if reader.isNil:
    return false
  if reader.pendingByte.isSome:
    let b = [char(reader.pendingByte.get)]
    reader.pendingByte = none(byte)
    if feedPasteEnd(state, pending, b, text) >= 0:
      return true
  if reader.bufPos < reader.buffer.len:
    let used = feedPasteEnd(
      state, pending, reader.buffer.toOpenArray(reader.bufPos, reader.buffer.high), text
    )
    if used >= 0:
      reader.bufPos += used
      return true
    reader.dropBuffer()
  false

proc readCharNonBlocking*(reader: AsyncInputReader): Option[char] =
  ## Read a single byte non-blocking, or `none` if there is none yet. 0x00 is a
  ## real byte (Ctrl+Space).
  # Highest priority: a byte pushed back from a previous UTF-8 assembly
  # failure (Unicode §3.9 resync). Consume it before the regular buffer or
  # any stdin read so it becomes the first byte of the next event.
  if reader.pendingByte.isSome:
    let b = reader.pendingByte.get
    reader.pendingByte = none(byte)
    return some(char(b))

  if reader.bufPos == reader.buffer.len:
    discard reader.readMoreInput(256)

  if reader.bufPos < reader.buffer.len:
    result = some(reader.buffer[reader.bufPos])
    inc reader.bufPos

proc hasPendingInput*(reader: AsyncInputReader): bool =
  ## Whether input already taken from stdin is waiting: a stashed UTF-8 resync
  ## byte (Unicode §3.9), buffered bytes or the close notice. None of them
  ## reaches the fd, so a poller must check this before it polls.
  not reader.isNil and (
    reader.pendingByte.isSome or reader.bufPos < reader.buffer.len or
    (reader.closed and not reader.closeReported)
  )

proc ceilMs*(d: times.Duration): int =
  ## `d` in whole milliseconds, rounded up so a wait of that many reaches its
  ## end; 0 when it is not positive.
  let ns = d.inNanoseconds
  if ns <= 0:
    0
  else:
    int((ns + 999_999) div 1_000_000)

proc hasInput*(reader: AsyncInputReader, timeoutMs: int = 0): bool =
  ## Blocking `hasInputAsync`, for code that cannot await: waits up to
  ## `timeoutMs` for input.
  if reader.isNil:
    return false
  if reader.hasPendingInput():
    return true
  # A closed reader waits out the timeout here too.
  reader.hasDataAvailable(timeoutMs)

# Async Wrapper Functions

proc hasInputAsync*(
    reader: AsyncInputReader, timeoutMs: int = 1
): Future[bool] {.async.} =
  ## Check if input is available asynchronously
  if reader.isNil:
    return false

  # Yield to other async tasks first
  await sleepMs(0)

  if reader.hasPendingInput():
    return true

  if reader.closed:
    # Wait out the timeout rather than return at once, or a poll loop such as
    # `tickAsync` would spin.
    await sleepMs(timeoutMs)
    return false

  return reader.hasDataAvailable(timeoutMs)

proc readCharAsync*(reader: AsyncInputReader): Future[Option[char]] {.async.} =
  ## Async `readCharNonBlocking`.
  if reader.isNil:
    return none(char)

  # Yield to other async tasks
  await sleepMs(0)

  result = reader.readCharNonBlocking()

proc readStdinAsync*(
    reader: AsyncInputReader, timeoutMs: int = 10
): Future[string] {.async.} =
  ## Read available stdin data asynchronously. This always consumes a pending
  ## close notice, even one an earlier call found, so a later `readKeyAsync`
  ## reports `Unknown`; `isClosed` is the durable signal when mixing the two.
  if reader.isNil:
    return ""

  await sleepMs(0)

  # Drain the stashed resync byte and any buffered data first, in the same
  # priority order as readCharNonBlocking. hasInputAsync/bufferStats report both
  # as available even though they never reach the fd, so a
  # hasInputAsync()/readStdinAsync() loop would otherwise spin forever on input
  # this proc could not consume.
  var prefix = ""
  if reader.pendingByte.isSome:
    prefix.add(char(reader.pendingByte.get))
    reader.pendingByte = none(byte)
  prefix.add(reader.takeBuffered())

  let data =
    if reader.hasDataAvailable(timeoutMs):
      prefix & reader.readNonBlocking()
    else:
      prefix
  # The end shows through `isClosed`; take the notice so hasInputAsync stops
  # reporting it, or that loop would spin on the close.
  discard reader.takeCloseNotice()
  return data

# Async Output Functions

# Serialization for concurrent stdout writes. `writeStdoutAsync` yields
# between `write(2)` attempts, opening a window for interleaved writes that
# would splice escape sequences. Holders keep this cooperative lock for the
# whole unit of output (a single write, or a frame via `withStdoutLock`),
# so one sequence flushes fully before the next begins. `writeStdoutBlocking`
# and `flushStdoutAsync` bypass it for the cleanup/signal path.
#
# Plain bool + FIFO queue (no AsyncLock): serves both backends with the same
# semantics. Single-threaded cooperative loop, so the bool test-and-set crosses
# no `await` and cannot race; release hands off directly to avoid barging.
var
  stdoutWriteLocked = false
  stdoutWriteWaiters = initDeque[Future[void]]()

# These touch the module-global lock state, which chronos' async macro flags as
# non-GC-safe; the single-threaded loop makes it safe in fact, and the `{.gcsafe.}`
# blocks assert that so the helpers stay callable from the gcsafe `writeStdoutAsync`.
# Splitting the fast path (a plain bool test-and-set, no allocation) from the parked
# path (which allocates a waiter Future) keeps the common uncontended write
# allocation-free; neither helper has an `await` of its own, so the test-and-set
# stays a single uninterrupted step.

proc tryAcquireStdoutLockImmediate(): bool =
  ## Take the lock without suspending when it is free. Returns true if this call
  ## now holds it (no Future allocated); false if another writer holds it, in which
  ## case the caller must `await waitForStdoutLock()`. The bool test-and-set crosses
  ## no `await`, so it cannot race another task on a single-threaded event loop.
  {.gcsafe.}:
    if stdoutWriteLocked:
      return false
    stdoutWriteLocked = true
    return true

proc waitForStdoutLock(): Future[void] =
  ## Park behind the current holder; the returned future completes once an earlier
  ## writer hands the lock over in FIFO order. Only called when the lock is held, so
  ## it allocates exactly one waiter — the contended path, not the common one.
  result = newFuture[void]("waitForStdoutLock")
  {.gcsafe.}:
    stdoutWriteWaiters.addLast(result)

proc releaseStdoutLock() =
  ## Release the stdout lock. If a writer is waiting, hand the lock straight to the
  ## next one in FIFO order (keeping `stdoutWriteLocked` set) so no other task can
  ## barge in during the gap and so no one spin-waits. Skips any waiter whose future
  ## is already finished (e.g. a write cancelled while parked, whose waiter lingers
  ## in the queue until it is drained here) to avoid double-completing it. Only when
  ## the queue holds no live waiter is the lock actually cleared.
  {.gcsafe.}:
    while stdoutWriteWaiters.len > 0:
      let waiter = stdoutWriteWaiters.popFirst()
      if not waiter.finished:
        waiter.complete()
        return
    stdoutWriteLocked = false

template withStdoutLock*(body: untyped) =
  ## Hold the stdout lock across `body`, which must cover the whole unit of
  ## output (plan + write + record for a frame; `writeStreamLocked` for a
  ## single write). Not reentrant: `body` must not call a lock-taking write.
  ##
  ## Cancel-safe: the lock releases only once actually granted, so a cancel
  ## while parked never releases an unheld lock.
  block:
    var stdoutLockHeld = false
    try:
      # Fast path: take a free lock with no Future allocation; only park
      # (allocating a waiter) when another writer already holds it.
      if not tryAcquireStdoutLockImmediate():
        await waitForStdoutLock()
      stdoutLockHeld = true
      body
    finally:
      if stdoutLockHeld:
        releaseStdoutLock()

proc isStdoutLocked*(): bool =
  ## Whether a writer holds the stdout lock.
  {.gcsafe.}:
    stdoutWriteLocked

template withStdoutLockNow*(body: untyped): bool =
  ## `withStdoutLock` for code that cannot await: runs `body` holding the lock
  ## and returns true, or returns false without running it while another
  ## writer holds the lock. `body` must not await.
  block:
    if tryAcquireStdoutLockImmediate():
      try:
        body
      finally:
        releaseStdoutLock()
      true
    else:
      false

type StdoutStalledError* = object of IOError
  ## A write gave up because the terminal does not drain. It may work later,
  ## unlike one that failed with another `IOError`.

type TerminalAbortedError* = object of IOError
  ## A write stopped because the terminal was cleaned up, suspended, or
  ## otherwise handed back while the write was in flight. Unlike
  ## `StdoutStalledError`, retrying it cannot help.

template untilSent*(body: untyped) =
  ## Run `body` again while it fails because the terminal does not drain. The
  ## stdout lock is free between the tries, so other writers get their turn.
  while true:
    try:
      body
      break
    except StdoutStalledError:
      discard

proc writeStdoutAsync*(
    data: string,
    maxBlockedWaits = WriteMaxBlockedWaits,
    stop: ref StreamStop = nil,
    mayWrite: MayWrite = nil,
): Future[int] {.async.} =
  ## Async stdout write, serialized through the stdout lock. Loop is
  ## `writeStreamLocked`; this proc only adds the lock. Yields between
  ## `write(2)` attempts, gives up after `maxBlockedWaits` no-progress waits
  ## (~2s by default) or a hard error; `stop` tells which. Sends nothing once
  ## `mayWrite` says no.
  ##
  ## Returns bytes written (`data.len` on success). Use `writeOrRaiseAsync`
  ## for critical sequences, `tryWriteAsync` for best-effort ones. Frame paths
  ## use `withStdoutLock` + `writeStreamLocked` directly to see the outcome.
  ##
  ## `CancelledError` propagates (lock still released, cut reset still marked);
  ## other errors become a short count. The lock is held for the whole write,
  ## so one wedged writer stalls the queue up to the give-up budget — required
  ## to avoid splicing half-emitted escape sequences.
  #
  # An empty write does nothing, so skip the lock entirely rather than acquire
  # (and possibly park behind an in-flight writer) just to emit zero bytes.
  if data.len == 0:
    return 0

  var written = 0
  withStdoutLock:
    written =
      await writeStreamLocked(data, {}, maxBlockedWaits, stop, mayWrite = mayWrite)
  written

proc flushStdoutAsync*(): Future[void] {.async.} =
  ## Flush the C stdio buffer (`stdout.flushFile`) asynchronously.
  ##
  ## Note: the async terminal control/render path writes via `posix.write`
  ## (`writeStdoutAsync`) directly, bypassing the stdio buffer, so it does not
  ## need this. Retained for callers that emit via buffered `stdout.write` and
  ## want it flushed — but do not interleave buffered `stdout.write` with the
  ## `posix.write` control path, or the two byte streams can reach the tty out
  ## of order.
  await sleepMs(0)
  stdout.flushFile()

# Terminal Control (Async)

# Shared short-count checks for the async/blocking write wrappers below. Splitting
# the best-effort (log) and critical (raise) cases keeps the best-effort wrappers
# free of an `IOError` effect in non-debug builds, so they stay callable from
# `{.raises: [].}` contexts (signal handlers).
proc warnShortWrite(n, expected: int, what: string) =
  ## Best-effort: log a truncated write under `-d:celinaDebug`, never raise on it.
  if n != expected:
    when defined(celinaDebug):
      stderr.writeLine(
        "Warning: " & what & " truncated (" & $n & "/" & $expected & " bytes)"
      )

proc raiseIfShortWrite*(n, expected: int, stop = ssFailed) =
  ## Critical: raise `IOError` if the write was truncated. A half-written control
  ## sequence corrupts terminal state, so a short count is surfaced rather than
  ## silently swallowed. `stop` picks the subtype: every async write that raises
  ## goes through here.
  if n != expected:
    let msg = "Terminal write truncated (" & $n & "/" & $expected & " bytes)"
    case stop
    of ssStalled:
      raise newException(StdoutStalledError, msg)
    of ssAborted:
      raise newException(TerminalAbortedError, msg)
    of ssDone, ssFailed:
      raise newException(IOError, msg)

proc tryWriteAsync*(data: string): Future[void] {.async.} =
  ## Best-effort async write for non-critical control sequences (cursor
  ## show/hide/move, titles, partial-line clears). A truncated write is logged
  ## under `-d:celinaDebug` and otherwise ignored, so a transient tty hiccup
  ## degrades gracefully instead of crashing the caller. The async twin of the
  ## sync `tryWrite` in core/terminal.nim. Pass the full sequence — the constants
  ## in terminal_common already include the leading ESC.
  let n = await writeStdoutAsync(data)
  warnShortWrite(n, data.len, "async terminal write")

proc writeOrRaiseAsync*(
    data: string, mayWrite: MayWrite = nil
): Future[void] {.async.} =
  ## Async write for critical control sequences (screen clears, frame output),
  ## raising `IOError` if the data cannot be flushed in full. A half-written
  ## control sequence corrupts terminal state, so a short count is surfaced
  ## rather than silently swallowed (the bug this fixes) — the async twin of the
  ## sync `writeOrRaise` in core/terminal.nim. Pass the full sequence — the
  ## constants in terminal_common already include the leading ESC.
  ## `StdoutStalledError` when the terminal does not drain, `TerminalAbortedError`
  ## when it was taken away.
  let stop = new(StreamStop)
  let n = await writeStdoutAsync(data, stop = stop, mayWrite = mayWrite)
  raiseIfShortWrite(n, data.len, stop[])

# Synchronous Blocking Output Functions

proc writeStdoutBlocking*(data: string, maxBlockedWaits = WriteMaxBlockedWaits): int =
  ## Blocking write of `data` to stdout via the shared `writeStream` in
  ## core/output_stream.nim (the same path the sync `writeWithRetry` uses,
  ## pending resets included). Instead of yielding, it blocks in
  ## `pollWritable` while stdout is non-writable. Writes to `streamFd()`, not
  ## through the stdio buffer, so the order against
  ## `stdout.write`/`stdout.flushFile` is the caller's concern.
  ## Returns bytes written (a short count means it gave up on a wedged tty, or a
  ## pending reset kept it from trying at all); never raises.
  ##
  ## Intended for mode toggles in `AsyncTerminal` that must stay callable from
  ## both async procs and the synchronous `cleanup` fallback used by crash
  ## handlers/signal hooks.
  writeStream(data, {}, maxBlockedWaits, makeNonBlocking = true)

proc tryWriteBlocking*(data: string, maxBlockedWaits = WriteMaxBlockedWaits) =
  ## Best-effort synchronous write for mode toggles and other non-critical
  ## control sequences. A truncated write is logged under `-d:celinaDebug` and
  ## otherwise ignored. The blocking twin of `tryWriteAsync`.
  warnShortWrite(
    writeStdoutBlocking(data, maxBlockedWaits), data.len, "blocking terminal write"
  )

proc tryWriteOkBlocking*(data: string, maxBlockedWaits = WriteMaxBlockedWaits): bool =
  ## `tryWriteBlocking` that tells whether the full sequence went out.
  let n = writeStdoutBlocking(data, maxBlockedWaits)
  warnShortWrite(n, data.len, "blocking terminal write")
  n == data.len

proc writeOrRaiseBlocking*(data: string, maxBlockedWaits = WriteMaxBlockedWaits) =
  ## Synchronous write for critical mode toggles, raising `IOError` if the data
  ## cannot be flushed in full. The blocking twin of `writeOrRaiseAsync`.
  raiseIfShortWrite(writeStdoutBlocking(data, maxBlockedWaits), data.len)

# Buffer Management

proc clearBuffer*(reader: AsyncInputReader) =
  ## Clear the input buffer
  if not reader.isNil:
    reader.dropBuffer()
    reader.pendingByte = none(byte)

proc setPendingByteAsync*(reader: AsyncInputReader, b: byte) =
  ## Stash a byte to be re-injected as the first byte of the next event
  ## (Unicode §3.9 resync). Called from `readKeyAsync` after a UTF-8
  ## assembly produces a leftover byte. A no-op if `reader` is nil.
  if not reader.isNil:
    reader.pendingByte = some(b)

proc unreadInput*(reader: AsyncInputReader, bytes: string) =
  ## Put bytes read ahead within an event back in front of the buffer.
  if reader.isNil or bytes.len == 0:
    return
  if bytes.len <= reader.bufPos:
    reader.bufPos -= bytes.len
    copyMem(addr reader.buffer[reader.bufPos], unsafeAddr bytes[0], bytes.len)
  else:
    reader.buffer = bytes & reader.buffer[reader.bufPos ..^ 1]
    reader.bufPos = 0

proc clearPendingByteAsync*(reader: AsyncInputReader) =
  ## Drop any byte waiting to be re-injected. Call from raw-mode toggles
  ## to prevent stale bytes from leaking across mode transitions.
  if not reader.isNil:
    reader.pendingByte = none(byte)

proc bufferStats*(reader: AsyncInputReader): tuple[size: int, available: bool] =
  ## Get input buffer statistics
  if reader.isNil:
    return (0, false)

  let available = reader.hasPendingInput() or reader.hasDataAvailable(0)
  return (reader.buffer.len - reader.bufPos, available)

# Cursor position query

proc readCursorReplyAsync(
    reader: AsyncInputReader, timeoutMs: int
): Future[Option[Position]] {.async.} =
  ## Read stdin until a cursor position report arrives or `timeoutMs` passes.
  ## Other bytes read on the way go to the end of `reader.buffer`, after the
  ## older bytes there, which are not searched.
  # Capped so the deadline cannot overflow.
  let deadline = getMonoTime() + initDuration(milliseconds = min(timeoutMs, int32.high))
  var bytes = ""
  try:
    while not reader.closed:
      let left = max((deadline - getMonoTime()).inMilliseconds, 0)
      # Short polls, so other tasks run while the terminal answers.
      if reader.hasDataAvailable(min(left, 10).int):
        let data = reader.readNonBlocking()
        if data.len == 0:
          break # readable but empty: a hung-up terminal sends no reply either
        bytes.add(data)
        let reply = extractCursorReply(bytes)
        if reply.found:
          bytes = reply.typeahead
          return some(pos(reply.col, reply.row))
      elif left == 0:
        break
      await sleepMs(0)
  finally:
    reader.buffer.add(bytes)

proc queryCursorPositionOrRaiseAsync*(
    reader: AsyncInputReader, timeoutMs: int, mayWrite: MayWrite = nil
): Future[Option[Position]] {.async.} =
  ## `queryCursorPositionAsync` that raises `IOError` when the query could not
  ## be sent, so none means a terminal that does not answer. Sends nothing once
  ## a blocking restore ran or `mayWrite` says no: the reply would reach the
  ## shell or another program.
  if not reader.isLive() or reader.closed or not canQueryCursor():
    return none(Position)
  let aborts = writeAbortCount()
  let mayQuery: MayWrite = proc(): bool =
    writeAbortCount() == aborts and (mayWrite.isNil or mayWrite())
  var written = 0
  let stop = new(StreamStop)
  withStdoutLock:
    # Reset sent and stdout writable before touching C stdio, so a stalled
    # terminal does not block the event loop inside fflush.
    while true:
      if resetPending():
        discard await writeStreamLocked(
          "", {}, stop = stop, resetAlone = true, mayWrite = mayQuery
        )
      else:
        await waitWritableLocked(stop, mayQuery)
        if not resetPending():
          break
      if stop[] != ssDone:
        break
    if stop[] == ssDone:
      if flushStdio(makeNonBlocking = true):
        written = await writeStreamLocked(
          CursorPositionQuerySeq, {}, stop = stop, mayWrite = mayQuery
        )
      else:
        stop[] = ssFailed
  raiseIfShortWrite(written, CursorPositionQuerySeq.len, stop[])
  return await reader.readCursorReplyAsync(timeoutMs)

proc queryCursorPositionAsync*(
    reader: AsyncInputReader, timeoutMs: int
): Future[Option[Position]] {.async.} =
  ## Async `queryCursorPosition`: same contract, reading through `reader`.
  ## Keys typed while waiting stay in `reader`'s buffer. No other task may
  ## read from `reader` meanwhile.
  try:
    return await reader.queryCursorPositionOrRaiseAsync(timeoutMs)
  except IOError:
    return none(Position)

# Testing and Validation

proc testAsyncIO*(): Future[bool] {.async.} =
  ## Test async I/O functionality. Creates a temporary reader to exercise
  ## the I/O path; callers that need a persistent reader should manage one
  ## themselves via `newAsyncInputReader`.
  try:
    let reader = newAsyncInputReader()
    defer:
      reader.closeAsyncInputReader()

    # Test output
    discard await writeStdoutAsync("Testing async I/O...\n")
    await flushStdoutAsync()

    # Test input availability check
    discard await reader.hasInputAsync(10)

    return true
  except CatchableError:
    return false
