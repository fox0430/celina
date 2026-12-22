# Test suite for async_io module
#
import std/[unittest, posix, deques, importutils, options, termios]
from std/times import epochTime, initDuration

import ../celina/async/async_backend
import ../celina/async/async_io {.all.}
import ../celina/core/[colors, terminal_common, output_stream, geometry]
import ./stdout_capture

when hasChronos:
  import std/times

suite "AsyncIO Module Import":
  test "module imports successfully":
    # Just test that the module imports without error
    check(true)

suite "AsyncInputReader Lifecycle":
  test "newAsyncInputReader creates valid reader":
    let reader = newAsyncInputReader()
    check reader != nil
    reader.closeAsyncInputReader()

  test "closeAsyncInputReader is idempotent":
    let reader = newAsyncInputReader()
    reader.closeAsyncInputReader()
    reader.closeAsyncInputReader() # Should not crash

suite "AsyncIO Buffer Operations":
  test "clearBuffer is safe":
    let reader = newAsyncInputReader()
    reader.clearBuffer()
    reader.closeAsyncInputReader()

  test "bufferStats returns valid data":
    let reader = newAsyncInputReader()
    let stats = reader.bufferStats()
    check stats.size >= 0
    reader.closeAsyncInputReader()

  test "clearBuffer with nil reader is a no-op":
    var reader: AsyncInputReader = nil
    reader.clearBuffer()

  test "bufferStats with nil reader returns defaults":
    var reader: AsyncInputReader = nil
    let stats = reader.bufferStats()
    check(stats.size == 0)
    check(stats.available == false)

  test "bufferStats reports a stashed pending byte as available":
    let reader = newAsyncInputReader()
    # A stashed resync byte never reaches the fd, so `available` must consult
    # pendingByte to stay consistent with hasInputAsync.
    try:
      reader.setPendingByteAsync('Z'.byte)
      check reader.bufferStats().available
    finally:
      reader.closeAsyncInputReader()

suite "Async Output Functions":
  test "writeStdoutAsync writes data":
    # Reports the full byte count, not a partial single-write result.
    let bytesWritten = waitFor writeStdoutAsync(".")
    check(bytesWritten == 1)

  test "writeStdoutAsync writes a multi-byte payload in full":
    # The loop must complete a short write rather than returning one write()'s
    # partial count, so the whole length comes back.
    let payload = "abcdefghij"
    let bytesWritten = waitFor writeStdoutAsync(payload)
    check(bytesWritten == payload.len)

  test "writeStdoutAsync with empty string":
    let bytesWritten = waitFor writeStdoutAsync("")
    check(bytesWritten == 0)

  test "flushStdoutAsync completes":
    waitFor flushStdoutAsync()

  test "writeOrRaiseAsync completes a full write without raising":
    # writeOrRaiseAsync raises IOError only on a short count; a fully flushed
    # sequence (the normal case on a writable fd) must return cleanly.
    waitFor writeOrRaiseAsync("\e[0m")

  test "writeOrRaiseAsync with empty data is a no-op":
    # An empty write reports 0 of 0 bytes, so the short-count guard must not
    # misfire and raise on it.
    waitFor writeOrRaiseAsync("")

  test "tryWriteAsync completes a full write without raising":
    # tryWriteAsync is best-effort: a full write must not raise, and a truncated
    # one would only be logged under -d:celinaDebug.
    waitFor tryWriteAsync("\e[0m")

  test "tryWriteAsync with empty data is a no-op":
    waitFor tryWriteAsync("")

suite "Stdout Write Serialization":
  # writeStdoutAsync yields the event loop mid-write, so concurrent writers must
  # be serialized through tryAcquireStdoutLockImmediate/waitForStdoutLock/
  # releaseStdoutLock or their bytes interleave and corrupt escape sequences.
  # These exercise the lock directly via the {.all.} import.

  teardown:
    # Defensive isolation: these tests assert against module-global lock state, so
    # a failed assertion mid-test must not leak stdoutWriteLocked/waiters into the
    # next test and cascade spurious failures. Each test still opens with
    # `check not stdoutWriteLocked` to prove it actually started clean.
    while stdoutWriteWaiters.len > 0:
      discard stdoutWriteWaiters.popFirst()
    stdoutWriteLocked = false
    clearPendingReset()

  test "tryAcquireStdoutLockImmediate grants immediately when the lock is free":
    check not stdoutWriteLocked
    check tryAcquireStdoutLockImmediate() # free -> granted, no Future allocated
    check stdoutWriteLocked
    releaseStdoutLock()
    check not stdoutWriteLocked

  test "contended acquires park and are handed off in FIFO order":
    check not stdoutWriteLocked
    check tryAcquireStdoutLockImmediate() # free -> immediate, holds the lock
    let f2 = waitForStdoutLock() # held -> parked
    let f3 = waitForStdoutLock() # held -> parked behind f2
    check not f2.finished
    check not f3.finished
    check stdoutWriteWaiters.len == 2

    releaseStdoutLock() # hands the lock to f2, stays held
    check f2.finished
    check not f3.finished
    check stdoutWriteLocked

    releaseStdoutLock() # hands the lock to f3
    check f3.finished
    check stdoutWriteLocked

    releaseStdoutLock() # no waiter left -> lock clears
    check not stdoutWriteLocked
    check stdoutWriteWaiters.len == 0

  test "release skips an already-finished (cancelled) waiter":
    check not stdoutWriteLocked
    check tryAcquireStdoutLockImmediate() # immediate, holds the lock
    let dead = waitForStdoutLock() # parked
    let live = waitForStdoutLock() # parked behind it
    # A waiter that finished out from under the queue (here via complete(); a real
    # chronos cancellation is covered by the dedicated test below). Release must
    # skip it via the `not waiter.finished` guard and hand off to the next live one.
    dead.complete()
    check stdoutWriteWaiters.len == 2

    releaseStdoutLock() # skips `dead`, hands to `live`
    check live.finished
    check stdoutWriteLocked

    releaseStdoutLock()
    check not stdoutWriteLocked
    check stdoutWriteWaiters.len == 0

  test "writes contending for a held lock queue and each flush in full (FIFO)":
    # Hold the lock first so the writes below cannot grab it synchronously and
    # must actually park. Otherwise each small write completes in one shot before
    # the next is even launched, so nothing ever contends and the test would pass
    # even if the lock were a no-op.
    check not stdoutWriteLocked
    check tryAcquireStdoutLockImmediate()
    check stdoutWriteLocked
    let payloads = @["aa", "bbb", "cccc"]
    var futs: seq[Future[int]]
    for p in payloads:
      futs.add writeStdoutAsync(p)
    # All three are now genuinely queued behind the held lock.
    check stdoutWriteWaiters.len == payloads.len
    for f in futs:
      check not f.finished
    # Release; the queued writers drain in FIFO order, each flushing in full.
    releaseStdoutLock()
    for i in 0 ..< futs.len:
      check (waitFor futs[i]) == payloads[i].len
    check not stdoutWriteLocked
    check stdoutWriteWaiters.len == 0

  when hasChronos:
    test "a writeStdoutAsync cancelled while parked is skipped, never wedging the lock":
      # Real chronos cancellation (asyncdispatch has none): a parked writer whose
      # CancelledError fires at `await waitForStdoutLock()` must NOT release a lock
      # it never held, and the next release must skip its cancelled waiter and
      # clear the lock rather than deadlock on it.
      check not stdoutWriteLocked
      check tryAcquireStdoutLockImmediate() # the test holds the lock
      let parked = writeStdoutAsync("zz") # parks behind us
      check stdoutWriteWaiters.len == 1
      check not parked.finished

      waitFor parked.cancelAndWait()
      check parked.cancelled()
      check stdoutWriteLocked # we still hold it; the cancelled writer didn't touch it
      check stdoutWriteWaiters.len == 1 # cancelled waiter lingers until release

      releaseStdoutLock() # must skip the cancelled waiter and clear the lock
      check not stdoutWriteLocked
      check stdoutWriteWaiters.len == 0

    test "a writeStdoutAsync cancelled mid-write sends the abort sequence before releasing the lock":
      # Fill a non-blocking pipe so the write stops partway on EAGAIN, drain it,
      # then cancel. The cut-off write must be followed by the abort sequence
      # before the next writer gets the lock.
      check not stdoutWriteLocked
      var fds: array[2, cint]
      require pipe(fds) == 0
      for fd in fds:
        discard fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) or O_NONBLOCK)
      stdout.flushFile()
      let saved = dup(STDOUT_FILENO)
      require saved >= 0
      var tail = ""
      var fut: Future[int]
      try:
        discard dup2(fds[1], STDOUT_FILENO)
        fut = writeStdoutAsync(newString(1 shl 20))
        check not fut.finished
        var buf = newString(65536)
        while posix.read(fds[0], addr buf[0], buf.len) > 0:
          discard
        fut.cancelSoon()
        waitFor fut.join()
        let n = posix.read(fds[0], addr buf[0], buf.len)
        if n > 0:
          tail = buf[0 ..< n]
      finally:
        discard dup2(saved, STDOUT_FILENO)
        discard close(saved)
        discard close(fds[0])
        discard close(fds[1])

      check fut.cancelled
      check tail == AbortPartialSeq
      check not stdoutWriteLocked

    test "a writeStdoutAsync cancelled on a full pipe leaves the abort pending without waiting":
      # The pipe stays full, so the abort after the cut write cannot go out. It
      # gets one try that never waits instead of another ~2s budget that would
      # block the loop, and the next write sends it first.
      check not stdoutWriteLocked
      var fds: array[2, cint]
      require pipe(fds) == 0
      for fd in fds:
        discard fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) or O_NONBLOCK)
      stdout.flushFile()
      let saved = dup(STDOUT_FILENO)
      require saved >= 0
      var
        tail = ""
        elapsed = 0.0
        pendingAfterCancel = false
        n = -1
        fut: Future[int]
      try:
        discard dup2(fds[1], STDOUT_FILENO)
        fut = writeStdoutAsync(newString(1 shl 20))
        check not fut.finished
        let start = epochTime()
        fut.cancelSoon()
        waitFor fut.join()
        elapsed = epochTime() - start
        pendingAfterCancel = resetPending()
        var buf = newString(65536)
        while posix.read(fds[0], addr buf[0], buf.len) > 0:
          discard
        n = waitFor writeStdoutAsync("x")
        let r = posix.read(fds[0], addr buf[0], buf.len)
        if r > 0:
          tail = buf[0 ..< r]
      finally:
        discard dup2(saved, STDOUT_FILENO)
        discard close(saved)
        discard close(fds[0])
        discard close(fds[1])

      check fut.cancelled
      check elapsed < 1.0
      check pendingAfterCancel
      check n == 1
      check tail == AbortPartialSeq & "x"
      check not resetPending()
      check not stdoutWriteLocked

suite "Blocking Output Functions":
  test "writeStdoutBlocking writes data":
    let bytesWritten = writeStdoutBlocking(".")
    check(bytesWritten == 1)

  test "writeStdoutBlocking writes a multi-byte payload in full":
    let payload = "abcdefghij"
    let bytesWritten = writeStdoutBlocking(payload)
    check(bytesWritten == payload.len)

  test "writeStdoutBlocking with empty string":
    let bytesWritten = writeStdoutBlocking("")
    check(bytesWritten == 0)

  test "writeOrRaiseBlocking completes a full write without raising":
    writeOrRaiseBlocking("\e[0m")

  test "writeOrRaiseBlocking with empty data is a no-op":
    writeOrRaiseBlocking("")

  test "tryWriteBlocking completes a full write without raising":
    tryWriteBlocking("\e[0m")

  test "tryWriteBlocking with empty data is a no-op":
    tryWriteBlocking("")

  test "tryWriteBlocking aborts a sequence cut off partway before the next write":
    when defined(linux):
      let output = captureCutStdout(
        4,
        proc() =
          tryWriteBlocking("\e[12;34H")
          tryWriteBlocking("x"),
      )
      check output == "\e[12" & AbortPartialSeq & "x"
    else:
      skip()

suite "Pending reset":
  # A write cut off partway whose reset could not go out either leaves the reset
  # pending in output_stream; the next write of any kind sends it first.

  teardown:
    clearPendingReset()

  test "writeStdoutAsync sends a pending reset before its data":
    when defined(linux):
      var
        n = -1
        m = -1
        pendingAfterCut = false
      let output = captureCutStdout(
        4,
        proc() =
          n = waitFor writeStdoutAsync("\e[12;34H")
          pendingAfterCut = resetPending()
          m = waitFor writeStdoutAsync("x"),
        failedWrites = 2,
      )
      check n == 4
      check pendingAfterCut
      check m == 1
      check output == "\e[12" & AbortPartialSeq & "x"
      check not resetPending()
    else:
      skip()

  test "writeStdoutAsync writes nothing while the pending reset cannot go out":
    var n = -1
    withFailingStdout(
      proc() =
        markPartialWrite({})
        n = waitFor writeStdoutAsync("x")
    )
    check n == 0
    check resetPending()

    var m = -1
    let output = captureStdout(
      proc() =
        m = waitFor writeStdoutAsync("y")
    )
    check m == 1
    check output == AbortPartialSeq & "y"
    check not resetPending()

  # `resume` does not take the stdout lock, so a reset can be marked pending
  # while a write that already started sending one awaits. The write clears
  # only the parts it sent, so what `resume` named is still pending when the
  # write returns; clearing the whole set would drop it and the shell would
  # inherit the attributes the other program left set.
  when defined(posix):
    type InFlightResetProbe = tuple[pendingAfter: bool, note: string]

    proc markResetPendingDuringWrite(): Future[InFlightResetProbe] {.async.} =
      var fds: array[2, cint]
      if pipe(fds) != 0:
        return (pendingAfter: false, note: "pipe failed")
      for fd in fds:
        if fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) or O_NONBLOCK) < 0:
          discard close(fds[0])
          discard close(fds[1])
          return (pendingAfter: false, note: "cannot set O_NONBLOCK")
      stdout.flushFile()
      let saved = dup(STDOUT_FILENO)
      if saved < 0:
        discard close(fds[0])
        discard close(fds[1])
        return (pendingAfter: false, note: "dup failed")

      var
        pendingAfter = false
        note = ""
      try:
        discard dup2(fds[1], STDOUT_FILENO)
        # Fill the pipe so the write below parks while sending its reset, which
        # is the window `resume` writes into. The loop stops at EAGAIN, so this
        # holds for any pipe capacity and needs no F_SETPIPE_SZ.
        var filler = newString(65536)
        while posix.write(fds[1], addr filler[0], filler.len.cint) > 0:
          discard
        setPendingReset({srAbort})
        let fut = writeStdoutAsync("x")
        # The body of `writeStdoutAsync` runs up to its first await, so the
        # reset write has already been tried and is parked by now. A finished
        # future means the pipe drained under it and there was no window here.
        if fut.finished:
          note = "the write did not park on a full pipe"
        else:
          # What `resume` does, lock-free, while the write above is in flight.
          setPendingReset({srSgr})
          # Drain so the parked write can go on; it re-polls on its own timer.
          var buf = newString(65536)
          while posix.read(fds[0], addr buf[0], buf.len.cint) > 0:
            discard
          discard await fut
          pendingAfter = resetPending()
      finally:
        discard dup2(saved, STDOUT_FILENO)
        discard close(saved)
        discard close(fds[0])
        discard close(fds[1])
      (pendingAfter: pendingAfter, note: note)

  test "a reset marked pending while a write is in flight survives that write":
    when defined(posix):
      let (pendingAfter, note) = waitFor markResetPendingDuringWrite()
      check note == ""
      check pendingAfter
      # And it is not only a flag: the next write still sends it first.
      let output = captureStdout(
        proc() =
          discard waitFor writeStdoutAsync("y")
      )
      check output == resetSequence() & "y"
      check not resetPending()
    else:
      skip()

  test "the blocking writes send a reset a cut async write left pending":
    when defined(linux):
      let output = captureCutStdout(
        4,
        proc() =
          discard waitFor writeStdoutAsync("\e[12;34H")
          tryWriteBlocking("x"),
        failedWrites = 2,
      )
      check output == "\e[12" & AbortPartialSeq & "x"
      check not resetPending()
    else:
      skip()

suite "Shared Blocking Write Loop":
  # writeAllBlocking is the loop that writeStdoutBlocking (and the sync
  # writeWithRetry) delegate to. These cover both the full-write path and the
  # give-up/short-count path that drives the raise in writeOrRaise*.
  test "writeAllBlocking writes a full payload":
    check writeAllBlocking(STDOUT_FILENO.cint, "abc") == 3

  test "writeAllBlocking with empty data is a no-op":
    check writeAllBlocking(STDOUT_FILENO.cint, "") == 0

  test "writeAllBlocking reports a short count on an unwritable fd":
    # A read-only fd makes posix.write fail with EBADF -> woHardError -> give up,
    # so the loop returns a short count. This is the condition writeOrRaiseAsync/
    # writeOrRaiseBlocking turn into an IOError, exercised without wedging real
    # stdout (which would block for the full ~2s retry budget).
    let roFd = posix.open("/dev/null", O_RDONLY)
    check roFd >= 0
    let n = writeAllBlocking(roFd.cint, "abc")
    discard posix.close(roFd)
    check n == 0

suite "Async Input Functions":
  test "hasInputAsync with nil reader returns false":
    var reader: AsyncInputReader = nil
    let hasInput = waitFor reader.hasInputAsync(0)
    check hasInput == false

  test "readCharAsync tells a 0x00 byte from no byte":
    proc read() =
      let reader = newAsyncInputReader()
      try:
        check (waitFor reader.readCharAsync()) == some('\0')
        check (waitFor reader.readCharAsync()).isNone
      finally:
        reader.closeAsyncInputReader()

    withStdinInput("\0", read)

  test "unreadInput puts bytes back before the unread rest":
    proc read() =
      let reader = newAsyncInputReader()
      try:
        check reader.readCharNonBlocking() == some('a')
        check reader.readCharNonBlocking() == some('b')
        reader.unreadInput("B")
        check reader.bufferStats().size == 3
        reader.unreadInput("xyz")
        var got = ""
        while (let c = reader.readCharNonBlocking(); c.isSome):
          got.add(c.get)
        check got == "xyzBcd"
        check reader.bufferStats().size == 0
      finally:
        reader.closeAsyncInputReader()

    withStdinInput("abcd", read)

  test "hasInputAsync reports a stashed pending byte":
    let reader = newAsyncInputReader()
    # try/finally so a failed check still closes the reader; otherwise the
    # leaked selector/STDIN registration could cascade into later tests.
    try:
      # A UTF-8 resync byte (Unicode §3.9) lives only in pendingByte, never on
      # the fd, so hasDataAvailable can't see it. hasInputAsync must still
      # report it.
      reader.setPendingByteAsync('Z'.byte)
      check waitFor reader.hasInputAsync(0)
      # And it is exactly what the next read hands back, not stranded.
      check reader.readCharNonBlocking() == some('Z')
    finally:
      reader.closeAsyncInputReader()

  test "readStdinAsync with timeout":
    let reader = newAsyncInputReader()
    let data = waitFor reader.readStdinAsync(1)
    check data.len >= 0
    reader.closeAsyncInputReader()

  test "readStdinAsync drains a stashed pending byte":
    let reader = newAsyncInputReader()
    # hasInputAsync/bufferStats report a stashed byte as available, so
    # readStdinAsync must be able to consume it; otherwise a
    # hasInputAsync()/readStdinAsync() loop spins on the invisible byte.
    try:
      reader.setPendingByteAsync('Z'.byte)
      let data = waitFor reader.readStdinAsync(0)
      check data.len >= 1
      check data[0] == 'Z' # stashed byte is drained first, before any fd data
    finally:
      reader.closeAsyncInputReader()

suite "AsyncInputReader Non-Blocking Operations":
  test "reader lifecycle":
    let reader = newAsyncInputReader()
    check reader != nil
    reader.closeAsyncInputReader()

  test "multiple reader instances":
    let reader1 = newAsyncInputReader()
    let reader2 = newAsyncInputReader()
    check reader1 != nil
    check reader2 != nil
    reader1.closeAsyncInputReader()
    reader2.closeAsyncInputReader()

suite "ceilMs":
  test "rounds a partial millisecond up":
    check ceilMs(initDuration(nanoseconds = 1)) == 1
    check ceilMs(initDuration(microseconds = 999)) == 1
    check ceilMs(initDuration(milliseconds = 2)) == 2
    check ceilMs(initDuration(nanoseconds = 2_000_001)) == 3

  test "is 0 once the time has passed":
    check ceilMs(initDuration()) == 0
    check ceilMs(initDuration(milliseconds = -3)) == 0

suite "AsyncInputReader end of input":
  test "a polling-mode reader reads to the end of a pipe that only hangs up":
    # A drained pipe whose writer is gone reports POLLHUP without POLLIN.
    privateAccess(AsyncInputReader)
    proc readToEnd() =
      let reader = newAsyncInputReader()
      try:
        reader.usePolling = true
        check reader.hasDataAvailable(0)
        check reader.readNonBlocking() == ""
        check reader.isClosed
        check not reader.hasDataAvailable(0)
      finally:
        reader.closeAsyncInputReader()

    withEndedStdin("", readToEnd)

  test "a hasInputAsync/readStdinAsync loop stops at the end of input":
    proc readLoop() =
      let reader = newAsyncInputReader()
      try:
        var data = ""
        var reads = 0
        while reads < 10 and (waitFor reader.hasInputAsync(0)):
          data.add(waitFor reader.readStdinAsync(0))
          inc reads
        check data == "ab"
        check reads < 10
        check reader.isClosed
      finally:
        reader.closeAsyncInputReader()

    withEndedStdin("ab", readLoop)

suite "Cursor position query":
  test "the reply is taken out and the typeahead goes after older input":
    privateAccess(AsyncInputReader)
    proc query() =
      let reader = newAsyncInputReader()
      try:
        reader.buffer = "old"
        let started = epochTime()
        check (waitFor reader.readCursorReplyAsync(1000)) == some(pos(2, 1))
        check epochTime() - started < 0.5
        check reader.buffer == "oldnewtail"
      finally:
        reader.closeAsyncInputReader()

    withStdinInput("new\x1b[2;3Rtail", query)

  test "the deadline gives none and keeps the bytes":
    privateAccess(AsyncInputReader)
    proc query() =
      let reader = newAsyncInputReader()
      try:
        let started = epochTime()
        check (waitFor reader.readCursorReplyAsync(50)).isNone
        check epochTime() - started >= 0.04
        check reader.buffer == "xy"
      finally:
        reader.closeAsyncInputReader()

    withStdinInput("xy", query)

  test "a huge timeout does not overflow":
    proc query() =
      let reader = newAsyncInputReader()
      try:
        check (waitFor reader.readCursorReplyAsync(int.high)) == some(pos(0, 0))
      finally:
        reader.closeAsyncInputReader()

    withStdinInput("\x1b[1;1R", query)

  test "queryCursorPositionAsync gives none at once off a terminal":
    proc query() =
      let reader = newAsyncInputReader()
      try:
        let started = epochTime()
        check (waitFor reader.queryCursorPositionAsync(2000)).isNone
        check epochTime() - started < 0.5
        check reader.readCharNonBlocking() == some('k')
      finally:
        reader.closeAsyncInputReader()

    withStdinInput("k", query)

  test "queryCursorPositionAsync asks a raw terminal and reads its reply":
    let (master, slave) = openPtyPair()
    if master != -1:
      var t: Termios
      discard tcgetattr(slave, addr t)
      applyTerminalConfig(t, getRawModeConfig())
      discard tcsetattr(slave, TCSANOW, addr t)
      stdout.flushFile()
      let savedIn = dup(STDIN_FILENO)
      let savedOut = dup(STDOUT_FILENO)
      var answer: Option[Position]
      var sent = ""
      try:
        discard dup2(slave, STDIN_FILENO)
        discard dup2(slave, STDOUT_FILENO)
        var reply = "\x1b[3;7Rk"
        discard posix.write(master, addr reply[0], reply.len.cint)
        let reader = newAsyncInputReader()
        try:
          answer = waitFor reader.queryCursorPositionAsync(1000)
          if reader.readCharNonBlocking() != some('k'):
            answer = none(Position)
        finally:
          reader.closeAsyncInputReader()
      finally:
        discard dup2(savedIn, STDIN_FILENO)
        discard dup2(savedOut, STDOUT_FILENO)
        discard close(savedIn)
        discard close(savedOut)
      discard fcntl(master, F_SETFL, fcntl(master, F_GETFL) or O_NONBLOCK)
      var buf = newString(64)
      let n = posix.read(master, addr buf[0], buf.len)
      if n > 0:
        sent = buf[0 ..< n]
      discard close(slave)
      discard close(master)
      check answer == some(pos(6, 2))
      check sent == "\x1b[6n"

  test "queryCursorPositionAsync sends a pending reset before stdio text":
    let (master, slave) = openPtyPair()
    if master != -1:
      var t: Termios
      discard tcgetattr(slave, addr t)
      applyTerminalConfig(t, getRawModeConfig())
      discard tcsetattr(slave, TCSANOW, addr t)
      stdout.flushFile()
      let savedIn = dup(STDIN_FILENO)
      let savedOut = dup(STDOUT_FILENO)
      var sent = ""
      try:
        discard dup2(slave, STDIN_FILENO)
        discard dup2(slave, STDOUT_FILENO)
        var reply = "\x1b[3;7R"
        discard posix.write(master, addr reply[0], reply.len.cint)
        setPendingReset({srAbort})
        stdout.write("Name: ")
        let reader = newAsyncInputReader()
        try:
          discard waitFor reader.queryCursorPositionAsync(1000)
        finally:
          reader.closeAsyncInputReader()
      finally:
        clearPendingReset()
        discard dup2(savedIn, STDIN_FILENO)
        discard dup2(savedOut, STDOUT_FILENO)
        discard close(savedIn)
        discard close(savedOut)
      # Reset, text and query are separate writes, so one read can miss some.
      drainPty(master, sent)
      discard close(slave)
      discard close(master)
      check sent == AbortPartialSeq & "Name: \x1b[6n"

suite "Stdout nonblocking write guard":
  when defined(posix):
    test "a blocking stdout pipe is non-blocking only for the write":
      var fds: array[2, cint]
      require pipe(fds) == 0
      stdout.flushFile()
      let saved = dup(STDOUT_FILENO)
      require saved >= 0
      var
        n = -1
        elapsed = 0.0
      try:
        discard dup2(fds[1], STDOUT_FILENO)
        discard
          fcntl(STDOUT_FILENO, F_SETFL, fcntl(STDOUT_FILENO, F_GETFL) or O_NONBLOCK)
        var filler = newString(65536)
        while posix.write(fds[1], addr filler[0], filler.len.cint) > 0:
          discard
        discard fcntl(
          STDOUT_FILENO, F_SETFL, fcntl(STDOUT_FILENO, F_GETFL) and not O_NONBLOCK
        )
        let start = epochTime()
        let write = writeStdoutAsync("hello")
        # Others share the flag, so it is off while the write waits too.
        check not write.finished
        check (fcntl(STDOUT_FILENO, F_GETFL) and O_NONBLOCK) == 0
        n = waitFor write
        elapsed = epochTime() - start
        check (fcntl(STDOUT_FILENO, F_GETFL) and O_NONBLOCK) == 0
      finally:
        discard dup2(saved, STDOUT_FILENO)
        discard close(saved)
        discard close(fds[0])
        discard close(fds[1])
      check n == 0
      check elapsed < 10.0

    test "a write keeps an already non-blocking stdout non-blocking":
      var fds: array[2, cint]
      require pipe(fds) == 0
      stdout.flushFile()
      let saved = dup(STDOUT_FILENO)
      require saved >= 0
      var n = -1
      try:
        discard dup2(fds[1], STDOUT_FILENO)
        discard
          fcntl(STDOUT_FILENO, F_SETFL, fcntl(STDOUT_FILENO, F_GETFL) or O_NONBLOCK)
        n = waitFor writeStdoutAsync("x")
        check (fcntl(STDOUT_FILENO, F_GETFL) and O_NONBLOCK) != 0
      finally:
        discard dup2(saved, STDOUT_FILENO)
        discard close(saved)
        discard close(fds[0])
        discard close(fds[1])
      check n == 1
