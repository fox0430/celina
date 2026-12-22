## Shared test helper that captures what a block writes to stdout.

import std/[os, posix, tempfiles, termios, atomics]

from ../celina/core/events import clearInputClosed, clearPendingByte
from ../celina/core/terminal_common import applyTerminalConfig, getRawModeConfig

proc captureStdout*(body: proc()): string =
  ## Run `body` with stdout redirected to a pipe and return what it wrote.
  ## Returns "" without running `body` if the redirect cannot be set up.
  ## The pipe is read only after `body` returns, so `body` must not write
  ## more than the pipe buffer holds.
  stdout.flushFile()
  let saved = dup(STDOUT_FILENO)
  if saved == -1:
    return ""
  var fds: array[2, cint]
  if pipe(fds) != 0:
    discard close(saved)
    return ""
  discard dup2(fds[1], STDOUT_FILENO)
  discard close(fds[1])
  try:
    try:
      body()
    finally:
      discard dup2(saved, STDOUT_FILENO)
      discard close(saved)
    # The write end is closed now, so read until EOF.
    var buf = newString(4096)
    while true:
      let n = posix.read(fds[0], addr buf[0], buf.len.cint)
      if n <= 0:
        break
      result.add buf[0 ..< n]
  finally:
    discard close(fds[0])

proc withFailingStdout*(body: proc()) =
  ## Run `body` with stdout on a read-only fd, so every write to it fails
  ## with EBADF.
  stdout.flushFile()
  let saved = dup(STDOUT_FILENO)
  let roFd = open("/dev/null", O_RDONLY)
  doAssert saved != -1 and roFd != -1
  discard dup2(roFd, STDOUT_FILENO)
  discard close(roFd)
  try:
    body()
  finally:
    discard dup2(saved, STDOUT_FILENO)
    discard close(saved)

when defined(linux):
  var RLIMIT_FSIZE {.importc: "RLIMIT_FSIZE", header: "<sys/resource.h>".}: cint

  var cutWritesLeft = 0
    ## Writes still to fail at the limit before `liftFileSizeLimit` lifts it.

  proc liftFileSizeLimit(sig: cint) {.noconv.} =
    let savedErrno = errno
    dec cutWritesLeft
    if cutWritesLeft <= 0:
      var limit: RLimit
      if getrlimit(RLIMIT_FSIZE, limit) == 0:
        limit.rlim_cur = limit.rlim_max
        discard setrlimit(RLIMIT_FSIZE, limit)
    errno = savedErrno

  proc clearerr(f: File) {.importc, header: "<stdio.h>".}

  proc captureCutStdout*(limit: int, body: proc(), failedWrites = 1): string =
    ## Run `body` with stdout on a file that takes only `limit` bytes, and
    ## return what reached the file. The write that crosses `limit` stops
    ## there and the next `failedWrites` writes fail at once, like a tty that
    ## stopped draining but with no retry budget to wait out; the SIGXFSZ from
    ## the last of them lifts the limit, so later writes go through. Clears
    ## the stdio error flag a cut `fflush` sets, so a later `stdout.write`
    ## does not raise. Linux only: other systems may refuse the whole crossing
    ## write.
    let (file, path) = createTempFile("celina_cut_stdout_", "")
    defer:
      file.close()
      removeFile(path)
    stdout.flushFile()
    var act, oldAct: Sigaction
    act.sa_handler = liftFileSizeLimit
    discard sigemptyset(act.sa_mask)
    doAssert sigaction(SIGXFSZ, act, oldAct) == 0
    var saved: RLimit
    doAssert getrlimit(RLIMIT_FSIZE, saved) == 0
    let savedStdout = dup(STDOUT_FILENO)
    doAssert savedStdout != -1
    discard dup2(file.getFileHandle(), STDOUT_FILENO)
    cutWritesLeft = failedWrites
    var limited = saved
    limited.rlim_cur = limit
    doAssert setrlimit(RLIMIT_FSIZE, limited) == 0
    try:
      body()
    finally:
      discard setrlimit(RLIMIT_FSIZE, saved)
      discard sigaction(SIGXFSZ, oldAct, nil)
      clearerr(stdout)
      discard dup2(savedStdout, STDOUT_FILENO)
      discard close(savedStdout)
    readFile(path)

proc withStdinPipe(input: string, endAfterInput: bool, body: proc()) =
  var fds: array[2, cint]
  doAssert pipe(fds) == 0
  let saved = dup(STDIN_FILENO)
  doAssert saved != -1
  discard dup2(fds[0], STDIN_FILENO)
  discard close(fds[0])
  # An end of input seen on the old stdin is not this pipe's.
  clearInputClosed()
  var writerOpen = true
  try:
    if input.len > 0:
      doAssert posix.write(fds[1], unsafeAddr input[0], input.len) == input.len
    if endAfterInput:
      discard close(fds[1])
      writerOpen = false
    body()
  finally:
    discard dup2(saved, STDIN_FILENO)
    discard close(saved)
    if writerOpen:
      discard close(fds[1])
    clearInputClosed()

proc withStdinInput*(input: string, body: proc()) =
  ## Run `body` with stdin replaced by a pipe that holds `input`. The write
  ## end stays open until `body` returns, so once `input` is read, stdin
  ## has no data (and no EOF) to report.
  withStdinPipe(input, false, body)

proc withEndedStdin*(input: string, body: proc()) =
  ## Run `body` with stdin replaced by a pipe that holds `input` and whose
  ## write end is already closed, so once `input` is read, stdin reports end
  ## of file.
  withStdinPipe(input, true, body)

proc posix_openpt(flags: cint): cint {.importc, header: "<stdlib.h>".}
proc grantpt(fd: cint): cint {.importc, header: "<stdlib.h>".}
proc unlockpt(fd: cint): cint {.importc, header: "<stdlib.h>".}
proc ptsname(fd: cint): cstring {.importc, header: "<stdlib.h>".}
var TIOCSWINSZ {.importc, header: "<sys/ioctl.h>".}: culong

proc openPtyPair*(): tuple[master, slave: cint] =
  ## Open a pty and return its master and slave fds, or (-1, -1) if it cannot
  ## be set up. The caller closes both.
  let master = posix_openpt(O_RDWR or O_NOCTTY)
  if master == -1:
    return (cint(-1), cint(-1))
  if grantpt(master) == 0 and unlockpt(master) == 0:
    let slaveName = ptsname(master)
    if slaveName != nil:
      let slave = open(slaveName, O_RDWR or O_NOCTTY)
      if slave != -1:
        return (master, slave)
  discard close(master)
  (cint(-1), cint(-1))

proc drainPty*(master: cint, output: var string) =
  ## Append what the slave side wrote and the master has not read yet.
  discard fcntl(master, F_SETFL, fcntl(master, F_GETFL) or O_NONBLOCK)
  var buf = newString(4096)
  while true:
    let n = posix.read(master, addr buf[0], buf.len)
    if n <= 0:
      break
    output.add buf[0 ..< n]

proc stallPty*() =
  ## Fill the pty through a second description, so stdout keeps its flags.
  let fd = posix.open(ttyname(STDOUT_FILENO), O_WRONLY or O_NONBLOCK or O_NOCTTY)
  doAssert fd != -1
  var filler = newString(4096)
  # The kernel moves the bytes on in the background, which makes room again.
  var idle = 0
  while idle < 10:
    inc idle
    for size in [filler.len, 1]:
      while posix.write(fd, addr filler[0], size) > 0:
        idle = 0
    sleep(5)
  discard close(fd)

proc withPtyStdout*(cols, rows: int, output: var string, body: proc()): bool =
  ## Run `body` with stdout on a pty of the given size and append what it
  ## wrote to `output`. Returns false without running `body` if the pty cannot
  ## be set up. Output is drained only afterwards, so keep it within the pty
  ## buffer.
  stdout.flushFile()
  let (master, slave) = openPtyPair()
  if master == -1:
    return false
  defer:
    discard close(master)
  var ws = IOctl_WinSize(ws_row: rows.cushort, ws_col: cols.cushort)
  if ioctl(slave, TIOCSWINSZ, addr ws) != 0:
    discard close(slave)
    return false
  let saved = dup(STDOUT_FILENO)
  if saved == -1:
    discard close(slave)
    return false
  if dup2(slave, STDOUT_FILENO) == -1:
    discard close(slave)
    discard close(saved)
    return false
  try:
    body()
  finally:
    stdout.flushFile()
    discard dup2(saved, STDOUT_FILENO)
    discard close(saved)
    drainPty(master, output)
    # Closed only after the drain: the last slave close may drop unread output
    # on some systems.
    discard close(slave)
  true

proc withPtyStdout*(cols, rows: int, body: proc()): bool =
  ## `withPtyStdout` that discards the output.
  var output: string
  withPtyStdout(cols, rows, output, body)

proc withRawPty*(cols, rows: int, output: var string, body: proc(master: cint)): bool =
  ## Run `body` with stdin and stdout on a raw pty of the given size, and
  ## append what it wrote to `output`. `body` gets the master, to type into
  ## (`typeInto`) or resize. Returns false without running `body` if the pty
  ## cannot be set up. Output is drained only afterwards, so keep it within the
  ## pty buffer.
  stdout.flushFile()
  let (master, slave) = openPtyPair()
  if master == -1:
    return false
  defer:
    discard close(master)
  var ws = IOctl_WinSize(ws_row: rows.cushort, ws_col: cols.cushort)
  var t: Termios
  if ioctl(slave, TIOCSWINSZ, addr ws) != 0 or tcgetattr(slave, addr t) != 0:
    discard close(slave)
    return false
  applyTerminalConfig(t, getRawModeConfig())
  discard tcsetattr(slave, TCSANOW, addr t)
  let savedIn = dup(STDIN_FILENO)
  let savedOut = dup(STDOUT_FILENO)
  if savedIn == -1 or savedOut == -1 or dup2(slave, STDIN_FILENO) == -1 or
      dup2(slave, STDOUT_FILENO) == -1:
    # Only stdin can have been replaced: stdout is the last step.
    if savedIn != -1:
      discard dup2(savedIn, STDIN_FILENO)
      discard close(savedIn)
    if savedOut != -1:
      discard close(savedOut)
    discard close(slave)
    return false
  clearPendingByte()
  clearInputClosed()
  try:
    body(master)
  finally:
    stdout.flushFile()
    discard dup2(savedIn, STDIN_FILENO)
    discard dup2(savedOut, STDOUT_FILENO)
    discard close(savedIn)
    discard close(savedOut)
    clearPendingByte()
    clearInputClosed()
    drainPty(master, output)
    discard close(slave)
  true

proc typeInto*(master: cint, typed: string) =
  ## Send `typed` to the pty's stdin side, as if typed or sent by the terminal.
  if typed.len > 0:
    doAssert posix.write(master, unsafeAddr typed[0], typed.len) == typed.len

proc resizePty*(master: cint, cols, rows: int) =
  var ws = IOctl_WinSize(ws_row: rows.cushort, ws_col: cols.cushort)
  doAssert ioctl(master, TIOCSWINSZ, addr ws) == 0

proc withRawPty*(
    cols, rows: int, typed: string, output: var string, body: proc()
): bool =
  ## `withRawPty` with `typed` already waiting on stdin, such as a cursor
  ## position reply.
  withRawPty(
    cols,
    rows,
    output,
    proc(master: cint) =
      typeInto(master, typed)
      body(),
  )

var watchdogArmed: Atomic[bool]
var watchdog: Thread[tuple[name: string, ms: int]]

proc watchdogBody(args: tuple[name: string, ms: int]) {.thread.} =
  var waited = 0
  while watchdogArmed.load and waited < args.ms:
    sleep(10)
    inc waited, 10
  if watchdogArmed.load:
    stderr.writeLine "  [FAILED] " & args.name & ": no return within " & $args.ms & "ms"
    quit(1)

proc armWatchdog*(name: string, ms = 5000) =
  ## Fail the run with `name` unless `disarmWatchdog` comes within `ms`, so a
  ## test that hangs fails instead of stalling the suite.
  watchdogArmed.store(true)
  createThread(watchdog, watchdogBody, (name, ms))

proc disarmWatchdog*() =
  watchdogArmed.store(false)
  joinThread(watchdog)
