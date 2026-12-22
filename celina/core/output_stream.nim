## Output stream state shared by the writes to stdout
##
## Ground state between writes: no open escape sequence, default SGR, no OSC 8
## link, no celina-opened sync block. Only this module restores it.
##
## A write names its partial-write reset via `onPartial`; the next celina write
## sends it first as its own write. A reset that fails stays pending and `data`
## is skipped. Resends are harmless. `resume` marks one too.
##
## Frames/clears only name the reset (a wrapped frame adds `srSyncEnd`).
##
## Not covered: the emergency restores that write straight to the fd (the
## blocking `Terminal.emergencyRestore` and the blocking async-mode
## `AsyncTerminal.emergencyRestore`), since their reset and the async
## alternate-screen exit start with their own abort; `emergencyRestoreAsync`
## goes through `writeStdoutAsync`, so it sends a pending reset first like any
## other write. C stdio / async flushes that bypass this state do too.
##
## Internal: not re-exported. Process-global, not thread-safe; no blocking
## write while a `writeStdoutAsync` is parked mid-write.

import std/posix
import ../async/async_backend
import colors, terminal_common

type
  StreamWrite* = enum
    swAll ## every byte of the data went out
    swNone ## no byte of the data went out
    swPartial ## some bytes went out, or the write was cancelled mid-way

  StreamReset* = enum
    srAbort ## AbortPartialSeq (CAN ST); part of every reset a cut write marks
    srOsc8 ## Osc8Reset: an OSC 8 link a cut write left open
    srSgr ## resetSequence(): attributes a cut write left set
    srSyncEnd ## SyncOutputDisable: a block celina wrapped that a cut write left open

  StreamStop* = enum
    ## Why an async write ended.
    ssDone ## everything went out
    ssStalled ## the terminal does not drain; it may work later
    ssAborted ## the terminal was taken away; see `MayWrite`
    ssFailed ## a hard error

  MayWrite* = proc(): bool {.closure, gcsafe, raises: [].}
    ## Whether the terminal is still there for a write that waits. Asked until
    ## the first byte of the data goes out; nil means always.

var pendingReset: set[StreamReset] ## The next write must send this first.

var writeAborts: int ## Bumped by `abortWaitingWrite`.

# Async writes must not block, but `O_NONBLOCK` belongs to the open file
# description, which stdout usually shares with stdin, stderr, child processes
# and the shell. So they go through a second description of the same tty.
type
  FileIdent = tuple[valid: bool, dev, ino, rdev: uint64]

  OwnTty = object
    ident: FileIdent ## the stdout this was opened for
    fd: cint ## -1 when it cannot be reopened

var ownTty = OwnTty(fd: -1)

proc fileIdent(fd: cint): FileIdent =
  var st: Stat
  if fstat(fd, st) == 0:
    result = (true, uint64(st.st_dev), uint64(st.st_ino), uint64(st.st_rdev))

proc c_ptsname(fd: cint): cstring {.importc: "ptsname", header: "<stdlib.h>".}

proc openOwnTty(ident: FileIdent): cint =
  ## A non-blocking description of the tty stdout is on, or -1. It can fail for
  ## a tty of another user (`su`) or one outside this mount namespace.
  # Opening the path of a pty master would make a new pty.
  if isatty(STDOUT_FILENO) != 1 or c_ptsname(STDOUT_FILENO) != nil:
    return -1
  var name = newString(256)
  if ttyname_r(STDOUT_FILENO, name.cstring, name.len) != 0:
    return -1
  result = posix.open(name.cstring, O_WRONLY or O_NONBLOCK or O_NOCTTY or O_CLOEXEC)
  if result in 0.cint .. 2.cint:
    # A closed standard fd must stay closed.
    let low = result
    result = fcntl(low, F_DUPFD, 3.cint)
    if result != -1 and fcntl(result, F_SETFD, FD_CLOEXEC) == -1:
      discard close(result)
      result = -1
    discard close(low)
  if result != -1 and fileIdent(result) != ident:
    discard close(result)
    result = -1

proc streamFd*(): cint =
  ## The fd for a write that must not block: the own description while it is
  ## still the tty stdout is on, else stdout. Opens nothing, so a signal handler can use it.
  if ownTty.fd != -1 and fileIdent(STDOUT_FILENO) == ownTty.ident:
    ownTty.fd
  else:
    STDOUT_FILENO.cint

proc blockingFd(makeNonBlocking: bool): cint =
  ## Stdout itself for the sync `Terminal`: the own description never blocks, so
  ## a write to it would give up on a stalled terminal.
  if makeNonBlocking:
    streamFd()
  else:
    STDOUT_FILENO.cint

when hasAsyncSupport:
  proc asyncStreamFd(): cint =
    ## `streamFd`, opening the own description when stdout is another file than
    ## at the last write. Call with the stdout lock held: it closes the old one.
    let ident = fileIdent(STDOUT_FILENO)
    if not ident.valid:
      if ownTty.fd != -1:
        discard close(ownTty.fd)
      ownTty = OwnTty(fd: -1)
      return STDOUT_FILENO
    if ident != ownTty.ident:
      let old = ownTty.fd
      ownTty = OwnTty(fd: -1)
      if old != -1:
        discard close(old)
      ownTty = OwnTty(ident: ident, fd: openOwnTty(ident))
    streamFd()

proc resetSeq(reset: StreamReset): string {.inline.} =
  ## The bytes of one reset.
  case reset
  of srAbort:
    AbortPartialSeq
  of srOsc8:
    Osc8Reset
  of srSgr:
    resetSequence()
  of srSyncEnd:
    SyncOutputDisable

proc resetSeq(reset: set[StreamReset]): string =
  ## The bytes of a whole reset, in enum order, so the abort comes first and a
  ## block celina opened is closed last. "" while no reset is pending, without
  ## allocating.
  for r in StreamReset:
    if r in reset:
      result.add resetSeq(r)

proc outcomeOf*(written, length: int): StreamWrite {.inline.} =
  ## Byte count to outcome. 0 covers both an unsent write and a reset-blocked
  ## one; both leave the screen unchanged.
  if written >= length:
    swAll
  elif written > 0:
    swPartial
  else:
    swNone

proc resetPending*(): bool {.inline.} =
  ## Whether the next write must send a reset first.
  pendingReset != {}

proc clearPendingReset*() {.inline.} =
  ## Record that the pending reset went out in full.
  pendingReset = {}

proc abortWaitingWrite*() {.inline.} =
  ## Make an async write that waits mid-way stop there, as a cut write, instead
  ## of sending the rest after a blocking restore. Safe in a signal handler.
  inc writeAborts

proc writeAbortCount*(): int {.inline.} =
  ## Changes with each `abortWaitingWrite`.
  writeAborts

proc setPendingReset*(reset: set[StreamReset]) {.inline.} =
  ## Queue `reset` on top of the pending one (widening). For off-model bytes;
  ## an unneeded resend is harmless in the ground state.
  pendingReset = pendingReset + reset

template withNonBlocking(fd: cint, body: untyped) =
  ## Run `body`, which must not await, with `fd` non-blocking. Changes flags only
  ## on a stdout that cannot be reopened: others share them, so they are put back
  ## at once. Keeps `errno`.
  let flags =
    if fd == STDOUT_FILENO:
      fcntl(fd, F_GETFL)
    else:
      -1 # The own description is always non-blocking.
  let change = flags != -1 and (flags and O_NONBLOCK) == 0
  if change:
    discard fcntl(fd, F_SETFL, flags or O_NONBLOCK)
  body
  if change:
    let err = errno
    discard fcntl(fd, F_SETFL, flags)
    errno = err

proc markPartialWrite*(
    onPartial: set[StreamReset],
    makeNonBlocking = false,
    fd = blockingFd(makeNonBlocking),
) =
  ## Mark the reset for a write to `fd` that stopped or was cancelled, and retry
  ## it once without waiting. Widening: an already-pending reset survives. Never
  ## raises.
  pendingReset = pendingReset + {srAbort} + onPartial
  let reset = resetSeq(pendingReset)
  if writeAllBlocking(fd, reset, maxBlockedWaits = 1, makeNonBlocking) == reset.len:
    pendingReset = {}

proc c_fflush(f: File): cint {.importc: "fflush", header: "<stdio.h>".}
  ## `flushFile` discards the result, so a failed flush would go unnoticed.

proc c_clearerr(f: File) {.importc: "clearerr", header: "<stdio.h>".}

proc sendPendingReset*(
    maxBlockedWaits = WriteMaxBlockedWaits, makeNonBlocking = false
): bool =
  ## Write a pending reset to stdout with the normal wait budget. Returns true
  ## when no reset is pending any more. Never raises.
  if pendingReset != {}:
    let reset = resetSeq(pendingReset)
    if writeAllBlocking(
      blockingFd(makeNonBlocking), reset, maxBlockedWaits, makeNonBlocking
    ) == reset.len:
      pendingReset = {}
  pendingReset == {}

proc flushStdio*(
    maxBlockedWaits = WriteMaxBlockedWaits, makeNonBlocking = false
): bool =
  ## Send a pending reset, then flush C stdio (`stdout`), ahead of a raw write,
  ## so text the app left there goes out first and outside any sequence a cut
  ## write left open. Returns false, without flushing, while the reset is still
  ## pending. A failed flush is followed by a reset, since stdio does not say
  ## how much went out; the reset is harmless if nothing did.
  if not sendPendingReset(maxBlockedWaits, makeNonBlocking):
    return false
  if c_fflush(stdout) != 0:
    when defined(celinaDebug):
      stderr.writeLine("Warning: stdio flush failed")
    # The failure is handled here, so the app's next `stdout.write` must not
    # raise on the error flag it left set.
    c_clearerr(stdout)
    markPartialWrite({}, makeNonBlocking = makeNonBlocking)
  true

proc writeStream*(
    data: string,
    onPartial: set[StreamReset],
    maxBlockedWaits = WriteMaxBlockedWaits,
    makeNonBlocking = false,
): int =
  ## Blocking `data` write via `writeAllBlocking`. Pending reset goes first;
  ## on failure `data` is skipped (returns 0). Empty `data` writes nothing.
  ## Short count = truncated; a stopped write is followed by `markPartialWrite`.
  ## Never raises.
  ##
  ## The async side passes `makeNonBlocking`, so a stalled terminal cannot hold
  ## up its event loop past the budget. The sync `Terminal` has no loop to keep
  ## running: on a blocking stdout it waits until the terminal drains.
  if data.len == 0 or not sendPendingReset(maxBlockedWaits, makeNonBlocking):
    return 0
  result = writeAllBlocking(
    blockingFd(makeNonBlocking), data, maxBlockedWaits, makeNonBlocking
  )
  if result > 0 and result < data.len:
    markPartialWrite(onPartial, makeNonBlocking = makeNonBlocking)

when defined(celinaDebug):
  proc writeProgress(total, dataLen, resetLeft, resetTotal: int): string =
    ## Bytes of `data` written for the give-up warnings in `writeStreamLocked`,
    ## plus the progress of the pending reset that goes out before it.
    result = $total & "/" & $dataLen & " bytes"
    if resetTotal > 0:
      result.add ", pending reset " & $(resetTotal - resetLeft) & "/" & $resetTotal &
        " bytes"

when hasAsyncSupport:
  proc waitWritableLocked*(
      stop: ref StreamStop, mayWrite: MayWrite = nil
  ): Future[void] {.async.} =
    ## Wait, yielding, until stdout takes bytes, with the lock already held.
    ## `ssDone` on an error too, for the next write to report.
    let aborts = writeAborts
    for _ in 1 ..< WriteMaxBlockedWaits:
      if writeAborts != aborts or not (mayWrite.isNil or mayWrite()):
        stop[] = ssAborted
        return
      if pollWritable(STDOUT_FILENO, 0) != wwNotReady:
        stop[] = ssDone
        return
      await sleepMs(WriteBlockedWaitMs)
    stop[] = ssStalled

  proc writeStreamLocked*(
      data: string,
      onPartial: set[StreamReset],
      maxBlockedWaits = WriteMaxBlockedWaits,
      stop: ref StreamStop = nil,
      resetAlone = false,
      progress: ref int = nil,
      mayWrite: MayWrite = nil,
  ): Future[int] {.async.} =
    ## Async `writeStream` with the lock already held. Same reset/empty/stop
    ## contract, but yields (`await sleepMs`) instead of blocking and gives up
    ## after `maxBlockedWaits` no-progress attempts; `stop` tells why it ended.
    ## With `resetAlone`, a pending reset goes out even if `data` is empty.
    ## Single proc to avoid a per-write Future. A chronos cancel is
    ## re-raised instead of swallowed, so a caller's `finally` can record the
    ## stopped write (the frame paths start their outcome at `swPartial` for
    ## exactly that); other errors are swallowed as a short count. Also stops
    ## short after an `abortWaitingWrite`, or once `mayWrite` says no.
    if not stop.isNil:
      stop[] = ssDone
    if not progress.isNil:
      progress[] = 0
    if data.len == 0 and not resetAlone:
      return 0
    if not stop.isNil:
      stop[] = ssFailed

    var
      total = 0 ## bytes of `data` written
      resetLeft = 0 ## bytes of the pending reset still to write before it
      resetTotal = 0
      blockedWaits = 0
    let
      fd = asyncStreamFd()
      aborts = writeAborts
    # The reset goes through the same loop, ahead of the data, so a cut reset
    # and a cut data write share one wait budget. Which parts of the pending
    # reset it covers is snapshotted here: `resume` does not take the lock, so
    # a reset can be marked pending while this write awaits, and it must
    # survive the clear below.
    let sentReset = pendingReset
    let resetBytes = resetSeq(sentReset)
    resetLeft = resetBytes.len
    resetTotal = resetLeft

    template taken(): bool =
      writeAborts != aborts or (total == 0 and not (mayWrite.isNil or mayWrite()))

    try:
      while (resetLeft > 0 or total < data.len) and not taken():
        var n: int
        withNonBlocking(fd):
          n =
            if resetLeft > 0:
              posix.write(
                fd, unsafeAddr resetBytes[resetBytes.len - resetLeft], resetLeft
              ).int
            else:
              posix.write(fd, unsafeAddr data[total], data.len - total).int

        case classifyWriteResult(n)
        of woProgress:
          if resetLeft > 0:
            resetLeft -= n
            if resetLeft == 0:
              # Only the parts this write sent are done: a reset marked pending
              # while it was in flight stays pending for the next write.
              pendingReset = pendingReset - sentReset
          else:
            total += n
            if not progress.isNil:
              progress[] = total
          blockedWaits = 0
        of woInterrupted:
          # Interrupted before writing anything. Yield before retrying so a
          # signal storm (e.g. SIGWINCH during a resize drag) can't starve the
          # event loop, and count it so a relentless storm can't loop forever.
          inc blockedWaits
          if blockedWaits >= maxBlockedWaits:
            when defined(celinaDebug):
              stderr.writeLine(
                "Warning: writeStreamLocked gave up after " & $maxBlockedWaits &
                  " interrupted writes (" &
                  writeProgress(total, data.len, resetLeft, resetTotal) & ")"
              )
            break
          await sleepMs(0)
        of woWouldBlock:
          # Stdout not ready.
          # Probe writability, yield, and give up after `maxBlockedWaits`
          # no-progress waits; drainage resets the counter via woProgress.
          inc blockedWaits
          if blockedWaits >= maxBlockedWaits:
            if not stop.isNil:
              stop[] = ssStalled
            when defined(celinaDebug):
              stderr.writeLine(
                "Warning: writeStreamLocked gave up after " & $maxBlockedWaits &
                  " blocked writes (" &
                  writeProgress(total, data.len, resetLeft, resetTotal) & ")"
              )
            break
          case pollWritable(fd, 0) # non-blocking probe; never blocks the event loop
          of wwError:
            # stdout went away (POLLHUP/POLLERR); stop and report bytes sent.
            when defined(celinaDebug):
              stderr.writeLine(
                "Warning: writeStreamLocked stdout error (" &
                  writeProgress(total, data.len, resetLeft, resetTotal) & ")"
              )
            break
          of wwWritable:
            # Writable again: yield once and retry promptly.
            await sleepMs(0)
          of wwNotReady:
            # Still full: back off cooperatively before re-probing the fd.
            await sleepMs(WriteBlockedWaitMs)
        of woHardError:
          # Hard error, or a 0-byte write we can't make progress on. Stop and
          # report how much actually made it out.
          when defined(celinaDebug):
            stderr.writeLine(
              "Warning: writeStreamLocked hard error (" &
                writeProgress(total, data.len, resetLeft, resetTotal) & ")"
            )
          break
      if not stop.isNil:
        if resetLeft == 0 and total >= data.len:
          stop[] = ssDone
        elif taken():
          stop[] = ssAborted
    except CancelledError as e:
      # Let chronos cancellation propagate (the `finally` still marks the
      # reset) so `cancelAndWait`-based shutdown can tear the write down,
      # instead of the catch-all below swallowing it and reporting a normal
      # outcome. asyncdispatch never raises this type, so this is a no-op there.
      raise e
    except CatchableError:
      # Preserve the old contract of never raising on ordinary I/O errors:
      # report however many bytes already made it out.
      discard
    finally:
      # A reset cut off partway stays pending. A data write that stopped (or was
      # cancelled) after some byte went out marks what the write needs undone,
      # and gets one try that never waits. A cancel before the first byte of
      # `data` leaves the stream where the last completed write left it.
      if resetLeft == 0 and total > 0 and total < data.len:
        withNonBlocking(fd):
          markPartialWrite(onPartial, fd = fd)

    result = total
