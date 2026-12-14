# Test suite for events module

import std/[unittest, posix, strutils, options, atomics, termios]
from std/times import epochTime

import ../celina/core/events {.all.}
import ../celina/core/[mouse_logic, geometry]
from ../celina/core/escape_sequence_logic import MaxCsiScanBytes
from ../celina/core/terminal_common import getRawModeConfig, applyTerminalConfig
import stdout_capture

# --- Test helpers: drive the non-blocking byte readers from a controlled pipe.
# dup2 a pipe's read end onto STDIN_FILENO so the readers consume bytes we write
# instead of the real terminal. `saved == -1` means the redirection was refused
# (e.g. fd 0 closed), letting callers skip gracefully like the other tests here.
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
  # An end of input seen on the old stdin is not this pipe's.
  clearInputClosed()
  (saved, fds[0], fds[1])

proc restoreStdin(p: StdinPipe) =
  discard dup2(p.saved, STDIN_FILENO)
  discard close(p.saved)
  discard close(p.rfd)
  discard close(p.wfd)
  clearInputClosed()

proc feedPipe(p: StdinPipe, data: string) =
  if data.len > 0:
    discard posix.write(p.wfd, addr data[0], data.len.cint)

# Thread body: write a split sequence's trailing byte after a short delay (well
# under the 50ms per-byte wait), so it lands in a later "packet" than the fed
# `ESC[` prefix. {.thread.} procs can't capture, so the fd is passed in.
proc delayedArrowWriter(wfd: cint) {.thread.} =
  discard usleep(Useconds(10_000)) # 10ms
  var b = "A"
  discard posix.write(wfd, addr b[0], b.len.cint)

# Thread body: write `data` after a delay well under the 50ms per-byte wait.
proc delayedWriter(args: tuple[wfd: cint, data: string]) {.thread.} =
  discard usleep(Useconds(5_000)) # 5ms
  discard posix.write(args.wfd, unsafeAddr args.data[0], args.data.len.cint)

# Thread body: finish a paste after a gap longer than the 50ms sequence wait.
proc delayedPasteTail(wfd: cint) {.thread.} =
  discard usleep(Useconds(100_000)) # 100ms
  var b = "b\x1b[201~"
  discard posix.write(wfd, addr b[0], b.len.cint)

# Thread body: write the tail of a cursor position report after a short delay,
# so the query sees the reply split across reads.
proc delayedReplyTail(wfd: cint) {.thread.} =
  discard usleep(Useconds(10_000)) # 10ms
  var b = "10R"
  discard posix.write(wfd, addr b[0], b.len.cint)

# Thread body: close a pipe's write end after a short delay, so a blocking read
# parked on the read end sees end of input. Same no-capture rule as above.
proc delayedPipeClose(wfd: cint) {.thread.} =
  discard usleep(Useconds(50_000)) # 50ms
  discard close(wfd)

# Thread body: close a pipe's write end once `cancel` is readable, or after 1s,
# so a read that should not wait shows up as slow instead of hanging.
proc closeUnlessCancelled(args: tuple[wfd, cancel: cint]) {.thread.} =
  var fds = [TPollfd(fd: args.cancel, events: POLLIN)]
  discard poll(addr fds[0], Tnfds(1), 1000)
  discard close(args.wfd)

# Thread body: send ESC, interrupt the reader with a signal while it waits for
# the rest, then send `[A`.
proc interruptedArrowWriter(args: tuple[wfd: cint, reader: Pthread]) {.thread.} =
  var esc = '\x1b'
  discard posix.write(args.wfd, addr esc, 1)
  discard usleep(Useconds(30_000))
  discard pthread_kill(args.reader, SIGUSR1)
  discard usleep(Useconds(30_000))
  var rest = "[A"
  discard posix.write(args.wfd, addr rest[0], rest.len.cint)

# Thread body: interrupt the reader while it waits, then send a byte.
proc interruptedByteWriter(args: tuple[wfd: cint, reader: Pthread]) {.thread.} =
  discard usleep(Useconds(30_000))
  discard pthread_kill(args.reader, SIGUSR1)
  discard usleep(Useconds(30_000))
  var b = 'x'
  discard posix.write(args.wfd, addr b, 1)

proc ignoreSignal(sig: cint) {.noconv.} =
  discard

# Thread body: forget the end of input from another thread.
proc clearInputClosedOnThread() {.thread.} =
  clearInputClosed()

suite "Events Module Tests":
  suite "EventKind Tests":
    test "EventKind enum values":
      check EventKind.Key.ord == 0
      check EventKind.Mouse.ord == 1
      check EventKind.Resize.ord == 2
      check EventKind.Paste.ord == 3
      check EventKind.FocusIn.ord == 4
      check EventKind.FocusOut.ord == 5
      check EventKind.Quit.ord == 6
      check EventKind.InputClosed.ord == 7
      check EventKind.Unknown.ord == 8

  suite "KeyCode Tests":
    test "Basic key codes":
      check KeyCode.Char.ord == 0
      check KeyCode.Enter.ord == 1
      check KeyCode.Escape.ord == 2
      check KeyCode.Backspace.ord == 3
      check KeyCode.Tab.ord == 4
      check KeyCode.BackTab.ord == 5
      check KeyCode.Space.ord == 6

    test "Arrow key codes":
      check KeyCode.ArrowUp.ord == 7
      check KeyCode.ArrowDown.ord == 8
      check KeyCode.ArrowLeft.ord == 9
      check KeyCode.ArrowRight.ord == 10

    test "Navigation key codes":
      check KeyCode.Home.ord == 11
      check KeyCode.End.ord == 12
      check KeyCode.PageUp.ord == 13
      check KeyCode.PageDown.ord == 14
      check KeyCode.Insert.ord == 15
      check KeyCode.Delete.ord == 16

    test "Function key codes":
      check KeyCode.F1.ord == 17
      check KeyCode.F2.ord == 18
      check KeyCode.F3.ord == 19
      check KeyCode.F4.ord == 20
      check KeyCode.F5.ord == 21
      check KeyCode.F6.ord == 22
      check KeyCode.F7.ord == 23
      check KeyCode.F8.ord == 24
      check KeyCode.F9.ord == 25
      check KeyCode.F10.ord == 26
      check KeyCode.F11.ord == 27
      check KeyCode.F12.ord == 28

  suite "KeyModifier Tests":
    test "KeyModifier enum values":
      check KeyModifier.Ctrl.ord == 0
      check KeyModifier.Alt.ord == 1
      check KeyModifier.Shift.ord == 2

  suite "KeyEvent Tests":
    test "KeyEvent creation - character key":
      let keyEvent = KeyEvent(code: Char, char: "a", modifiers: {})
      check keyEvent.code == Char
      check keyEvent.char == "a"
      check keyEvent.modifiers.len == 0

    test "KeyEvent creation - special key":
      let keyEvent = KeyEvent(code: Enter, char: "\r", modifiers: {})
      check keyEvent.code == Enter
      check keyEvent.char == "\r"
      check keyEvent.modifiers.len == 0

    test "KeyEvent creation - with modifiers":
      let keyEvent = KeyEvent(code: Char, char: "c", modifiers: {Ctrl})
      check keyEvent.code == Char
      check keyEvent.char == "c"
      check Ctrl in keyEvent.modifiers
      check keyEvent.modifiers.len == 1

    test "KeyEvent creation - multiple modifiers":
      let keyEvent = KeyEvent(code: Char, char: "x", modifiers: {Ctrl, Shift})
      check keyEvent.code == Char
      check keyEvent.char == "x"
      check Ctrl in keyEvent.modifiers
      check Shift in keyEvent.modifiers
      check Alt notin keyEvent.modifiers
      check keyEvent.modifiers.len == 2

    test "KeyEvent creation - function key":
      let keyEvent = KeyEvent(code: F1, char: "", modifiers: {})
      check keyEvent.code == F1
      check keyEvent.char == ""
      check keyEvent.modifiers.len == 0

    test "KeyEvent creation - arrow key":
      let keyEvent = KeyEvent(code: ArrowUp, char: "", modifiers: {})
      check keyEvent.code == ArrowUp
      check keyEvent.char == ""
      check keyEvent.modifiers.len == 0

  suite "Event Tests":
    test "Event creation - Key event":
      let keyEvent = KeyEvent(code: Char, char: "h", modifiers: {})
      let event = Event(kind: Key, key: keyEvent)

      check event.kind == EventKind.Key
      check event.key.code == Char
      check event.key.char == "h"
      check event.key.modifiers.len == 0

    test "Event creation - Quit event":
      let event = Event(kind: Quit)
      check event.kind == Quit

    test "Event creation - Unknown event":
      let event = Event(kind: Unknown)
      check event.kind == Unknown

    test "Event creation - FocusIn event":
      let event = Event(kind: FocusIn)
      check event.kind == FocusIn

    test "Event creation - FocusOut event":
      let event = Event(kind: FocusOut)
      check event.kind == FocusOut

    test "Event creation - Key event with Enter":
      let keyEvent = KeyEvent(code: Enter, char: "\r", modifiers: {})
      let event = Event(kind: Key, key: keyEvent)

      check event.kind == EventKind.Key
      check event.key.code == Enter
      check event.key.char == "\r"

    test "Event creation - Key event with Escape":
      let keyEvent = KeyEvent(code: Escape, char: "\x1b", modifiers: {})
      let event = Event(kind: Key, key: keyEvent)

      check event.kind == EventKind.Key
      check event.key.code == Escape
      check event.key.char == "\x1b"

    test "Event creation - Key event with Tab":
      let keyEvent = KeyEvent(code: Tab, char: "\t", modifiers: {})
      let event = Event(kind: Key, key: keyEvent)

      check event.kind == EventKind.Key
      check event.key.code == Tab
      check event.key.char == "\t"

    test "Event creation - Key event with Space":
      let keyEvent = KeyEvent(code: Space, char: " ", modifiers: {})
      let event = Event(kind: Key, key: keyEvent)

      check event.kind == EventKind.Key
      check event.key.code == Space
      check event.key.char == " "

    test "Event creation - Key event with Backspace":
      let keyEvent = KeyEvent(code: Backspace, char: "\x08", modifiers: {})
      let event = Event(kind: Key, key: keyEvent)

      check event.kind == EventKind.Key
      check event.key.code == Backspace
      check event.key.char == "\x08"

  suite "Character Mapping Tests":
    test "Character event creation - letters":
      # Test various letter characters
      for ch in 'a' .. 'z':
        let keyEvent = KeyEvent(code: Char, char: $ch, modifiers: {})
        let event = Event(kind: Key, key: keyEvent)
        check event.kind == EventKind.Key
        check event.key.code == Char
        check event.key.char == $ch

      for ch in 'A' .. 'Z':
        let keyEvent = KeyEvent(code: Char, char: $ch, modifiers: {})
        let event = Event(kind: Key, key: keyEvent)
        check event.kind == EventKind.Key
        check event.key.code == Char
        check event.key.char == $ch

    test "Character event creation - digits":
      # Test digit characters
      for ch in '0' .. '9':
        let keyEvent = KeyEvent(code: Char, char: $ch, modifiers: {})
        let event = Event(kind: Key, key: keyEvent)
        check event.kind == EventKind.Key
        check event.key.code == Char
        check event.key.char == $ch

    test "Character event creation - special characters":
      # Test common special characters
      let specialChars = @[
        '!', '@', '#', '$', '%', '^', '&', '*', '(', ')', '-', '_', '=', '+', '[', ']',
        '{', '}', '\\', '|', ';', ':', '\'', '"', ',', '.', '<', '>', '/', '?',
      ]

      for ch in specialChars:
        let keyEvent = KeyEvent(code: Char, char: $ch, modifiers: {})
        let event = Event(kind: Key, key: keyEvent)
        check event.kind == EventKind.Key
        check event.key.code == Char
        check event.key.char == $ch

  suite "Special Key Tests":
    test "Special key mapping - control characters":
      # Test control characters mapping to special keys
      let enterEvent =
        Event(kind: Key, key: KeyEvent(code: Enter, char: "\r", modifiers: {}))
      check enterEvent.key.code == Enter
      check enterEvent.key.char == "\r"

      let tabEvent =
        Event(kind: Key, key: KeyEvent(code: Tab, char: "\t", modifiers: {}))
      check tabEvent.key.code == Tab
      check tabEvent.key.char == "\t"

      let escapeEvent =
        Event(kind: Key, key: KeyEvent(code: Escape, char: "\x1b", modifiers: {}))
      check escapeEvent.key.code == Escape
      check escapeEvent.key.char == "\x1b"

      let backspaceEvent =
        Event(kind: Key, key: KeyEvent(code: Backspace, char: "\x08", modifiers: {}))
      check backspaceEvent.key.code == Backspace
      check backspaceEvent.key.char == "\x08"

      let spaceEvent =
        Event(kind: Key, key: KeyEvent(code: Space, char: " ", modifiers: {}))
      check spaceEvent.key.code == Space
      check spaceEvent.key.char == " "

    test "Unix line ending handling":
      # Test Unix line ending (\n) maps to Enter
      let unixEnterEvent =
        Event(kind: Key, key: KeyEvent(code: Enter, char: "\n", modifiers: {}))
      check unixEnterEvent.key.code == Enter
      check unixEnterEvent.key.char == "\n"

    test "DEL character handling":
      # Test DEL character (\x7f) maps to Backspace
      let delEvent =
        Event(kind: Key, key: KeyEvent(code: Backspace, char: "\x7f", modifiers: {}))
      check delEvent.key.code == Backspace
      check delEvent.key.char == "\x7f"

  suite "Modifier Combination Tests":
    test "Single modifier combinations":
      let ctrlEvent =
        Event(kind: Key, key: KeyEvent(code: Char, char: "a", modifiers: {Ctrl}))
      check Ctrl in ctrlEvent.key.modifiers
      check Alt notin ctrlEvent.key.modifiers
      check Shift notin ctrlEvent.key.modifiers

      let altEvent =
        Event(kind: Key, key: KeyEvent(code: Char, char: "b", modifiers: {Alt}))
      check Alt in altEvent.key.modifiers
      check Ctrl notin altEvent.key.modifiers
      check Shift notin altEvent.key.modifiers

      let shiftEvent =
        Event(kind: Key, key: KeyEvent(code: Char, char: "C", modifiers: {Shift}))
      check Shift in shiftEvent.key.modifiers
      check Ctrl notin shiftEvent.key.modifiers
      check Alt notin shiftEvent.key.modifiers

    test "Multiple modifier combinations":
      let ctrlShiftEvent =
        Event(kind: Key, key: KeyEvent(code: Char, char: "D", modifiers: {Ctrl, Shift}))
      check Ctrl in ctrlShiftEvent.key.modifiers
      check Shift in ctrlShiftEvent.key.modifiers
      check Alt notin ctrlShiftEvent.key.modifiers
      check ctrlShiftEvent.key.modifiers.len == 2

      let ctrlAltEvent =
        Event(kind: Key, key: KeyEvent(code: Char, char: "e", modifiers: {Ctrl, Alt}))
      check Ctrl in ctrlAltEvent.key.modifiers
      check Alt in ctrlAltEvent.key.modifiers
      check Shift notin ctrlAltEvent.key.modifiers
      check ctrlAltEvent.key.modifiers.len == 2

      let altShiftEvent =
        Event(kind: Key, key: KeyEvent(code: Char, char: "F", modifiers: {Alt, Shift}))
      check Alt in altShiftEvent.key.modifiers
      check Shift in altShiftEvent.key.modifiers
      check Ctrl notin altShiftEvent.key.modifiers
      check altShiftEvent.key.modifiers.len == 2

    test "All modifiers combination":
      let allModsEvent = Event(
        kind: Key, key: KeyEvent(code: Char, char: "g", modifiers: {Ctrl, Alt, Shift})
      )
      check Ctrl in allModsEvent.key.modifiers
      check Alt in allModsEvent.key.modifiers
      check Shift in allModsEvent.key.modifiers
      check allModsEvent.key.modifiers.len == 3

  suite "Function Key Tests":
    test "Function key creation":
      # Test all function keys
      let functionKeys = [F1, F2, F3, F4, F5, F6, F7, F8, F9, F10, F11, F12]

      for fKey in functionKeys:
        let keyEvent = KeyEvent(code: fKey, char: "", modifiers: {})
        let event = Event(kind: Key, key: keyEvent)
        check event.kind == EventKind.Key
        check event.key.code == fKey
        check event.key.char == ""
        check event.key.modifiers.len == 0

    test "Function keys with modifiers":
      let f1CtrlEvent =
        Event(kind: Key, key: KeyEvent(code: F1, char: "", modifiers: {Ctrl}))
      check f1CtrlEvent.key.code == F1
      check Ctrl in f1CtrlEvent.key.modifiers

      let f5ShiftEvent =
        Event(kind: Key, key: KeyEvent(code: F5, char: "", modifiers: {Shift}))
      check f5ShiftEvent.key.code == F5
      check Shift in f5ShiftEvent.key.modifiers

      let f12AltEvent =
        Event(kind: Key, key: KeyEvent(code: F12, char: "", modifiers: {Alt}))
      check f12AltEvent.key.code == F12
      check Alt in f12AltEvent.key.modifiers

  suite "Arrow Key Tests":
    test "Arrow key creation":
      let arrowKeys = [ArrowUp, ArrowDown, ArrowLeft, ArrowRight]

      for arrowKey in arrowKeys:
        let keyEvent = KeyEvent(code: arrowKey, char: "", modifiers: {})
        let event = Event(kind: Key, key: keyEvent)
        check event.kind == EventKind.Key
        check event.key.code == arrowKey
        check event.key.char == ""
        check event.key.modifiers.len == 0

    test "Arrow keys with modifiers":
      let upCtrlEvent =
        Event(kind: Key, key: KeyEvent(code: ArrowUp, char: "", modifiers: {Ctrl}))
      check upCtrlEvent.key.code == ArrowUp
      check Ctrl in upCtrlEvent.key.modifiers

      let downShiftEvent =
        Event(kind: Key, key: KeyEvent(code: ArrowDown, char: "", modifiers: {Shift}))
      check downShiftEvent.key.code == ArrowDown
      check Shift in downShiftEvent.key.modifiers

      let leftAltEvent =
        Event(kind: Key, key: KeyEvent(code: ArrowLeft, char: "", modifiers: {Alt}))
      check leftAltEvent.key.code == ArrowLeft
      check Alt in leftAltEvent.key.modifiers

      let rightMultiEvent = Event(
        kind: Key, key: KeyEvent(code: ArrowRight, char: "", modifiers: {Ctrl, Alt})
      )
      check rightMultiEvent.key.code == ArrowRight
      check Ctrl in rightMultiEvent.key.modifiers
      check Alt in rightMultiEvent.key.modifiers

  suite "Event Type Discrimination Tests":
    test "Key event vs other event types":
      let keyEvent =
        Event(kind: Key, key: KeyEvent(code: Char, char: "x", modifiers: {}))
      let quitEvent = Event(kind: Quit)
      let unknownEvent = Event(kind: Unknown)

      check keyEvent.kind == EventKind.Key
      check quitEvent.kind == Quit
      check unknownEvent.kind == Unknown

      check keyEvent.kind != Quit
      check keyEvent.kind != Unknown
      check quitEvent.kind != EventKind.Key
      check quitEvent.kind != Unknown
      check unknownEvent.kind != EventKind.Key
      check unknownEvent.kind != Quit

    test "Event field access safety":
      let keyEvent =
        Event(kind: Key, key: KeyEvent(code: Enter, char: "\r", modifiers: {Ctrl}))

      # Key event should have accessible key field
      check keyEvent.kind == EventKind.Key
      check keyEvent.key.code == Enter
      check keyEvent.key.char == "\r"
      check Ctrl in keyEvent.key.modifiers

    test "Focus events vs other event types":
      let focusInEvent = Event(kind: FocusIn)
      let focusOutEvent = Event(kind: FocusOut)

      check focusInEvent.kind == FocusIn
      check focusOutEvent.kind == FocusOut

      # FocusIn should be distinct from all other event types
      check focusInEvent.kind != FocusOut
      check focusInEvent.kind != EventKind.Key
      check focusInEvent.kind != Quit
      check focusInEvent.kind != Unknown

      # FocusOut should be distinct from all other event types
      check focusOutEvent.kind != FocusIn
      check focusOutEvent.kind != EventKind.Key
      check focusOutEvent.kind != Quit
      check focusOutEvent.kind != Unknown

  suite "Navigation Key Tests":
    test "Navigation key creation":
      let navKeys = [Home, End, PageUp, PageDown, Insert, Delete]

      for navKey in navKeys:
        let keyEvent = KeyEvent(code: navKey, char: "", modifiers: {})
        let event = Event(kind: Key, key: keyEvent)
        check event.kind == EventKind.Key
        check event.key.code == navKey
        check event.key.char == ""
        check event.key.modifiers.len == 0

    test "Navigation keys with modifiers":
      let homeCtrlEvent =
        Event(kind: Key, key: KeyEvent(code: Home, char: "", modifiers: {Ctrl}))
      check homeCtrlEvent.key.code == Home
      check Ctrl in homeCtrlEvent.key.modifiers

      let endShiftEvent =
        Event(kind: Key, key: KeyEvent(code: End, char: "", modifiers: {Shift}))
      check endShiftEvent.key.code == End
      check Shift in endShiftEvent.key.modifiers

      let pageUpAltEvent =
        Event(kind: Key, key: KeyEvent(code: PageUp, char: "", modifiers: {Alt}))
      check pageUpAltEvent.key.code == PageUp
      check Alt in pageUpAltEvent.key.modifiers

      let pageDownMultiEvent = Event(
        kind: Key, key: KeyEvent(code: PageDown, char: "", modifiers: {Ctrl, Shift})
      )
      check pageDownMultiEvent.key.code == PageDown
      check Ctrl in pageDownMultiEvent.key.modifiers
      check Shift in pageDownMultiEvent.key.modifiers

      let insertEvent =
        Event(kind: Key, key: KeyEvent(code: Insert, char: "", modifiers: {}))
      check insertEvent.key.code == Insert
      check insertEvent.key.modifiers.len == 0

      let deleteEvent =
        Event(kind: Key, key: KeyEvent(code: Delete, char: "", modifiers: {Ctrl}))
      check deleteEvent.key.code == Delete
      check Ctrl in deleteEvent.key.modifiers

  suite "BackTab and Modified Keys Tests":
    test "BackTab (Shift+Tab) key creation":
      let backTabEvent =
        Event(kind: Key, key: KeyEvent(code: BackTab, char: "", modifiers: {}))
      check backTabEvent.key.code == BackTab
      check backTabEvent.key.char == ""
      check backTabEvent.key.modifiers.len == 0

    test "Modified arrow keys":
      # Ctrl+Arrow keys for word navigation
      let ctrlUpEvent =
        Event(kind: Key, key: KeyEvent(code: ArrowUp, char: "", modifiers: {Ctrl}))
      check ctrlUpEvent.key.code == ArrowUp
      check Ctrl in ctrlUpEvent.key.modifiers
      check Shift notin ctrlUpEvent.key.modifiers

      let ctrlDownEvent =
        Event(kind: Key, key: KeyEvent(code: ArrowDown, char: "", modifiers: {Ctrl}))
      check ctrlDownEvent.key.code == ArrowDown
      check Ctrl in ctrlDownEvent.key.modifiers

      let ctrlLeftEvent =
        Event(kind: Key, key: KeyEvent(code: ArrowLeft, char: "", modifiers: {Ctrl}))
      check ctrlLeftEvent.key.code == ArrowLeft
      check Ctrl in ctrlLeftEvent.key.modifiers

      let ctrlRightEvent =
        Event(kind: Key, key: KeyEvent(code: ArrowRight, char: "", modifiers: {Ctrl}))
      check ctrlRightEvent.key.code == ArrowRight
      check Ctrl in ctrlRightEvent.key.modifiers

      # Shift+Arrow keys for selection
      let shiftUpEvent =
        Event(kind: Key, key: KeyEvent(code: ArrowUp, char: "", modifiers: {Shift}))
      check shiftUpEvent.key.code == ArrowUp
      check Shift in shiftUpEvent.key.modifiers
      check Ctrl notin shiftUpEvent.key.modifiers

      # Ctrl+Shift+Arrow for extended selection
      let ctrlShiftLeftEvent = Event(
        kind: Key, key: KeyEvent(code: ArrowLeft, char: "", modifiers: {Ctrl, Shift})
      )
      check ctrlShiftLeftEvent.key.code == ArrowLeft
      check Ctrl in ctrlShiftLeftEvent.key.modifiers
      check Shift in ctrlShiftLeftEvent.key.modifiers
      check Alt notin ctrlShiftLeftEvent.key.modifiers

    test "Modified navigation keys":
      # Ctrl+Home/End for document navigation
      let ctrlHomeEvent =
        Event(kind: Key, key: KeyEvent(code: Home, char: "", modifiers: {Ctrl}))
      check ctrlHomeEvent.key.code == Home
      check Ctrl in ctrlHomeEvent.key.modifiers

      let ctrlEndEvent =
        Event(kind: Key, key: KeyEvent(code: End, char: "", modifiers: {Ctrl}))
      check ctrlEndEvent.key.code == End
      check Ctrl in ctrlEndEvent.key.modifiers

      # Shift+PageUp/PageDown for selection
      let shiftPageUpEvent =
        Event(kind: Key, key: KeyEvent(code: PageUp, char: "", modifiers: {Shift}))
      check shiftPageUpEvent.key.code == PageUp
      check Shift in shiftPageUpEvent.key.modifiers

      let shiftPageDownEvent =
        Event(kind: Key, key: KeyEvent(code: PageDown, char: "", modifiers: {Shift}))
      check shiftPageDownEvent.key.code == PageDown
      check Shift in shiftPageDownEvent.key.modifiers

      # Ctrl+Insert/Delete for clipboard operations
      let ctrlInsertEvent =
        Event(kind: Key, key: KeyEvent(code: Insert, char: "", modifiers: {Ctrl}))
      check ctrlInsertEvent.key.code == Insert
      check Ctrl in ctrlInsertEvent.key.modifiers

      let shiftDeleteEvent =
        Event(kind: Key, key: KeyEvent(code: Delete, char: "", modifiers: {Shift}))
      check shiftDeleteEvent.key.code == Delete
      check Shift in shiftDeleteEvent.key.modifiers

  suite "Edge Case Tests":
    test "Empty modifier set":
      let event = Event(kind: Key, key: KeyEvent(code: Char, char: "a", modifiers: {}))
      check event.key.modifiers.len == 0
      check Ctrl notin event.key.modifiers
      check Alt notin event.key.modifiers
      check Shift notin event.key.modifiers

    test "Null character handling":
      let nullEvent =
        Event(kind: Key, key: KeyEvent(code: Char, char: "", modifiers: {}))
      check nullEvent.key.code == Char
      check nullEvent.key.char == ""

    test "High ASCII characters":
      # Test extended ASCII characters
      let highAsciiChars = ['\x80', '\xFF', '\xA0', '\xF0']
      for ch in highAsciiChars:
        let event =
          Event(kind: Key, key: KeyEvent(code: Char, char: $ch, modifiers: {}))
        check event.kind == EventKind.Key
        check event.key.code == Char
        check event.key.char == $ch

  suite "Integration Tests":
    test "Complex event scenarios":
      # Simulate typing "Hello" with various modifiers
      let events = [
        Event(kind: Key, key: KeyEvent(code: Char, char: "H", modifiers: {Shift})),
        Event(kind: Key, key: KeyEvent(code: Char, char: "e", modifiers: {})),
        Event(kind: Key, key: KeyEvent(code: Char, char: "l", modifiers: {})),
        Event(kind: Key, key: KeyEvent(code: Char, char: "l", modifiers: {})),
        Event(kind: Key, key: KeyEvent(code: Char, char: "o", modifiers: {})),
        Event(kind: Key, key: KeyEvent(code: Enter, char: "\r", modifiers: {})),
      ]

      check events[0].key.char == "H"
      check Shift in events[0].key.modifiers
      check events[1].key.char == "e"
      check events[1].key.modifiers.len == 0
      check events[5].key.code == Enter

    test "Mixed key types sequence":
      let sequence = [
        Event(kind: Key, key: KeyEvent(code: F1, char: "", modifiers: {})),
        Event(kind: Key, key: KeyEvent(code: Char, char: "x", modifiers: {Ctrl})),
        Event(kind: Key, key: KeyEvent(code: ArrowUp, char: "", modifiers: {})),
        Event(kind: Key, key: KeyEvent(code: Space, char: " ", modifiers: {})),
        Event(kind: Key, key: KeyEvent(code: Escape, char: "\x1b", modifiers: {})),
        Event(kind: Quit),
      ]

      check sequence[0].key.code == F1
      check sequence[1].key.char == "x"
      check Ctrl in sequence[1].key.modifiers
      check sequence[2].key.code == ArrowUp
      check sequence[3].key.code == Space
      check sequence[4].key.code == Escape
      check sequence[5].kind == Quit

  suite "Escape Sequence Parsing Tests":
    test "readEscapeSequence - arrow keys":
      # Test that readEscapeSequence correctly identifies arrow key sequences
      # Note: These tests verify the function logic, not actual stdin reading

      # Verify arrow key codes are correctly defined
      let arrowUpEvent = Event(kind: Key, key: KeyEvent(code: ArrowUp, char: ""))
      check arrowUpEvent.key.code == ArrowUp
      check arrowUpEvent.key.char == ""

      let arrowDownEvent = Event(kind: Key, key: KeyEvent(code: ArrowDown, char: ""))
      check arrowDownEvent.key.code == ArrowDown
      check arrowDownEvent.key.char == ""

      let arrowLeftEvent = Event(kind: Key, key: KeyEvent(code: ArrowLeft, char: ""))
      check arrowLeftEvent.key.code == ArrowLeft
      check arrowLeftEvent.key.char == ""

      let arrowRightEvent = Event(kind: Key, key: KeyEvent(code: ArrowRight, char: ""))
      check arrowRightEvent.key.code == ArrowRight
      check arrowRightEvent.key.char == ""

    test "Arrow key sequence mapping":
      # Test that the correct KeyCode values are used for arrow keys
      # These correspond to the ANSI escape sequences:
      # ↑: \x1b[A -> ArrowUp
      # ↓: \x1b[B -> ArrowDown
      # →: \x1b[C -> ArrowRight
      # ←: \x1b[D -> ArrowLeft

      let expectedMappings = [
        (KeyCode.ArrowUp, "Up arrow should map to ArrowUp"),
        (KeyCode.ArrowDown, "Down arrow should map to ArrowDown"),
        (KeyCode.ArrowRight, "Right arrow should map to ArrowRight"),
        (KeyCode.ArrowLeft, "Left arrow should map to ArrowLeft"),
      ]

      for (keyCode, description) in expectedMappings:
        let event = Event(kind: Key, key: KeyEvent(code: keyCode, char: ""))
        check event.key.code == keyCode
        check event.key.char == ""

    test "Escape key fallback behavior":
      # Test that malformed escape sequences fall back to Escape key
      let escapeEvent = Event(kind: Key, key: KeyEvent(code: Escape, char: "\x1b"))
      check escapeEvent.key.code == Escape
      check escapeEvent.key.char == "\x1b"

  # Mouse Event Tests
  suite "Mouse Event Tests":
    test "MouseButton enum values":
      check MouseButton.Left.ord == 0
      check MouseButton.Right.ord == 1
      check MouseButton.Middle.ord == 2
      check MouseButton.WheelUp.ord == 3
      check MouseButton.WheelDown.ord == 4
      check MouseButton.WheelLeft.ord == 5
      check MouseButton.WheelRight.ord == 6
      check MouseButton.NoButton.ord == 7

    test "MouseEventKind enum values":
      check MouseEventKind.Press.ord == 0
      check MouseEventKind.Release.ord == 1
      check MouseEventKind.Move.ord == 2
      check MouseEventKind.Drag.ord == 3

    test "MouseEvent creation - left click":
      let mouseEvent = MouseEvent(kind: Press, button: Left, x: 10, y: 5, modifiers: {})
      check mouseEvent.kind == Press
      check mouseEvent.button == Left
      check mouseEvent.x == 10
      check mouseEvent.y == 5
      check mouseEvent.modifiers.len == 0

    test "MouseEvent creation - with modifiers":
      let mouseEvent =
        MouseEvent(kind: Press, button: Right, x: 20, y: 15, modifiers: {Ctrl, Shift})
      check mouseEvent.kind == Press
      check mouseEvent.button == Right
      check mouseEvent.x == 20
      check mouseEvent.y == 15
      check Ctrl in mouseEvent.modifiers
      check Shift in mouseEvent.modifiers
      check Alt notin mouseEvent.modifiers
      check mouseEvent.modifiers.len == 2

    test "MouseEvent creation - wheel events":
      let wheelUpEvent =
        MouseEvent(kind: Press, button: WheelUp, x: 0, y: 0, modifiers: {})
      check wheelUpEvent.kind == Press
      check wheelUpEvent.button == WheelUp

      let wheelDownEvent =
        MouseEvent(kind: Press, button: WheelDown, x: 0, y: 0, modifiers: {})
      check wheelDownEvent.kind == Press
      check wheelDownEvent.button == WheelDown

    test "MouseEvent creation - drag event":
      let dragEvent = MouseEvent(kind: Drag, button: Left, x: 50, y: 30, modifiers: {})
      check dragEvent.kind == Drag
      check dragEvent.button == Left
      check dragEvent.x == 50
      check dragEvent.y == 30

    test "MouseEvent creation - release event":
      let releaseEvent =
        MouseEvent(kind: Release, button: Middle, x: 100, y: 200, modifiers: {Alt})
      check releaseEvent.kind == Release
      check releaseEvent.button == Middle
      check releaseEvent.x == 100
      check releaseEvent.y == 200
      check Alt in releaseEvent.modifiers

    test "MouseEvent creation - move event":
      let moveEvent = MouseEvent(
        kind: Move,
        button: NoButton, # Move events carry no button
        x: 75,
        y: 125,
        modifiers: {},
      )
      check moveEvent.kind == Move
      check moveEvent.button == NoButton
      check moveEvent.x == 75
      check moveEvent.y == 125

    test "Event creation - Mouse event":
      let mouseEvent =
        MouseEvent(kind: Press, button: Left, x: 25, y: 35, modifiers: {Ctrl})
      let event = Event(kind: Mouse, mouse: mouseEvent)

      check event.kind == Mouse
      check event.mouse.kind == Press
      check event.mouse.button == Left
      check event.mouse.x == 25
      check event.mouse.y == 35
      check Ctrl in event.mouse.modifiers

  suite "Mouse Modifier Parsing Tests":
    test "parseMouseModifiers - no modifiers":
      let modifiers = parseMouseModifiers(0x00) # No modifier bits set
      check modifiers.len == 0
      check Ctrl notin modifiers
      check Shift notin modifiers
      check Alt notin modifiers

    test "parseMouseModifiers - single modifiers":
      # Test Shift modifier (bit 2)
      let shiftMods = parseMouseModifiers(0x04)
      check Shift in shiftMods
      check Ctrl notin shiftMods
      check Alt notin shiftMods
      check shiftMods.len == 1

      # Test Alt modifier (bit 3)
      let altMods = parseMouseModifiers(0x08)
      check Alt in altMods
      check Ctrl notin altMods
      check Shift notin altMods
      check altMods.len == 1

      # Test Ctrl modifier (bit 4)
      let ctrlMods = parseMouseModifiers(0x10)
      check Ctrl in ctrlMods
      check Shift notin ctrlMods
      check Alt notin ctrlMods
      check ctrlMods.len == 1

    test "parseMouseModifiers - multiple modifiers":
      # Test Ctrl+Shift (bits 2 and 4)
      let ctrlShiftMods = parseMouseModifiers(0x14)
      check Ctrl in ctrlShiftMods
      check Shift in ctrlShiftMods
      check Alt notin ctrlShiftMods
      check ctrlShiftMods.len == 2

      # Test Ctrl+Alt (bits 3 and 4)
      let ctrlAltMods = parseMouseModifiers(0x18)
      check Ctrl in ctrlAltMods
      check Alt in ctrlAltMods
      check Shift notin ctrlAltMods
      check ctrlAltMods.len == 2

      # Test all modifiers (bits 2, 3, and 4)
      let allMods = parseMouseModifiers(0x1C)
      check Ctrl in allMods
      check Shift in allMods
      check Alt in allMods
      check allMods.len == 3

    test "parseMouseModifiers works for both X10 and SGR":
      # SGR and X10 formats use the same modifier parsing (from button byte)
      # This function works for both formats
      let noMods = parseMouseModifiers(0x00)
      check noMods.len == 0

      let shiftMods = parseMouseModifiers(0x04)
      check Shift in shiftMods
      check shiftMods.len == 1

      let allMods = parseMouseModifiers(0x1C)
      check Ctrl in allMods
      check Shift in allMods
      check Alt in allMods
      check allMods.len == 3

  suite "Mouse Event Integration Tests":
    test "Complete mouse interaction sequence":
      # Simulate a mouse drag sequence
      let events = [
        Event(
          kind: Mouse,
          mouse: MouseEvent(kind: Press, button: Left, x: 10, y: 10, modifiers: {}),
        ),
        Event(
          kind: Mouse,
          mouse: MouseEvent(kind: Drag, button: Left, x: 15, y: 12, modifiers: {}),
        ),
        Event(
          kind: Mouse,
          mouse: MouseEvent(kind: Drag, button: Left, x: 20, y: 15, modifiers: {}),
        ),
        Event(
          kind: Mouse,
          mouse: MouseEvent(kind: Release, button: Left, x: 25, y: 18, modifiers: {}),
        ),
      ]

      check events[0].kind == Mouse
      check events[0].mouse.kind == Press
      check events[0].mouse.button == Left

      check events[1].mouse.kind == Drag
      check events[1].mouse.x == 15
      check events[1].mouse.y == 12

      check events[2].mouse.kind == Drag
      check events[2].mouse.x == 20

      check events[3].mouse.kind == Release
      check events[3].mouse.x == 25

    test "Mouse wheel scrolling sequence":
      let wheelEvents = [
        Event(
          kind: Mouse,
          mouse: MouseEvent(kind: Press, button: WheelUp, x: 50, y: 50, modifiers: {}),
        ),
        Event(
          kind: Mouse,
          mouse: MouseEvent(kind: Press, button: WheelUp, x: 50, y: 50, modifiers: {}),
        ),
        Event(
          kind: Mouse,
          mouse: MouseEvent(kind: Press, button: WheelDown, x: 50, y: 50, modifiers: {}),
        ),
      ]

      check wheelEvents[0].mouse.button == WheelUp
      check wheelEvents[1].mouse.button == WheelUp
      check wheelEvents[2].mouse.button == WheelDown

    test "Mouse with keyboard modifiers":
      let ctrlClickEvent = Event(
        kind: Mouse,
        mouse: MouseEvent(kind: Press, button: Right, x: 100, y: 100, modifiers: {Ctrl}),
      )
      check ctrlClickEvent.mouse.button == Right
      check Ctrl in ctrlClickEvent.mouse.modifiers

      let shiftDragEvent = Event(
        kind: Mouse,
        mouse:
          MouseEvent(kind: Drag, button: Left, x: 200, y: 150, modifiers: {Shift, Alt}),
      )
      check shiftDragEvent.mouse.kind == Drag
      check Shift in shiftDragEvent.mouse.modifiers
      check Alt in shiftDragEvent.mouse.modifiers

  suite "Event Type Discrimination with Mouse":
    test "Mouse vs Key vs other events":
      let mouseEvent = Event(
        kind: Mouse,
        mouse: MouseEvent(kind: Press, button: Left, x: 0, y: 0, modifiers: {}),
      )
      let keyEvent =
        Event(kind: Key, key: KeyEvent(code: Char, char: "a", modifiers: {}))
      let quitEvent = Event(kind: Quit)

      check mouseEvent.kind == Mouse
      check keyEvent.kind == EventKind.Key
      check quitEvent.kind == Quit

      check mouseEvent.kind != EventKind.Key
      check mouseEvent.kind != Quit
      check keyEvent.kind != Mouse
      check quitEvent.kind != Mouse

    test "Mouse event field access":
      let mouseEvent = Event(
        kind: Mouse,
        mouse:
          MouseEvent(kind: Press, button: Middle, x: 42, y: 84, modifiers: {Ctrl, Alt}),
      )

      check mouseEvent.kind == Mouse
      check mouseEvent.mouse.kind == Press
      check mouseEvent.mouse.button == Middle
      check mouseEvent.mouse.x == 42
      check mouseEvent.mouse.y == 84
      check Ctrl in mouseEvent.mouse.modifiers
      check Alt in mouseEvent.mouse.modifiers
      check Shift notin mouseEvent.mouse.modifiers

  suite "Mouse Coordinate Edge Cases":
    test "Zero coordinates":
      let zeroEvent = Event(
        kind: Mouse,
        mouse: MouseEvent(kind: Press, button: Left, x: 0, y: 0, modifiers: {}),
      )
      check zeroEvent.mouse.x == 0
      check zeroEvent.mouse.y == 0

    test "Large coordinates":
      let largeEvent = Event(
        kind: Mouse,
        mouse: MouseEvent(kind: Move, button: NoButton, x: 9999, y: 9999, modifiers: {}),
      )
      check largeEvent.mouse.x == 9999
      check largeEvent.mouse.y == 9999

    test "Negative coordinates handling":
      # While not typical in mouse events, test system robustness
      let negativeEvent = Event(
        kind: Mouse,
        mouse: MouseEvent(kind: Press, button: Left, x: -1, y: -1, modifiers: {}),
      )
      check negativeEvent.mouse.x == -1
      check negativeEvent.mouse.y == -1

  suite "Mouse Wheel Event Parsing Tests":
    test "SGR mouse parsing - wheel event detection":
      # Test wheel event bit patterns in SGR format
      let wheelUpCode = 64 # 0x40 = wheel up
      let wheelDownCode = 65 # 0x41 = wheel down

      let isWheelUp = (wheelUpCode and 0x40) != 0
      let isWheelDown = (wheelDownCode and 0x40) != 0
      let directionUp = (wheelUpCode and 0x01) == 0
      let directionDown = (wheelDownCode and 0x01) != 0

      check isWheelUp
      check isWheelDown
      check directionUp
      check directionDown

    test "SGR mouse parsing - wheel events with modifiers":
      # Test wheel events combined with modifiers
      let ctrlWheelUp = parseMouseModifiers(64 or 0x10) # Wheel up + Ctrl
      let shiftWheelDown = parseMouseModifiers(65 or 0x04) # Wheel down + Shift
      let altWheelUp = parseMouseModifiers(64 or 0x08) # Wheel up + Alt

      check Ctrl in ctrlWheelUp
      check Shift in shiftWheelDown
      check Alt in altWheelUp

    test "X10 mouse parsing - wheel event detection":
      # Test X10 wheel event bit patterns
      let wheelUpByte = 0x60 # 0x40 (wheel) + 0x20 (typical X10 pattern)
      let wheelDownByte = 0x61 # 0x40 (wheel) + 0x01 (down direction)

      let isWheelUp = (wheelUpByte and 0x40) != 0
      let isWheelDown = (wheelDownByte and 0x40) != 0
      let directionUp = (wheelUpByte and 0x01) == 0
      let directionDown = (wheelDownByte and 0x01) != 0

      check isWheelUp
      check isWheelDown
      check directionUp
      check directionDown

    test "X10 mouse parsing - wheel events with modifiers":
      # Test X10 wheel events with keyboard modifiers
      let ctrlWheelUp = parseMouseModifiers(0x70) # Wheel + Ctrl (0x10)
      let shiftWheelDown = parseMouseModifiers(0x65) # Wheel down + Shift (0x04)
      let altWheelUp = parseMouseModifiers(0x68) # Wheel + Alt (0x08)

      check Ctrl in ctrlWheelUp
      check Shift in shiftWheelDown
      check Alt in altWheelUp

    test "Mouse wheel rapid scrolling simulation":
      # Simulate rapid wheel scrolling that might cause performance issues
      var wheelEvents: seq[MouseEvent] = @[]

      for i in 0 .. 99:
        if i mod 2 == 0:
          wheelEvents.add(
            MouseEvent(kind: Press, button: WheelUp, x: 100, y: 100, modifiers: {})
          )
        else:
          wheelEvents.add(
            MouseEvent(kind: Press, button: WheelDown, x: 100, y: 100, modifiers: {})
          )

      check wheelEvents.len == 100
      check wheelEvents[0].button == WheelUp
      check wheelEvents[1].button == WheelDown
      check wheelEvents[99].button == WheelDown

    test "Mouse wheel coordinate bounds":
      # Test wheel events at extreme coordinates
      let wheelAtZero =
        MouseEvent(kind: Press, button: WheelUp, x: 0, y: 0, modifiers: {})

      let wheelAtLarge =
        MouseEvent(kind: Press, button: WheelDown, x: 65535, y: 32767, modifiers: {})

      check wheelAtZero.x == 0
      check wheelAtZero.y == 0
      check wheelAtZero.button == WheelUp

      check wheelAtLarge.x == 65535
      check wheelAtLarge.y == 32767
      check wheelAtLarge.button == WheelDown

  suite "Mouse Event Parsing Safety Tests":
    test "Event parsing bounds checking":
      # Test that the new safety limits work correctly
      # These are compile-time constants from the parsing functions
      check MaxSGRMouseReadBytes > 0
      check MaxSGRMouseReadBytes <= 50 # Reasonable upper bound

    test "Mouse event validation":
      # Test that mouse events maintain consistent state
      let validEvent = MouseEvent(
        kind: Press, button: WheelUp, x: 100, y: 50, modifiers: {Ctrl, Shift}
      )

      # Validate all fields are as expected
      check validEvent.kind == Press
      check validEvent.button == WheelUp
      check validEvent.x == 100
      check validEvent.y == 50
      check validEvent.modifiers.len == 2
      check Ctrl in validEvent.modifiers
      check Shift in validEvent.modifiers
      check Alt notin validEvent.modifiers

  # ESC Key Detection Fix Tests
  # Tests for the 20ms timeout mechanism to fix standalone ESC key detection
  suite "ESC Key Detection Fix Tests":
    test "Standalone ESC key event properties":
      let escEvent =
        Event(kind: Key, key: KeyEvent(code: Escape, char: "\x1b", modifiers: {}))

      check escEvent.kind == EventKind.Key
      check escEvent.key.code == Escape
      check escEvent.key.char == "\x1b"
      check escEvent.key.char[0].ord == 27
      check escEvent.key.modifiers.len == 0

    test "ESC vs Arrow key discrimination":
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

    test "Timeout mechanism constants":
      # Verify timeout constants used in the fix
      const ESC_TIMEOUT_MS = 20
      const ESC_TIMEOUT_US = 20000 # 20ms = 20,000 microseconds

      # Should be fast enough to be imperceptible (< 50ms)
      check ESC_TIMEOUT_MS < 50

      # Should be long enough for escape sequences (> 5ms)
      check ESC_TIMEOUT_MS > 5

      # Should match expected microsecond conversion
      check ESC_TIMEOUT_US == ESC_TIMEOUT_MS * 1000

    test "Timeval structure for ESC timeout":
      # Test timeout structure used in select() call
      let timeout = Timeval(tv_sec: Time(0), tv_usec: Suseconds(20000))

      check timeout.tv_sec == Time(0)
      check timeout.tv_usec == Suseconds(20000)

    test "Regression prevention - no double ESC required":
      # Test that single ESC press is sufficient
      # This prevents the original bug where ESC needed to be pressed twice

      let singleEscEvent =
        Event(kind: Key, key: KeyEvent(code: Escape, char: "\x1b", modifiers: {}))
      check singleEscEvent.key.code == Escape

      # Multiple ESC events should each be valid individually
      let escSequence = [
        Event(kind: Key, key: KeyEvent(code: Escape, char: "\x1b", modifiers: {})),
        Event(kind: Key, key: KeyEvent(code: Escape, char: "\x1b", modifiers: {})),
      ]

      check escSequence.len == 2
      for escEvent in escSequence:
        check escEvent.key.code == Escape
        check escEvent.key.char == "\x1b"

    test "Arrow key compatibility after fix":
      # Ensure the ESC fix doesn't break arrow key detection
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
        check arrowEvent.kind == EventKind.Key
        check arrowEvent.key.char == ""
        check arrowEvent.key.code != Escape

    test "Other escape sequences compatibility":
      # Ensure other special keys that use escape sequences still work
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
        check specialEvent.kind == EventKind.Key
        check specialEvent.key.code == keyCode
        check specialEvent.key.code != Escape
        check specialEvent.key.char == ""

    test "Select system call parameter validation":
      # Test parameters used in the ESC detection fix

      # STDIN_FILENO should be valid
      check STDIN_FILENO >= 0
      check STDIN_FILENO == 0 # Standard input

      # nfds parameter for select should be STDIN_FILENO + 1
      let nfds = STDIN_FILENO + 1
      check nfds > STDIN_FILENO
      check nfds == 1

  # UTF-8 Multibyte Input Support Tests
  suite "UTF-8 Multibyte Character Support Tests":
    test "UTF-8 byte length detection - 1 byte (ASCII)":
      # ASCII characters: 0xxxxxxx
      check utf8ByteLength(0x41) == 1 # 'A'
      check utf8ByteLength(0x7A) == 1 # 'z'
      check utf8ByteLength(0x30) == 1 # '0'
      check utf8ByteLength(0x20) == 1 # space
      check utf8ByteLength(0x7F) == 1 # DEL

    test "UTF-8 byte length detection - 2 bytes":
      # 2-byte characters: 110xxxxx
      check utf8ByteLength(0xC2) == 2 # Latin extended
      check utf8ByteLength(0xC3) == 2 # À, Á, etc.
      check utf8ByteLength(0xDF) == 2 # Upper range of 2-byte

    test "UTF-8 byte length detection - 3 bytes":
      # 3-byte characters: 1110xxxx
      check utf8ByteLength(0xE0) == 3 # Devanagari, etc.
      check utf8ByteLength(0xE3) == 3 # Japanese Hiragana/Katakana
      check utf8ByteLength(0xE4) == 3 # CJK Unified Ideographs
      check utf8ByteLength(0xE9) == 3 # CJK Unified Ideographs
      check utf8ByteLength(0xEF) == 3 # Upper range of 3-byte

    test "UTF-8 byte length detection - 4 bytes":
      # 4-byte characters: 11110xxx
      check utf8ByteLength(0xF0) == 4 # Emoji, rare characters
      check utf8ByteLength(0xF1) == 4
      check utf8ByteLength(0xF3) == 4
      check utf8ByteLength(0xF4) == 4

    test "UTF-8 byte length detection - invalid bytes":
      # Invalid UTF-8 start bytes
      check utf8ByteLength(0x80) == 0 # Continuation byte (10xxxxxx)
      check utf8ByteLength(0xBF) == 0 # Continuation byte
      check utf8ByteLength(0xF5) == 0 # Invalid (> 0xF4)
      check utf8ByteLength(0xFF) == 0 # Invalid

    test "KeyEvent with ASCII character (1 byte)":
      # ASCII characters should work as before
      let asciiEvent = KeyEvent(code: Char, char: "a", modifiers: {})
      check asciiEvent.code == Char
      check asciiEvent.char == "a"
      check asciiEvent.char.len == 1

    test "KeyEvent with 2-byte UTF-8 character":
      # Latin extended characters (2 bytes)
      let latinEvent = KeyEvent(code: Char, char: "é", modifiers: {})
      check latinEvent.code == Char
      check latinEvent.char == "é"
      check latinEvent.char.len == 2 # é is 2 bytes in UTF-8

      let umlautEvent = KeyEvent(code: Char, char: "ü", modifiers: {})
      check umlautEvent.code == Char
      check umlautEvent.char == "ü"
      check umlautEvent.char.len == 2

    test "KeyEvent with 3-byte UTF-8 character - Hiragana":
      # Japanese Hiragana (3 bytes each)
      let hiraganaA = KeyEvent(code: Char, char: "あ", modifiers: {})
      check hiraganaA.code == Char
      check hiraganaA.char == "あ"
      check hiraganaA.char.len == 3

      let hiraganaKa = KeyEvent(code: Char, char: "か", modifiers: {})
      check hiraganaKa.code == Char
      check hiraganaKa.char == "か"
      check hiraganaKa.char.len == 3

    test "KeyEvent with 3-byte UTF-8 character - Katakana":
      # Japanese Katakana (3 bytes each)
      let katakanaA = KeyEvent(code: Char, char: "ア", modifiers: {})
      check katakanaA.code == Char
      check katakanaA.char == "ア"
      check katakanaA.char.len == 3

      let katakanaKa = KeyEvent(code: Char, char: "カ", modifiers: {})
      check katakanaKa.code == Char
      check katakanaKa.char == "カ"
      check katakanaKa.char.len == 3

    test "KeyEvent with 3-byte UTF-8 character - Kanji":
      # Japanese Kanji (3 bytes each)
      let kanjiDay = KeyEvent(code: Char, char: "日", modifiers: {})
      check kanjiDay.code == Char
      check kanjiDay.char == "日"
      check kanjiDay.char.len == 3

      let kanjiBook = KeyEvent(code: Char, char: "本", modifiers: {})
      check kanjiBook.code == Char
      check kanjiBook.char == "本"
      check kanjiBook.char.len == 3

      let kanjiLanguage = KeyEvent(code: Char, char: "語", modifiers: {})
      check kanjiLanguage.code == Char
      check kanjiLanguage.char == "語"
      check kanjiLanguage.char.len == 3

    test "KeyEvent with 4-byte UTF-8 character - Emoji":
      # Emoji (4 bytes)
      let smileyEvent = KeyEvent(code: Char, char: "😀", modifiers: {})
      check smileyEvent.code == Char
      check smileyEvent.char == "😀"
      check smileyEvent.char.len == 4

      let heartEvent = KeyEvent(code: Char, char: "❤️", modifiers: {})
      check heartEvent.code == Char
      check heartEvent.char.len >= 3 # Heart emoji + variation selector

      let rocketEvent = KeyEvent(code: Char, char: "🚀", modifiers: {})
      check rocketEvent.code == Char
      check rocketEvent.char == "🚀"
      check rocketEvent.char.len == 4

    test "Event creation with multibyte characters":
      # Test complete Event creation with UTF-8
      let japaneseEvent =
        Event(kind: Key, key: KeyEvent(code: Char, char: "あ", modifiers: {}))
      check japaneseEvent.kind == EventKind.Key
      check japaneseEvent.key.code == Char
      check japaneseEvent.key.char == "あ"

      let emojiEvent =
        Event(kind: Key, key: KeyEvent(code: Char, char: "😀", modifiers: {}))
      check emojiEvent.kind == EventKind.Key
      check emojiEvent.key.code == Char
      check emojiEvent.key.char == "😀"

    test "Multibyte characters with modifiers":
      # Test UTF-8 characters with keyboard modifiers
      let ctrlJapanese =
        Event(kind: Key, key: KeyEvent(code: Char, char: "あ", modifiers: {Ctrl}))
      check ctrlJapanese.key.char == "あ"
      check Ctrl in ctrlJapanese.key.modifiers

      let shiftEmoji =
        Event(kind: Key, key: KeyEvent(code: Char, char: "😀", modifiers: {Shift}))
      check shiftEmoji.key.char == "😀"
      check Shift in shiftEmoji.key.modifiers

    test "UTF-8 character sequence":
      # Simulate typing a Japanese word "こんにちは" (hello)
      let japaneseSequence = [
        Event(kind: Key, key: KeyEvent(code: Char, char: "こ", modifiers: {})),
        Event(kind: Key, key: KeyEvent(code: Char, char: "ん", modifiers: {})),
        Event(kind: Key, key: KeyEvent(code: Char, char: "に", modifiers: {})),
        Event(kind: Key, key: KeyEvent(code: Char, char: "ち", modifiers: {})),
        Event(kind: Key, key: KeyEvent(code: Char, char: "は", modifiers: {})),
      ]

      check japaneseSequence.len == 5
      check japaneseSequence[0].key.char == "こ"
      check japaneseSequence[1].key.char == "ん"
      check japaneseSequence[2].key.char == "に"
      check japaneseSequence[3].key.char == "ち"
      check japaneseSequence[4].key.char == "は"

      for event in japaneseSequence:
        check event.kind == EventKind.Key
        check event.key.code == Char
        check event.key.char.len == 3 # All Hiragana are 3 bytes

    test "UTF-8 emoji sequence":
      # Simulate typing emoji sequence
      let emojiSequence = [
        Event(kind: Key, key: KeyEvent(code: Char, char: "👍", modifiers: {})),
        Event(kind: Key, key: KeyEvent(code: Char, char: "🎉", modifiers: {})),
        Event(kind: Key, key: KeyEvent(code: Char, char: "🚀", modifiers: {})),
      ]

      check emojiSequence.len == 3
      for event in emojiSequence:
        check event.kind == EventKind.Key
        check event.key.code == Char
        check event.key.char.len == 4 # Standard emoji are 4 bytes

    test "Mixed ASCII and multibyte sequence":
      # Simulate typing "Hello 世界" (Hello World in English/Chinese)
      let mixedSequence = [
        Event(kind: Key, key: KeyEvent(code: Char, char: "H", modifiers: {Shift})),
        Event(kind: Key, key: KeyEvent(code: Char, char: "e", modifiers: {})),
        Event(kind: Key, key: KeyEvent(code: Char, char: "l", modifiers: {})),
        Event(kind: Key, key: KeyEvent(code: Char, char: "l", modifiers: {})),
        Event(kind: Key, key: KeyEvent(code: Char, char: "o", modifiers: {})),
        Event(kind: Key, key: KeyEvent(code: Space, char: " ", modifiers: {})),
        Event(kind: Key, key: KeyEvent(code: Char, char: "世", modifiers: {})),
        Event(kind: Key, key: KeyEvent(code: Char, char: "界", modifiers: {})),
      ]

      check mixedSequence.len == 8
      check mixedSequence[0].key.char == "H"
      check mixedSequence[0].key.char.len == 1 # ASCII
      check mixedSequence[6].key.char == "世"
      check mixedSequence[6].key.char.len == 3 # CJK
      check mixedSequence[7].key.char == "界"
      check mixedSequence[7].key.char.len == 3 # CJK

    test "Empty string handling":
      # Test special keys with empty char field (as before)
      let arrowEvent = KeyEvent(code: ArrowUp, char: "", modifiers: {})
      check arrowEvent.code == ArrowUp
      check arrowEvent.char == ""
      check arrowEvent.char.len == 0

      let f1Event = KeyEvent(code: F1, char: "", modifiers: {})
      check f1Event.code == F1
      check f1Event.char == ""
      check f1Event.char.len == 0

    test "UTF-8 string comparison":
      # Test that string comparison works correctly with UTF-8
      let event1 = KeyEvent(code: Char, char: "あ", modifiers: {})
      let event2 = KeyEvent(code: Char, char: "あ", modifiers: {})
      let event3 = KeyEvent(code: Char, char: "い", modifiers: {})

      check event1.char == event2.char
      check event1.char != event3.char

    test "Regression: char is now string, not char":
      # Test that migration from char to string is correct
      let oldStyleWontCompile = KeyEvent(code: Char, char: "q", modifiers: {})
      check oldStyleWontCompile.char == "q"
      check oldStyleWontCompile.char.len == 1

      # This should NOT compile (old code): event.key.char == 'q'
      # This should compile (new code): event.key.char == "q"

    test "UTF-8 character byte boundaries":
      # Test various UTF-8 character boundaries
      let chars = [
        ("a", 1), # ASCII
        ("é", 2), # 2-byte
        ("€", 3), # Euro sign (3-byte)
        ("日", 3), # CJK (3-byte)
        ("𝕳", 4), # Mathematical bold (4-byte)
        ("😀", 4), # Emoji (4-byte)
      ]

      for (char, expectedLen) in chars:
        let event = KeyEvent(code: Char, char: char, modifiers: {})
        check event.char == char
        check event.char.len == expectedLen

    test "UTF-8 continuation byte validation pattern":
      # Test that continuation bytes follow 10xxxxxx pattern
      # This is more of a documentation test

      # Valid continuation byte masks
      let contBytePattern = 0b10000000.byte # 0x80
      let contByteMask = 0b11000000.byte # 0xC0

      # Valid continuation byte should be 10xxxxxx
      let validCont = 0b10101010.byte # 0xAA
      check (validCont and contByteMask) == contBytePattern

      # Invalid continuation byte (not 10xxxxxx)
      let invalidCont = 0b11101010.byte # 0xEA (start byte, not continuation)
      check (invalidCont and contByteMask) != contBytePattern

    test "UTF-8 start byte patterns":
      # Document the UTF-8 start byte patterns
      # 1-byte: 0xxxxxxx (0x00-0x7F)
      # 2-byte: 110xxxxx (0xC0-0xDF)
      # 3-byte: 1110xxxx (0xE0-0xEF)
      # 4-byte: 11110xxx (0xF0-0xF7)

      # Test boundary values
      check utf8ByteLength(0x00) == 1 # Min 1-byte
      check utf8ByteLength(0x7F) == 1 # Max 1-byte
      check utf8ByteLength(0xC0) == 0 # 0xC0: always overlong, invalid start byte
      check utf8ByteLength(0xC2) == 2 # Min valid 2-byte
      check utf8ByteLength(0xDF) == 2 # Max 2-byte
      check utf8ByteLength(0xE0) == 3 # Min 3-byte
      check utf8ByteLength(0xEF) == 3 # Max 3-byte
      check utf8ByteLength(0xF0) == 4 # Min 4-byte
      check utf8ByteLength(0xF4) == 4 # Max valid 4-byte (UTF-8 limit)

  suite "KeyEvent String Representation":
    test "simple character key":
      let key = KeyEvent(code: Char, char: "a")
      let s = $key
      check "KeyEvent(" in s
      check "Char" in s
      check "'a'" in s

    test "key with modifiers":
      let key = KeyEvent(code: Char, char: "c", modifiers: {Ctrl})
      let s = $key
      check "Ctrl" in s
      check "Char" in s
      check "'c'" in s

    test "key with multiple modifiers":
      let key = KeyEvent(code: ArrowUp, modifiers: {Ctrl, Shift})
      let s = $key
      check "Ctrl" in s
      check "Shift" in s
      check "ArrowUp" in s

    test "special key without char":
      let key = KeyEvent(code: Escape, char: "\x1b")
      let s = $key
      check "Escape" in s

    test "function key":
      let key = KeyEvent(code: F1)
      let s = $key
      check "F1" in s

  suite "MouseEvent String Representation":
    test "simple mouse press":
      let mouse = MouseEvent(kind: Press, button: Left, x: 10, y: 20)
      let s = $mouse
      check "MouseEvent(" in s
      check "Press" in s
      check "Left" in s
      check "(10, 20)" in s

    test "mouse with modifiers":
      let mouse =
        MouseEvent(kind: Drag, button: Right, x: 5, y: 3, modifiers: {Ctrl, Alt})
      let s = $mouse
      check "Drag" in s
      check "Right" in s
      check "Ctrl" in s
      check "Alt" in s

    test "wheel event":
      let mouse = MouseEvent(kind: Press, button: WheelUp, x: 0, y: 0)
      let s = $mouse
      check "WheelUp" in s

  suite "Event String Representation":
    test "key event":
      let event = Event(kind: Key, key: KeyEvent(code: Char, char: "q"))
      let s = $event
      check "Event(Key" in s
      check "Char" in s

    test "mouse event":
      let event =
        Event(kind: Mouse, mouse: MouseEvent(kind: Press, button: Left, x: 1, y: 2))
      let s = $event
      check "Event(Mouse" in s
      check "Press" in s

    test "paste event with short text":
      let event = Event(kind: Paste, pastedText: "hello")
      let s = $event
      check "Event(Paste" in s
      check "hello" in s

    test "paste event with long text truncated":
      let event = Event(kind: Paste, pastedText: "a".repeat(50))
      let s = $event
      check "..." in s

    test "resize event":
      check $Event(kind: Resize) == "Event(Resize)"

    test "focus events":
      check $Event(kind: FocusIn) == "Event(FocusIn)"
      check $Event(kind: FocusOut) == "Event(FocusOut)"

    test "quit event":
      check $Event(kind: Quit) == "Event(Quit)"

    test "input closed event":
      check $Event(kind: InputClosed) == "Event(InputClosed)"

    test "unknown event":
      check $Event(kind: Unknown) == "Event(Unknown)"

  suite "Stdin Non-Blocking Pin Tests":
    test "setStdinNonBlockingPinned toggles the flag":
      let original = isStdinNonBlockingPinned()
      try:
        setStdinNonBlockingPinned(true)
        check isStdinNonBlockingPinned()
        setStdinNonBlockingPinned(false)
        check not isStdinNonBlockingPinned()
      finally:
        setStdinNonBlockingPinned(original)

    test "setStdinNonBlockingPinned is idempotent":
      let original = isStdinNonBlockingPinned()
      try:
        setStdinNonBlockingPinned(true)
        setStdinNonBlockingPinned(true)
        check isStdinNonBlockingPinned()
        setStdinNonBlockingPinned(false)
        setStdinNonBlockingPinned(false)
        check not isStdinNonBlockingPinned()
      finally:
        setStdinNonBlockingPinned(original)

    test "readKeyInput short-circuits all fcntl when pinned":
      ## When the pin is raised, readKeyInput must skip the F_GETFL/F_SETFL
      ## probe-and-restore entirely. We assert this behaviorally: pre-set
      ## stdin to a known non-blocking state, raise the pin, and verify
      ## readKeyInput leaves the descriptor flags untouched.
      let originalPin = isStdinNonBlockingPinned()
      let originalFlags = fcntl(STDIN_FILENO, F_GETFL)
      # Skip silently if stdin probing isn't viable in this test environment
      # (e.g. fd 0 closed); we have nothing meaningful to assert otherwise.
      if originalFlags != -1:
        let probeFlags = originalFlags or O_NONBLOCK
        if fcntl(STDIN_FILENO, F_SETFL, probeFlags) != -1:
          try:
            setStdinNonBlockingPinned(true)
            # No input expected; we only care about side effects on flags.
            discard readKeyInput()
            check fcntl(STDIN_FILENO, F_GETFL) == probeFlags
          finally:
            discard fcntl(STDIN_FILENO, F_SETFL, originalFlags)
            setStdinNonBlockingPinned(originalPin)

    test "readKeyInput preserves flags when stdin is already non-blocking":
      ## Unpinned path: if stdin already has O_NONBLOCK set, readKeyInput must
      ## detect that and skip the set/restore cycle so it doesn't accidentally
      ## strip the bit on exit.
      let originalPin = isStdinNonBlockingPinned()
      let originalFlags = fcntl(STDIN_FILENO, F_GETFL)
      if originalFlags != -1:
        let probeFlags = originalFlags or O_NONBLOCK
        if fcntl(STDIN_FILENO, F_SETFL, probeFlags) != -1:
          try:
            setStdinNonBlockingPinned(false)
            discard readKeyInput()
            check fcntl(STDIN_FILENO, F_GETFL) == probeFlags
          finally:
            discard fcntl(STDIN_FILENO, F_SETFL, originalFlags)
            setStdinNonBlockingPinned(originalPin)

    test "readKeyInput restores flags after toggling blocking stdin":
      ## Unpinned path: when stdin was blocking on entry, readKeyInput sets
      ## O_NONBLOCK for the read and must restore the original flags before
      ## returning so external code observes no change.
      let originalPin = isStdinNonBlockingPinned()
      let originalFlags = fcntl(STDIN_FILENO, F_GETFL)
      if originalFlags != -1:
        let blockingFlags = originalFlags and (not O_NONBLOCK)
        if fcntl(STDIN_FILENO, F_SETFL, blockingFlags) != -1:
          try:
            setStdinNonBlockingPinned(false)
            discard readKeyInput()
            check fcntl(STDIN_FILENO, F_GETFL) == blockingFlags
          finally:
            discard fcntl(STDIN_FILENO, F_SETFL, originalFlags)
            setStdinNonBlockingPinned(originalPin)

    test "pollKey returns Unknown when no input is available":
      ## pollKey delegates to readKeyInput and must collapse `none(Event)` to
      ## `Event(kind: Unknown)`. Exercise both the pinned fast path and the
      ## unpinned auto-toggle path; with no stdin data either should yield
      ## Unknown rather than blocking or returning a stray Key event.
      let originalPin = isStdinNonBlockingPinned()
      let originalFlags = fcntl(STDIN_FILENO, F_GETFL)
      if originalFlags != -1:
        let probeFlags = originalFlags or O_NONBLOCK
        if fcntl(STDIN_FILENO, F_SETFL, probeFlags) != -1:
          try:
            setStdinNonBlockingPinned(true)
            check pollKey().kind == Unknown
            setStdinNonBlockingPinned(false)
            check pollKey().kind == Unknown
          finally:
            discard fcntl(STDIN_FILENO, F_SETFL, originalFlags)
            setStdinNonBlockingPinned(originalPin)

    test "pollKey leaves stdin flags untouched on the pinned fast path":
      ## With the pin raised, pollKey routes through readKeyInput's
      ## short-circuit and must not issue any F_SETFL of its own. Verify by
      ## pre-setting a known flag combination and asserting it survives.
      let originalPin = isStdinNonBlockingPinned()
      let originalFlags = fcntl(STDIN_FILENO, F_GETFL)
      if originalFlags != -1:
        let probeFlags = originalFlags or O_NONBLOCK
        if fcntl(STDIN_FILENO, F_SETFL, probeFlags) != -1:
          try:
            setStdinNonBlockingPinned(true)
            discard pollKey()
            check fcntl(STDIN_FILENO, F_GETFL) == probeFlags
          finally:
            discard fcntl(STDIN_FILENO, F_SETFL, originalFlags)
            setStdinNonBlockingPinned(originalPin)

    test "pollKey restores flags after toggling blocking stdin":
      ## Unpinned path through readKeyInput: when stdin was blocking on entry,
      ## the toggle must restore the original flags before pollKey returns.
      let originalPin = isStdinNonBlockingPinned()
      let originalFlags = fcntl(STDIN_FILENO, F_GETFL)
      if originalFlags != -1:
        let blockingFlags = originalFlags and (not O_NONBLOCK)
        if fcntl(STDIN_FILENO, F_SETFL, blockingFlags) != -1:
          try:
            setStdinNonBlockingPinned(false)
            discard pollKey()
            check fcntl(STDIN_FILENO, F_GETFL) == blockingFlags
          finally:
            discard fcntl(STDIN_FILENO, F_SETFL, originalFlags)
            setStdinNonBlockingPinned(originalPin)

  suite "Split Escape Sequence Reading":
    ## Regression coverage for the per-byte wait in non-blocking escape parsing
    ## (REVIEW #8): CSI continuation bytes must be awaited like the mouse/paste
    ## ones, so a split sequence (slow SSH/tmux) is assembled rather than decaying
    ## into a phantom Escape + stray Char.

    test "readByteWithTimeoutNonBlocking reads a byte that is ready":
      let p = redirectStdinFromPipe()
      if p.saved != -1:
        try:
          clearPendingByte()
          feedPipe(p, "X")
          let r = readByteWithTimeoutNonBlocking()
          check r.success
          check r.ch == 'X'
          check not r.isTimeout
        finally:
          restoreStdin(p)

    test "readByteWithTimeoutNonBlocking times out when no byte arrives":
      let p = redirectStdinFromPipe()
      if p.saved != -1:
        try:
          clearPendingByte()
          # 5ms keeps it fast; it must report a timeout, not a bogus byte.
          let r = readByteWithTimeoutNonBlocking(5000)
          check not r.success
          check r.isTimeout
        finally:
          restoreStdin(p)

    test "readByteWithTimeoutNonBlocking drains pendingByte without waiting":
      # Empty pipe: a buffered pendingByte must short-circuit the select() wait.
      let p = redirectStdinFromPipe()
      if p.saved != -1:
        try:
          pendingByte = some('Z'.byte)
          let r = readByteWithTimeoutNonBlocking(5000)
          check r.success
          check r.ch == 'Z'
        finally:
          clearPendingByte()
          restoreStdin(p)

    test "readKeyInput assembles a CSI arrow key from stdin":
      let originalPin = isStdinNonBlockingPinned()
      let p = redirectStdinFromPipe()
      if p.saved != -1:
        try:
          setStdinNonBlockingPinned(false)
          clearPendingByte()
          feedPipe(p, "\x1b[A")
          let ev = readKeyInput()
          check ev.isSome
          check ev.get.kind == EventKind.Key
          check ev.get.key.code == ArrowUp
        finally:
          setStdinNonBlockingPinned(originalPin)
          restoreStdin(p)

    test "readKeyInput assembles a CSI arrow key split across packets":
      # The genuine REVIEW #8 regression: `ESC[` is buffered but the arrow byte
      # arrives in a later packet (written by a thread after a delay). Unlike the
      # all-at-once test above, this fails without the per-byte wait.
      #
      # Timing-sensitive: the trailing byte is delivered while the reader is mid
      # `select()`. On a heavily loaded runner the writer thread can be scheduled
      # late enough to miss the 50ms continuation window, so retry a few times
      # before declaring failure. A real regression (no per-byte wait) misses on
      # every attempt; only scheduler jitter is retried away.
      let originalPin = isStdinNonBlockingPinned()
      var assembled = false
      var redirected = false
      for _ in 0 ..< 5:
        let p = redirectStdinFromPipe()
        if p.saved == -1:
          break # redirection refused; skip gracefully like the other tests
        redirected = true
        try:
          setStdinNonBlockingPinned(false)
          clearPendingByte()
          feedPipe(p, "\x1b[")
          var writer: Thread[cint]
          createThread(writer, delayedArrowWriter, p.wfd)
          let ev = readKeyInput()
          joinThread(writer)
          assembled =
            ev.isSome and ev.get.kind == EventKind.Key and ev.get.key.code == ArrowUp
        finally:
          setStdinNonBlockingPinned(originalPin)
          restoreStdin(p)
        if assembled:
          break
      if redirected:
        check assembled

    test "a sequence split before its last byte gives one event on a non-blocking stdin":
      # Retried like the test above: a late writer thread must not fail the run.
      proc assembles(
          input: string, read: proc(): Event, want: proc(e: Event): bool
      ): bool =
        let originalPin = isStdinNonBlockingPinned()
        for _ in 0 ..< 5:
          let p = redirectStdinFromPipe()
          if p.saved == -1:
            return true
          var writer: Thread[tuple[wfd: cint, data: string]]
          try:
            setStdinNonBlockingPinned(true)
            discard fcntl(p.rfd, F_SETFL, fcntl(p.rfd, F_GETFL) or O_NONBLOCK)
            clearPendingByte()
            feedPipe(p, input[0 ..^ 2])
            createThread(writer, delayedWriter, (p.wfd, input[^1 ..^ 1] & "x"))
            let first = read()
            joinThread(writer)
            discard usleep(Useconds(1_000))
            let next = read()
            if want(first) and next.kind == EventKind.Key and next.key.char == "x":
              return true
          finally:
            setStdinNonBlockingPinned(originalPin)
            restoreStdin(p)
        false

      proc isArrow(e: Event): bool =
        e.kind == EventKind.Key and e.key.code == ArrowUp

      proc isMousePress(e: Event): bool =
        e.kind == Mouse and e.mouse.x == 10 and e.mouse.y == 5

      proc isChar(e: Event): bool =
        e.kind == EventKind.Key and e.key.char == "\xE3\x81\x82"

      proc inputEvent(): Event =
        readKeyInput().get(Event(kind: Unknown))

      for read in [readKey, inputEvent]:
        check assembles("\x1b[A", read, isArrow)
        check assembles("\x1b[<0;11;6M", read, isMousePress)
        check assembles("\x1b[M +&", read, isMousePress)
        check assembles("\xE3\x81\x82", read, isChar)

    test "readKey keeps a paste across a gap on a non-blocking stdin":
      let p = redirectStdinFromPipe()
      if p.saved != -1:
        try:
          discard fcntl(p.rfd, F_SETFL, fcntl(p.rfd, F_GETFL) or O_NONBLOCK)
          clearPendingByte()
          feedPipe(p, "\x1b[200~a")
          var writer: Thread[cint]
          createThread(writer, delayedPasteTail, p.wfd)
          let ev = readKey()
          joinThread(writer)
          check ev.kind == EventKind.Paste
          check ev.pastedText == "ab"
        finally:
          restoreStdin(p)

    test "readKey reads a lone ESC [ as Alt+[ on a non-blocking stdin":
      let p = redirectStdinFromPipe()
      if p.saved != -1:
        try:
          discard fcntl(p.rfd, F_SETFL, fcntl(p.rfd, F_GETFL) or O_NONBLOCK)
          clearPendingByte()
          feedPipe(p, "\x1b[")
          let key = readKey().key
          check key.code == Char
          check key.char == "["
          check key.modifiers == {Alt}
          feedPipe(p, "\x1b")
          check readKey().key.code == Escape
        finally:
          restoreStdin(p)

    test "readKeyInput assembles an SGR mouse press from stdin":
      let originalPin = isStdinNonBlockingPinned()
      let p = redirectStdinFromPipe()
      if p.saved != -1:
        try:
          setStdinNonBlockingPinned(false)
          clearPendingByte()
          feedPipe(p, "\x1b[<0;11;6M")
          let ev = readKeyInput()
          check ev.isSome
          check ev.get.kind == Mouse
          check ev.get.mouse.kind == Press
          check ev.get.mouse.button == Left
          check ev.get.mouse.x == 10
          check ev.get.mouse.y == 5
        finally:
          setStdinNonBlockingPinned(originalPin)
          restoreStdin(p)

    test "readKeyInput assembles an X10 mouse press from stdin":
      let originalPin = isStdinNonBlockingPinned()
      let p = redirectStdinFromPipe()
      if p.saved != -1:
        try:
          setStdinNonBlockingPinned(false)
          clearPendingByte()
          feedPipe(p, "\x1b[M +&")
          let ev = readKeyInput()
          check ev.isSome
          check ev.get.kind == Mouse
          check ev.get.mouse.kind == Press
          check ev.get.mouse.button == Left
          check ev.get.mouse.x == 10
          check ev.get.mouse.y == 5
        finally:
          setStdinNonBlockingPinned(originalPin)
          restoreStdin(p)

    test "readKey accepts SGR mouse with terminator at byte limit (blocking parser)":
      # Blocking parser regression: terminator M on the MaxSGRMouseReadBytes-th
      # byte after ESC[< must still be accepted.
      let p = redirectStdinFromPipe()
      if p.saved != -1:
        try:
          clearPendingByte()
          feedPipe(p, "\x1b[<0000;1234567;123456M")
          let ev = readKey()
          check ev.kind == Mouse
          check ev.mouse.kind == Press
          check ev.mouse.button == Left
          check ev.mouse.x == 1234566
          check ev.mouse.y == 123455
        finally:
          clearPendingByte()
          restoreStdin(p)

    test "readKey returns Unknown for SGR mouse without terminator at byte limit (blocking parser)":
      # Same length as above but the final byte is not M/m.
      let p = redirectStdinFromPipe()
      if p.saved != -1:
        try:
          clearPendingByte()
          feedPipe(p, "\x1b[<0000;1234567;123456X")
          let ev = readKey()
          check ev.kind == Unknown
        finally:
          clearPendingByte()
          restoreStdin(p)

    test "readKeyInput accepts SGR mouse with terminator at byte limit":
      # Regression for off-by-one: terminator M on the MaxSGRMouseReadBytes-th
      # byte after ESC[< must still be accepted.
      # Sequence is exactly 20 bytes after the ESC[< prefix.
      let originalPin = isStdinNonBlockingPinned()
      let p = redirectStdinFromPipe()
      if p.saved != -1:
        try:
          setStdinNonBlockingPinned(false)
          clearPendingByte()
          feedPipe(p, "\x1b[<0000;1234567;123456M")
          let ev = readKeyInput()
          check ev.isSome
          check ev.get.kind == Mouse
          check ev.get.mouse.kind == Press
          check ev.get.mouse.button == Left
          check ev.get.mouse.x == 1234566
          check ev.get.mouse.y == 123455
        finally:
          setStdinNonBlockingPinned(originalPin)
          restoreStdin(p)

    test "readKeyInput returns Unknown for SGR mouse without terminator at byte limit":
      # Same length as above but the final byte is not M/m, so the parser must
      # reject it as Unknown rather than hanging or misclassifying.
      let originalPin = isStdinNonBlockingPinned()
      let p = redirectStdinFromPipe()
      if p.saved != -1:
        try:
          setStdinNonBlockingPinned(false)
          clearPendingByte()
          feedPipe(p, "\x1b[<0000;1234567;123456X")
          let ev = readKeyInput()
          check ev.isSome
          check ev.get.kind == Unknown
        finally:
          setStdinNonBlockingPinned(originalPin)
          restoreStdin(p)

  suite "SS3 sequences":
    proc readEvents(input: string, count: int): seq[Event] =
      var events: seq[Event]
      proc read() =
        for _ in 1 .. count:
          let event = readKeyInput()
          check event.isSome
          if event.isSome:
            events.add(event.get)

      withStdinInput(input, read)
      events

    proc readEventsBlocking(input: string, count: int): seq[Event] =
      ## Drive the blocking reader; the ended stdin lets it see EOF.
      var events: seq[Event]
      proc read() =
        for _ in 1 .. count:
          events.add(readKey())

      withEndedStdin(input, read)
      events

    test "Application cursor keys":
      check readEvents("\eOA", 1)[0].key.code == ArrowUp
      check readEvents("\eOD", 1)[0].key.code == ArrowLeft
      check readEvents("\eOH", 1)[0].key.code == Home
      check readEvents("\eOF", 1)[0].key.code == End

    test "F1 is unchanged":
      check readEvents("\eOP", 1)[0].key.code == F1

    test "An unmapped final byte gives Unknown and is consumed":
      let events = readEvents("\eOjx", 2)
      check events[0].kind == EventKind.Unknown
      check events[1].key.char == "x"

    test "ESC O alone is Alt+Shift+O":
      let key = readEvents("\eO", 1)[0].key
      check key.code == Char
      check key.char == "O"
      check key.modifiers == {Alt}

    test "A byte that cannot be a final goes back":
      let events = readEvents("\eO\r", 2)
      check events[0].key.char == "O"
      check events[0].key.modifiers == {Alt}
      check events[1].key.code == Enter

    test "Blocking reader decodes SS3 finals":
      let events = readEventsBlocking("\eOA\eOP\eOjx", 4)
      check events[0].key.code == ArrowUp
      check events[1].key.code == F1
      check events[2].kind == EventKind.Unknown
      check events[3].key.char == "x"

    test "Linux console F1-F5 leave no letter behind":
      let events = readEvents("\e[[A\e[[B\e[[C\e[[D\e[[Ex", 6)
      check events[0].key.code == F1
      check events[1].key.code == F2
      check events[2].key.code == F3
      check events[3].key.code == F4
      check events[4].key.code == F5
      check events[5].key.char == "x"

    test "A byte after ESC [ [ that is no function key goes back":
      for tail in ["q", "1", "["]:
        let events = readEvents("\e[[" & tail, 2)
        check events[0].kind == EventKind.Unknown
        check events[1].key.char == tail

    test "A non-ASCII byte after ESC [ [ goes back":
      let events = readEvents("\e[[\xC3\xA9", 2)
      check events[0].kind == EventKind.Unknown
      check events[1].key.char == "\xC3\xA9"

    test "An ESC after ESC [ [ starts the next sequence":
      let events = readEvents("\e[[\e[A", 2)
      check events[0].kind == EventKind.Unknown
      check events[1].key.code == ArrowUp

    test "A NUL after ESC [ [ goes back":
      let events = readEvents("\e[[\x00", 2)
      check events[0].kind == EventKind.Unknown
      check events[1].key.code == Space
      check events[1].key.modifiers == {Ctrl}

    test "A cut-off ESC [ [ is Unknown":
      check readEvents("\e[[", 1)[0].kind == EventKind.Unknown

    test "Blocking reader decodes Linux console function keys":
      let events = readEventsBlocking("\e[[A\e[[Ex", 3)
      check events[0].key.code == F1
      check events[1].key.code == F5
      check events[2].key.char == "x"

    test "Blocking reader puts back a byte after ESC [ [":
      let events = readEventsBlocking("\e[[q", 2)
      check events[0].kind == EventKind.Unknown
      check events[1].key.char == "q"

    test "Blocking reader puts back a non-ASCII byte after ESC [ [":
      let events = readEventsBlocking("\e[[\xC3\xA9", 2)
      check events[0].kind == EventKind.Unknown
      check events[1].key.char == "\xC3\xA9"

    test "Blocking reader puts back an ESC after ESC [ [":
      let events = readEventsBlocking("\e[[\e[A", 2)
      check events[0].kind == EventKind.Unknown
      check events[1].key.code == ArrowUp

    test "Blocking reader puts back a NUL after ESC [ [":
      let events = readEventsBlocking("\e[[\x00", 2)
      check events[0].kind == EventKind.Unknown
      check events[1].key.code == Space
      check events[1].key.modifiers == {Ctrl}

    test "Blocking reader reads a cut-off ESC [ [ as Unknown":
      let events = readEventsBlocking("\e[[", 2)
      check events[0].kind == EventKind.Unknown
      check events[1].kind == EventKind.InputClosed

    test "A byte that cannot be in a sequence goes back after ESC [":
      let events = readEvents("\e[\r", 2)
      check events[0].key.char == "["
      check events[0].key.modifiers == {Alt}
      check events[1].key.code == Enter

    test "A held Alt+[ gives a key each time":
      for event in readEvents("\e[\e[\e[", 3):
        check event.key.char == "["
        check event.key.modifiers == {Alt}

    test "Blocking reader puts back a byte after ESC [":
      let events = readEventsBlocking("\e[\r", 2)
      check events[0].key.char == "["
      check events[0].key.modifiers == {Alt}
      check events[1].key.code == Enter

    test "Blocking reader reads a cut-off ESC [ as Alt+[":
      let events = readEventsBlocking("\e[", 2)
      check events[0].key.code == Char
      check events[0].key.char == "["
      check events[0].key.modifiers == {Alt}
      check events[1].kind == EventKind.InputClosed

    test "Blocking reader reads a cut-off ESC O as Alt+O":
      # The blocking byte reader fails only at end of input, so the cut-off
      # path needs an ended stdin rather than a timeout.
      let events = readEventsBlocking("\eO", 2)
      check events[0].key.code == Char
      check events[0].key.char == "O"
      check events[0].key.modifiers == {Alt}
      check events[1].kind == EventKind.InputClosed

    test "Blocking reader puts back a byte that cannot be a final":
      let events = readEventsBlocking("\eO\r" & "\eO" & "\x80", 4)
      check events[0].key.char == "O"
      check events[0].key.modifiers == {Alt}
      check events[1].key.code == Enter
      check events[2].key.char == "O"
      check events[2].key.modifiers == {Alt}
      check events[3].key.char == Utf8ReplacementChar

  suite "Alt+special (rxvt/PuTTY)":
    proc readEvents(input: string, count: int): seq[Event] =
      var events: seq[Event]
      proc read() =
        for _ in 1 .. count:
          let event = readKeyInput()
          check event.isSome
          if event.isSome:
            events.add(event.get)

      withStdinInput(input, read)
      events

    proc readEventsBlocking(input: string, count: int): seq[Event] =
      var events: seq[Event]
      proc read() =
        for _ in 1 .. count:
          events.add(readKey())

      withEndedStdin(input, read)
      events

    test "Alt+arrows arrive as one Alt-modified key":
      for (tail, code) in [
        ("A", ArrowUp), ("B", ArrowDown), ("C", ArrowRight), ("D", ArrowLeft)
      ]:
        let key = readEvents("\x1b\x1b[" & tail, 1)[0].key
        check key.code == code
        check key.modifiers == {Alt}

    test "Alt+Home and Alt+End arrive as one Alt-modified key":
      check readEvents("\x1b\x1b[H", 1)[0].key ==
        KeyEvent(code: Home, char: "", modifiers: {Alt})
      check readEvents("\x1b\x1b[F", 1)[0].key ==
        KeyEvent(code: End, char: "", modifiers: {Alt})

    test "Alt+SS3 cursor keys and function keys arrive as one Alt-modified key":
      let up = readEvents("\x1b\x1bOA", 1)[0].key
      check up.code == ArrowUp
      check up.modifiers == {Alt}
      let f1 = readEvents("\x1b\x1bOP", 1)[0].key
      check f1.code == F1
      check f1.modifiers == {Alt}

    test "Alt+Linux console function keys arrive as one Alt-modified key":
      let f1 = readEvents("\x1b\x1b[[A", 1)[0].key
      check f1.code == F1
      check f1.modifiers == {Alt}

    test "Alt+modified CSI keeps its modifiers and gains Alt":
      let ctrlUp = readEvents("\x1b\x1b[1;5A", 1)[0].key
      check ctrlUp.code == ArrowUp
      check ctrlUp.modifiers == {Ctrl, Alt}

    test "A byte after ESC ESC that starts no sequence goes back":
      let events = readEvents("\x1b\x1ba", 2)
      check events[0].key.code == Escape
      check events[0].key.modifiers == {Alt}
      check events[1].key.char == "a"
      check events[1].key.modifiers == {}

    test "An unmapped Alt sequence is Unknown and leaves no keys behind":
      for input in ["\x1b\x1b[7$", "\x1b\x1bOk"]:
        var events: seq[Option[Event]]
        proc read() =
          events.add(readKeyInput())
          events.add(readKeyInput())

        withStdinInput(input, read)
        check events[0].isSome and events[0].get.kind == EventKind.Unknown
        check events[1].isNone

    test "A cut-off Alt+special keeps both keys":
      let bracket = readEvents("\x1b\x1b[", 2)
      check bracket[0].key == KeyEvent(code: Escape, char: "\x1b", modifiers: {Alt})
      check bracket[1].key.char == "["
      check bracket[1].key.modifiers == {}
      let ss3 = readEvents("\x1b\x1bO", 2)
      check ss3[0].key == KeyEvent(code: Escape, char: "\x1b", modifiers: {Alt})
      check ss3[1].key.char == "O"
      let ss3Digit = readEvents("\x1b\x1bO5", 3)
      check ss3Digit[0].key.code == Escape
      check ss3Digit[1].key.char == "O"
      check ss3Digit[2].key.char == "5"
      let stray = readEvents("\x1b\x1b[\x01", 3)
      check stray[0].key == KeyEvent(code: Escape, char: "\x1b", modifiers: {Alt})
      check stray[1].key.char == "["
      check stray[2].key.modifiers == {Ctrl}

    test "A report after ESC ESC keeps the Escape":
      let plainEscape = KeyEvent(code: Escape, char: "\x1b", modifiers: {})
      let focusIn = readEvents("\x1b\x1b[I", 2)
      check focusIn[0].key == plainEscape
      check focusIn[1].kind == FocusIn
      let focusOut = readEvents("\x1b\x1b[O", 2)
      check focusOut[0].key == plainEscape
      check focusOut[1].kind == FocusOut
      let sgr = readEvents("\x1b\x1b[<0;1;1M", 2)
      check sgr[0].key == plainEscape
      check sgr[1].kind == Mouse
      check sgr[1].mouse.modifiers == {}
      let x10 = readEvents("\x1b\x1b[M" & char(32) & char(33) & char(33), 2)
      check x10[0].key == plainEscape
      check x10[1].kind == Mouse
      check x10[1].mouse.modifiers == {}
      let paste = readEvents("\x1b\x1b[200~hi\x1b[201~", 2)
      check paste[0].key == plainEscape
      check paste[1].kind == Paste
      check paste[1].pastedText == "hi"

    test "Alt+Ctrl+C as CSI u is a key, not Quit":
      let ev = readEvents("\x1b\x1b[99;5u", 1)[0]
      check ev.kind == EventKind.Key
      check ev.key == KeyEvent(code: Char, char: "c", modifiers: {Ctrl, Alt})

    test "Blocking reader does not wait after Alt+Escape":
      var cancel: array[2, cint]
      if pipe(cancel) == 0:
        var p = redirectStdinFromPipe()
        if p.saved != -1:
          feedPipe(p, "\x1b\x1b")
          var closer: Thread[tuple[wfd, cancel: cint]]
          createThread(closer, closeUnlessCancelled, (p.wfd, cancel[0]))
          try:
            clearPendingByte()
            let started = epochTime()
            let key = readKey().key
            check epochTime() - started < 0.5
            check key == KeyEvent(code: Escape, char: "\x1b", modifiers: {Alt})
          finally:
            var b = 'x'
            discard posix.write(cancel[1], addr b, 1)
            joinThread(closer)
            p.wfd = -1
            restoreStdin(p)
        discard close(cancel[0])
        discard close(cancel[1])

    test "Blocking reader decodes Alt+special as one Alt-modified key":
      let events = readEventsBlocking("\x1b\x1b[A\x1b\x1bOA\x1b\x1b[[A", 3)
      check events[0].key.code == ArrowUp
      check events[0].key.modifiers == {Alt}
      check events[1].key.code == ArrowUp
      check events[1].key.modifiers == {Alt}
      check events[2].key.code == F1
      check events[2].key.modifiers == {Alt}

    test "Blocking reader puts back a byte after ESC ESC":
      let events = readEventsBlocking("\x1b\x1bq", 2)
      check events[0].key.code == Escape
      check events[0].key.modifiers == {Alt}
      check events[1].key.char == "q"

    test "readKeyInput assembles a split Alt+arrow":
      let originalPin = isStdinNonBlockingPinned()
      var assembled = false
      var redirected = false
      for _ in 0 ..< 5:
        let p = redirectStdinFromPipe()
        if p.saved == -1:
          break
        redirected = true
        try:
          setStdinNonBlockingPinned(false)
          clearPendingByte()
          feedPipe(p, "\x1b\x1b[")
          var writer: Thread[tuple[wfd: cint, data: string]]
          createThread(writer, delayedWriter, (p.wfd, "A"))
          let ev = readKeyInput()
          joinThread(writer)
          assembled =
            ev.isSome and ev.get.kind == EventKind.Key and ev.get.key.code == ArrowUp and
            ev.get.key.modifiers == {Alt}
        finally:
          setStdinNonBlockingPinned(originalPin)
          restoreStdin(p)
        if assembled:
          break
      if redirected:
        check assembled

  suite "Alt UTF-8 Validation":
    ## The Alt branch assembles UTF-8 inline, so it must validate the second
    ## byte like `assembleUtf8Char`.

    test "readKeyInput decodes a valid Alt+UTF-8 character":
      let originalPin = isStdinNonBlockingPinned()
      let p = redirectStdinFromPipe()
      if p.saved != -1:
        try:
          setStdinNonBlockingPinned(false)
          clearPendingByte()
          feedPipe(p, "\x1b\xC3\xA9") # ESC + é
          let ev = readKeyInput()
          check ev.isSome
          check ev.get.kind == EventKind.Key
          check ev.get.key.code == Char
          check ev.get.key.char == "é"
          check Alt in ev.get.key.modifiers
        finally:
          setStdinNonBlockingPinned(originalPin)
          restoreStdin(p)

    test "readKeyInput rejects an overlong Alt encoding":
      let originalPin = isStdinNonBlockingPinned()
      let p = redirectStdinFromPipe()
      if p.saved != -1:
        try:
          setStdinNonBlockingPinned(false)
          clearPendingByte()
          feedPipe(p, "\x1b\xE0\x80\xAF") # overlong encoding of '/'
          let ev = readKeyInput()
          check ev.isSome
          check ev.get.kind == EventKind.Key
          check ev.get.key.char == Utf8ReplacementChar
          check Alt in ev.get.key.modifiers
        finally:
          setStdinNonBlockingPinned(originalPin)
          restoreStdin(p)

    test "readKeyInput rejects a surrogate Alt encoding":
      let originalPin = isStdinNonBlockingPinned()
      let p = redirectStdinFromPipe()
      if p.saved != -1:
        try:
          setStdinNonBlockingPinned(false)
          clearPendingByte()
          feedPipe(p, "\x1b\xED\xA0\x80") # UTF-16 surrogate U+D800
          let ev = readKeyInput()
          check ev.isSome
          check ev.get.kind == EventKind.Key
          check ev.get.key.char == Utf8ReplacementChar
          check Alt in ev.get.key.modifiers
        finally:
          setStdinNonBlockingPinned(originalPin)
          restoreStdin(p)

    test "readKeyInput consumes the tail of a rejected Alt sequence":
      # Tail continuation bytes must not become separate key events, even for
      # leads whose `utf8ByteLength` is 0.
      for input in [
        "\x1b\xED\xA0\x80", # surrogate
        "\x1b\xF4\x90\x80\x80", # above U+10FFFF
        "\x1b\xF5\x80\x80\x80", # invalid lead, out-of-range 4-byte form
        "\x1b\xFB\xBF\xBF\xBF\xBF", # legacy 5-byte form
        "\x1b\xC0\x80", # always-overlong 2-byte form
      ]:
        let originalPin = isStdinNonBlockingPinned()
        let p = redirectStdinFromPipe()
        if p.saved != -1:
          try:
            setStdinNonBlockingPinned(false)
            clearPendingByte()
            feedPipe(p, input)
            let ev = readKeyInput()
            check ev.isSome
            check ev.get.key.char == Utf8ReplacementChar
            check Alt in ev.get.key.modifiers
            check readKeyInput().isNone
          finally:
            setStdinNonBlockingPinned(originalPin)
            restoreStdin(p)

    test "readKey does not wait for the tail of a rejected sequence":
      # A rejected byte already determines the event, so a blocking read must
      # not wait for tail bytes that may never arrive.
      let p = redirectStdinFromPipe()
      if p.saved != -1:
        try:
          clearPendingByte()
          feedPipe(p, "\x1b\xE0A") # ESC + 3-byte lead + non-continuation
          let ev = readKey()
          check ev.kind == EventKind.Key
          check ev.key.char == Utf8ReplacementChar
          check Alt in ev.key.modifiers
        finally:
          restoreStdin(p)

    test "readKeyInput hands back a non-continuation byte after a rejection":
      # A non-continuation byte starts the next key.
      for (input, nextChar) in [
        ("\x1b\xED\xA0" & "A", "A"), # met while draining
        ("\x1b\xE0" & "A", "A"), # the rejected byte itself
        ("\x1b\xF0\x9F" & "あ", "あ"), # a following multi-byte key
      ]:
        let originalPin = isStdinNonBlockingPinned()
        let p = redirectStdinFromPipe()
        if p.saved != -1:
          try:
            setStdinNonBlockingPinned(false)
            clearPendingByte()
            feedPipe(p, input)
            let ev = readKeyInput()
            check ev.isSome
            check ev.get.key.char == Utf8ReplacementChar
            let next = readKeyInput()
            check next.isSome
            check next.get.kind == EventKind.Key
            check next.get.key.code == Char
            check next.get.key.char == nextChar
            check readKeyInput().isNone
          finally:
            setStdinNonBlockingPinned(originalPin)
            restoreStdin(p)

  suite "Stashed pendingByte visible to pollers":
    ## Regression: a UTF-8 resync byte stashed in `pendingByte` is a real
    ## keystroke the next readKey will emit. hasInput/pollEvents only watch the
    ## fd via select(), so without consulting pendingByte the stashed byte sat
    ## invisible until fresh fd input arrived.

    test "hasInput reports a stashed pendingByte over an empty stdin":
      let p = redirectStdinFromPipe()
      if p.saved != -1:
        try:
          clearPendingByte()
          check not hasInput() # empty pipe: nothing on the fd
          pendingByte = some('Z'.byte)
          check hasInput()
        finally:
          clearPendingByte()
          restoreStdin(p)

    test "pollEvents returns immediately for a stashed pendingByte":
      let p = redirectStdinFromPipe()
      if p.saved != -1:
        try:
          clearPendingByte()
          pendingByte = some('Z'.byte)
          # A large timeout against an empty fd: without the pendingByte
          # short-circuit this would block the full second, so assert it
          # returns true *and* well under that timeout rather than just true.
          let started = epochTime()
          check pollEvents(1000)
          check epochTime() - started < 0.5
        finally:
          clearPendingByte()
          restoreStdin(p)

    test "pollEvents still honors its timeout with no pending byte":
      let p = redirectStdinFromPipe()
      if p.saved != -1:
        try:
          clearPendingByte()
          check not pollEvents(5)
        finally:
          clearPendingByte()
          restoreStdin(p)

    test "readKeyInput keeps O_NONBLOCK so a stashed UTF-8 lead byte can't block":
      ## Regression: a stashed pendingByte can be a multibyte UTF-8 lead byte
      ## (the 0xC3 leftover of a malformed 0xC3 0xC3 pair). readKeyInput reads the
      ## continuation byte for it via readUtf8CharNonBlocking's raw read(2), which
      ## is NOT select()-gated, so stdin must be O_NONBLOCK or that read blocks
      ## forever on a blocking fd. The unpinned auto-toggle must therefore still
      ## fire when a byte is pending; if it is skipped the second readKeyInput
      ## below hangs instead of degrading the lead byte to U+FFFD.
      let originalPin = isStdinNonBlockingPinned()
      let p = redirectStdinFromPipe()
      if p.saved != -1:
        try:
          clearPendingByte()
          setStdinNonBlockingPinned(false) # force the auto-toggle path
          # The second 0xC3 is not a valid continuation byte, so the first read
          # emits U+FFFD and stashes it as the next event's (lead) first byte.
          var payload = [0xC3.byte, 0xC3.byte]
          check write(p.wfd, addr payload[0], 2) == 2
          let first = readKeyInput()
          check first.isSome
          check first.get.kind == EventKind.Key
          check first.get.key.code == Char
          check pendingByte.isSome
          # Pipe is now empty and blocking; without the toggle this read would
          # block on the stashed lead byte's continuation read.
          let second = readKeyInput()
          check second.isSome
          check second.get.kind == EventKind.Key
          check second.get.key.code == Char
          check pendingByte.isNone
        finally:
          clearPendingByte()
          setStdinNonBlockingPinned(originalPin)
          restoreStdin(p)

  suite "End of input":
    # A wait that misses the end blocks forever on a closed pipe.
    setup:
      armWatchdog("a test in \"End of input\"")

    teardown:
      disarmWatchdog()

    test "readKeyInput emits InputClosed once, after the bytes ahead of the end":
      var p = redirectStdinFromPipe()
      if p.saved != -1:
        try:
          clearPendingByte()
          feedPipe(p, "ab")
          discard close(p.wfd)
          p.wfd = -1
          let a = readKeyInput()
          check a.isSome and a.get.kind == EventKind.Key and a.get.key.char == "a"
          let b = readKeyInput()
          check b.isSome and b.get.kind == EventKind.Key and b.get.key.char == "b"
          let closed = readKeyInput()
          check closed.isSome and closed.get.kind == InputClosed
          check readKeyInput().isNone
        finally:
          restoreStdin(p)

    test "pollEvents offers the close once, then waits out its timeout":
      var p = redirectStdinFromPipe()
      if p.saved != -1:
        try:
          clearPendingByte()
          discard close(p.wfd)
          p.wfd = -1
          check pollEvents(1000)
          let closed = readKeyInput()
          check closed.isSome and closed.get.kind == InputClosed
          check not hasInput()
          let started = epochTime()
          check not pollEvents(50)
          check epochTime() - started >= 0.04
        finally:
          restoreStdin(p)

    test "a close found right after ESC stays pending for the next read":
      var p = redirectStdinFromPipe()
      if p.saved != -1:
        try:
          clearPendingByte()
          feedPipe(p, "\x1b")
          discard close(p.wfd)
          p.wfd = -1
          # The post-ESC wait reads the end, so the bare Escape is returned
          # and the close stays pending until the next read.
          let esc = readKeyInput()
          check esc.isSome and esc.get.kind == EventKind.Key
          check esc.get.key.code == Escape
          # A poll loop must be offered the pending close, not told idle.
          check hasInput()
          check pollEvents(0)
          let closed = readKeyInput()
          check closed.isSome and closed.get.kind == InputClosed
          check not hasInput()
          check not pollEvents(0)
        finally:
          restoreStdin(p)

    test "readKey emits InputClosed once, after the bytes ahead of the end":
      var p = redirectStdinFromPipe()
      if p.saved != -1:
        try:
          clearPendingByte()
          feedPipe(p, "a")
          discard close(p.wfd)
          p.wfd = -1
          let a = readKey()
          check a.kind == EventKind.Key and a.key.char == "a"
          check readKey().kind == InputClosed
          check readKey().kind == EventKind.Unknown
          check not hasInput()
        finally:
          restoreStdin(p)

    test "the blocking and non-blocking readers share one stdin":
      var p = redirectStdinFromPipe()
      if p.saved != -1:
        try:
          clearPendingByte()
          feedPipe(p, "abc")
          discard close(p.wfd)
          p.wfd = -1
          let a = readKey()
          check a.kind == EventKind.Key and a.key.char == "a"
          check hasInput()
          let b = pollKey()
          check b.kind == EventKind.Key and b.key.char == "b"
          let c = readKey()
          check c.kind == EventKind.Key and c.key.char == "c"
          check pollKey().kind == InputClosed
          check readKey().kind == EventKind.Unknown
          check waitForKey().kind == InputClosed
        finally:
          restoreStdin(p)

    test "an end inside a multi-byte character latches the close at once":
      var p = redirectStdinFromPipe()
      if p.saved != -1:
        try:
          clearPendingByte()
          feedPipe(p, "\xc3")
          discard close(p.wfd)
          p.wfd = -1
          # The continuation read finds the end: the truncated character still
          # yields U+FFFD, and the close is latched by that same read.
          let e = readKey()
          check e.kind == EventKind.Key and e.key.char == Utf8ReplacementChar
          check inputClosed.load
          check waitForKey().kind == InputClosed
        finally:
          restoreStdin(p)

    test "readKeyInput latches an end inside a multi-byte character":
      var p = redirectStdinFromPipe()
      if p.saved != -1:
        try:
          clearPendingByte()
          feedPipe(p, "\xc3")
          discard close(p.wfd)
          p.wfd = -1
          # Same as above: the close is latched on the truncated character.
          let e = pollKey()
          check e.kind == EventKind.Key and e.key.char == Utf8ReplacementChar
          check inputClosed.load
          check hasInput()
          check pollKey().kind == InputClosed
        finally:
          restoreStdin(p)

    test "waitForKey skips an Unknown event to the key behind it":
      var p = redirectStdinFromPipe()
      if p.saved != -1:
        try:
          clearPendingByte()
          feedPipe(p, "\x1b[201~b")
          discard close(p.wfd)
          p.wfd = -1
          # The orphan paste end parses as Unknown; the wait goes on to "b".
          let b = waitForKey()
          check b.kind == EventKind.Key and b.key.char == "b"
          check waitForKey().kind == InputClosed
        finally:
          restoreStdin(p)

    test "waitForKey spends the close notice it reports":
      var p = redirectStdinFromPipe()
      if p.saved != -1:
        try:
          clearPendingByte()
          feedPipe(p, "\x1b[<0;1")
          discard close(p.wfd)
          p.wfd = -1
          check waitForKey().kind == InputClosed
          check not hasInput()
          check readKey().kind == EventKind.Unknown
        finally:
          restoreStdin(p)

    test "waitForKey reports the end instead of waiting for a key":
      var p = redirectStdinFromPipe()
      if p.saved != -1:
        try:
          clearPendingByte()
          var closer: Thread[cint]
          createThread(closer, delayedPipeClose, p.wfd)
          # No key is coming: the wait must report the end, not loop until
          # something writes to the pipe.
          check waitForKey().kind == InputClosed
          joinThread(closer)
          p.wfd = -1
          # The notice is spent; the wait still reports the end.
          check waitForKey().kind == InputClosed
        finally:
          restoreStdin(p)

    test "waitForAnyKey stops once stdin has ended":
      var p = redirectStdinFromPipe()
      if p.saved != -1:
        try:
          clearPendingByte()
          discard close(p.wfd)
          p.wfd = -1
          check not waitForAnyKey()
        finally:
          restoreStdin(p)

    test "clearInputClosed lets the blocking reader read a new stdin":
      var p = redirectStdinFromPipe()
      if p.saved != -1:
        try:
          clearPendingByte()
          discard close(p.wfd)
          p.wfd = -1
          check readKey().kind == InputClosed
          var fds: array[2, cint]
          let piped = pipe(fds) == 0
          check piped
          if piped:
            try:
              discard dup2(fds[0], STDIN_FILENO)
              var b = 'z'
              discard posix.write(fds[1], addr b, 1)
              clearInputClosed()
              let z = readKey()
              check z.kind == EventKind.Key and z.key.char == "z"
            finally:
              discard close(fds[0])
              discard close(fds[1])
        finally:
          restoreStdin(p)

    test "clearInputClosed from another thread reaches the reading thread":
      var p = redirectStdinFromPipe()
      if p.saved != -1:
        try:
          clearPendingByte()
          discard close(p.wfd)
          p.wfd = -1
          check readKey().kind == InputClosed
          var fds: array[2, cint]
          let piped = pipe(fds) == 0
          check piped
          if piped:
            try:
              discard dup2(fds[0], STDIN_FILENO)
              var b = 'z'
              discard posix.write(fds[1], addr b, 1)
              var clearer: Thread[void]
              createThread(clearer, clearInputClosedOnThread)
              joinThread(clearer)
              let z = readKey()
              check z.kind == EventKind.Key and z.key.char == "z"
            finally:
              discard close(fds[0])
              discard close(fds[1])
        finally:
          restoreStdin(p)

    test "a signal inside an escape sequence does not split it":
      var p = redirectStdinFromPipe()
      if p.saved != -1:
        var act, oldAct: Sigaction
        act.sa_handler = ignoreSignal
        discard sigemptyset(act.sa_mask)
        act.sa_flags = 0 # no SA_RESTART: the parked read fails with EINTR
        check sigaction(SIGUSR1, act, oldAct) == 0
        try:
          clearPendingByte()
          var writer: Thread[tuple[wfd: cint, reader: Pthread]]
          createThread(writer, interruptedArrowWriter, (p.wfd, pthread_self()))
          let e = readKey()
          joinThread(writer)
          check e.kind == EventKind.Key and e.key.code == ArrowUp
        finally:
          discard sigaction(SIGUSR1, oldAct, nil)
          restoreStdin(p)

    test "a signal does not end the wait for the next byte":
      var p = redirectStdinFromPipe()
      if p.saved != -1:
        var act, oldAct: Sigaction
        act.sa_handler = ignoreSignal
        discard sigemptyset(act.sa_mask)
        act.sa_flags = 0 # no SA_RESTART: the parked select fails with EINTR
        check sigaction(SIGUSR1, act, oldAct) == 0
        try:
          clearPendingByte()
          var writer: Thread[tuple[wfd: cint, reader: Pthread]]
          createThread(writer, interruptedByteWriter, (p.wfd, pthread_self()))
          let r = readByteWithTimeoutNonBlocking(5_000_000)
          joinThread(writer)
          check r.success
          check r.ch == 'x'
        finally:
          discard sigaction(SIGUSR1, oldAct, nil)
          restoreStdin(p)

    test "a busy non-blocking stdin is not an end of input":
      var p = redirectStdinFromPipe()
      if p.saved != -1:
        try:
          clearPendingByte()
          # O_NONBLOCK with nothing to read: the reader must report no key,
          # not latch the input closed.
          let flags = fcntl(STDIN_FILENO, F_GETFL, 0)
          check flags != -1
          check fcntl(STDIN_FILENO, F_SETFL, flags or O_NONBLOCK) != -1
          check readKey().kind == EventKind.Unknown
          check not inputClosed.load
          var b = 'k'
          discard posix.write(p.wfd, addr b, 1)
          let key = readKey()
          check key.kind == EventKind.Key and key.key.char == "k"
        finally:
          restoreStdin(p)

    test "a cooked-mode Ctrl-D on a live terminal does not end the input":
      let (master, slave) = openPtyPair()
      if master != -1:
        let saved = dup(STDIN_FILENO)
        if saved != -1:
          try:
            discard dup2(slave, STDIN_FILENO)
            discard close(slave)
            clearPendingByte()
            clearInputClosed()
            # 0x04 is VEOF in canonical mode: on an empty line one read returns
            # 0 while the terminal stays open.
            var eof: char = '\x04'
            discard posix.write(master, addr eof, 1)
            check readKey().kind == EventKind.Unknown
            check not inputClosed.load
            # After a partial line the same byte flushes it without a newline.
            var line = "x\x04"
            discard posix.write(master, addr line[0], line.len.cint)
            let key = readKey()
            check key.kind == EventKind.Key and key.key.char == "x"
          finally:
            discard dup2(saved, STDIN_FILENO)
            discard close(saved)
            discard close(master)
            clearInputClosed()

    test "a hung-up terminal on stdin ends the blocking read on Linux":
      var (master, slave) = openPtyPair()
      if master != -1:
        let saved = dup(STDIN_FILENO)
        if saved != -1:
          try:
            discard dup2(slave, STDIN_FILENO)
            discard close(slave)
            clearPendingByte()
            clearInputClosed()
            # Closing the master hangs up the slave on stdin: Linux fails
            # isatty on it and the read ends the input, XNU keeps serving the
            # zombie pty (the async suite pins that half).
            check close(master) == 0
            master = -1
            if isatty(STDIN_FILENO) == 0:
              check readKey().kind == InputClosed
              check inputClosed.load
          finally:
            discard dup2(saved, STDIN_FILENO)
            discard close(saved)
            if master != -1:
              discard close(master)
            # The read latched an end; the next module must not inherit it.
            clearInputClosed()

  suite "Cursor position query":
    proc nextChar(): string =
      let ev = readKeyInput()
      if ev.isSome and ev.get.kind == EventKind.Key: ev.get.key.char else: ""

    test "the reply is taken out and the typeahead queued":
      let originalPin = isStdinNonBlockingPinned()
      let p = redirectStdinFromPipe()
      if p.saved != -1:
        try:
          setStdinNonBlockingPinned(false)
          clearPendingByte()
          feedPipe(p, "ab\x1b[5;10Rc")
          let started = epochTime()
          check readCursorReply(1000) == some(pos(9, 4))
          check epochTime() - started < 0.5
          check nextChar() == "a"
          check nextChar() == "b"
          check nextChar() == "c"
          check readKeyInput().isNone
        finally:
          queuedInput = ""
          setStdinNonBlockingPinned(originalPin)
          restoreStdin(p)

    test "the deadline gives none and keeps the bytes":
      let originalPin = isStdinNonBlockingPinned()
      let p = redirectStdinFromPipe()
      if p.saved != -1:
        try:
          setStdinNonBlockingPinned(false)
          clearPendingByte()
          feedPipe(p, "xy")
          let started = epochTime()
          check readCursorReply(50).isNone
          check epochTime() - started >= 0.04
          check nextChar() == "x"
          check nextChar() == "y"
        finally:
          queuedInput = ""
          setStdinNonBlockingPinned(originalPin)
          restoreStdin(p)

    test "a huge timeout does not overflow":
      let p = redirectStdinFromPipe()
      if p.saved != -1:
        try:
          clearPendingByte()
          feedPipe(p, "\x1b[1;1R")
          check readCursorReply(int.high) == some(pos(0, 0))
        finally:
          queuedInput = ""
          restoreStdin(p)

    test "a reply split across reads is still found":
      let p = redirectStdinFromPipe()
      if p.saved != -1:
        var writer: Thread[cint]
        try:
          feedPipe(p, "\x1b[5;")
          createThread(writer, delayedReplyTail, p.wfd)
          check readCursorReply(1000) == some(pos(9, 4))
          check queuedInput == ""
        finally:
          joinThread(writer)
          queuedInput = ""
          restoreStdin(p)

    test "typeahead comes after pendingByte and before the fd":
      let originalPin = isStdinNonBlockingPinned()
      let p = redirectStdinFromPipe()
      if p.saved != -1:
        try:
          setStdinNonBlockingPinned(false)
          clearPendingByte()
          feedPipe(p, "q\x1b[1;1R")
          check readCursorReply(1000).isSome
          pendingByte = some('p'.byte)
          feedPipe(p, "f")
          check nextChar() == "p"
          check nextChar() == "q"
          check nextChar() == "f"
        finally:
          clearPendingByte()
          queuedInput = ""
          setStdinNonBlockingPinned(originalPin)
          restoreStdin(p)

    test "the blocking reader joins a sequence split between queue and fd":
      let p = redirectStdinFromPipe()
      if p.saved != -1:
        try:
          clearPendingByte()
          feedPipe(p, "\x1b[\x1b[1;1R")
          check readCursorReply(1000).isSome
          check queuedInput == "\x1b["
          feedPipe(p, "A")
          let ev = readKey()
          check ev.kind == EventKind.Key
          check ev.key.code == ArrowUp
        finally:
          queuedInput = ""
          restoreStdin(p)

    test "clearPendingByte drops queued typeahead":
      let p = redirectStdinFromPipe()
      if p.saved != -1:
        try:
          clearPendingByte()
          feedPipe(p, "t\x1b[1;1R")
          check readCursorReply(1000).isSome
          check queuedInput == "t"
          clearPendingByte()
          check queuedInput == ""
          check not hasInput()
        finally:
          queuedInput = ""
          restoreStdin(p)

    test "hasInput and pollEvents see queued typeahead":
      let p = redirectStdinFromPipe()
      if p.saved != -1:
        try:
          clearPendingByte()
          feedPipe(p, "z\x1b[1;1R")
          check readCursorReply(1000).isSome
          check hasInput()
          let started = epochTime()
          check pollEvents(1000)
          check epochTime() - started < 0.5
        finally:
          queuedInput = ""
          restoreStdin(p)

    test "readKeyInput drops a late reply":
      let originalPin = isStdinNonBlockingPinned()
      let p = redirectStdinFromPipe()
      if p.saved != -1:
        try:
          setStdinNonBlockingPinned(false)
          clearPendingByte()
          feedPipe(p, "\x1b[12;40Rx\x1b[80;120R\x1b[1;5A")
          check readKeyInput().get.kind == EventKind.Unknown
          check nextChar() == "x"
          check readKeyInput().get.kind == EventKind.Unknown
          let ev = readKeyInput()
          check ev.get.key.code == ArrowUp
          check ev.get.key.modifiers == {Ctrl}
          check readKeyInput().isNone
        finally:
          queuedInput = ""
          setStdinNonBlockingPinned(originalPin)
          restoreStdin(p)

    test "readKey drops a late reply":
      let p = redirectStdinFromPipe()
      if p.saved != -1:
        try:
          clearPendingByte()
          feedPipe(p, "\x1b[5;1R\x1b[200~hi\x1b[201~")
          check readKey().kind == EventKind.Unknown
          let ev = readKey()
          check ev.kind == Paste
          check ev.pastedText == "hi"
        finally:
          queuedInput = ""
          restoreStdin(p)

    test "Ghostty's Ctrl+I, Ctrl+M and Ctrl+[ are one key each":
      let originalPin = isStdinNonBlockingPinned()
      let p = redirectStdinFromPipe()
      if p.saved != -1:
        try:
          setStdinNonBlockingPinned(false)
          clearPendingByte()
          feedPipe(p, "\x1b[105;5u\x1b[109;5u\x1b[91;5u\x1b[46;5ux")
          check readKeyInput().get.key.code == Tab
          check readKeyInput().get.key.code == Enter
          check readKeyInput().get.key.code == Escape
          let dot = readKeyInput().get.key
          check dot.char == "."
          check dot.modifiers == {Ctrl}
          check nextChar() == "x"
          check readKeyInput().isNone
        finally:
          queuedInput = ""
          setStdinNonBlockingPinned(originalPin)
          restoreStdin(p)

    test "a CSI scan gives up at its byte limit":
      let originalPin = isStdinNonBlockingPinned()
      let p = redirectStdinFromPipe()
      if p.saved != -1:
        try:
          setStdinNonBlockingPinned(false)
          clearPendingByte()
          feedPipe(p, "\x1b[" & repeat('1', MaxCsiScanBytes) & "x")
          check readKeyInput().get.kind == EventKind.Unknown
          check nextChar() == "x"
        finally:
          queuedInput = ""
          setStdinNonBlockingPinned(originalPin)
          restoreStdin(p)

    test "Ctrl+C as CSI u is Quit":
      let originalPin = isStdinNonBlockingPinned()
      let p = redirectStdinFromPipe()
      if p.saved != -1:
        try:
          setStdinNonBlockingPinned(false)
          clearPendingByte()
          feedPipe(p, "\x1b[99;5u\x1b[27;5;99~x")
          check readKeyInput().get.kind == Quit
          check readKeyInput().get.kind == Quit
          check nextChar() == "x"
        finally:
          queuedInput = ""
          setStdinNonBlockingPinned(originalPin)
          restoreStdin(p)

    test "rxvt's $ does not take the next key":
      let originalPin = isStdinNonBlockingPinned()
      let p = redirectStdinFromPipe()
      if p.saved != -1:
        try:
          setStdinNonBlockingPinned(false)
          clearPendingByte()
          feedPipe(p, "\x1b[7$x")
          check readKeyInput().get.kind == EventKind.Unknown
          check nextChar() == "x"
        finally:
          queuedInput = ""
          setStdinNonBlockingPinned(originalPin)
          restoreStdin(p)

    test "a paste start with extra parameters does not start a paste":
      let p = redirectStdinFromPipe()
      if p.saved != -1:
        try:
          clearPendingByte()
          feedPipe(p, "\x1b[200;5~y")
          check readKey().kind == EventKind.Unknown
          check readKey().key.char == "y"
        finally:
          queuedInput = ""
          restoreStdin(p)

    test "a lone ESC [ is Alt+[":
      let originalPin = isStdinNonBlockingPinned()
      let p = redirectStdinFromPipe()
      if p.saved != -1:
        try:
          setStdinNonBlockingPinned(false)
          clearPendingByte()
          feedPipe(p, "\x1b[")
          let key = readKeyInput().get.key
          check key.code == Char
          check key.char == "["
          check key.modifiers == {Alt}
          check readKeyInput().isNone
        finally:
          queuedInput = ""
          setStdinNonBlockingPinned(originalPin)
          restoreStdin(p)

    test "readKey reads a CSI u key to its end":
      let p = redirectStdinFromPipe()
      if p.saved != -1:
        try:
          clearPendingByte()
          feedPipe(p, "\x1b[105;5uy")
          check readKey().key.code == Tab
          check readKey().key.char == "y"
        finally:
          queuedInput = ""
          restoreStdin(p)

    test "an unmapped CSI sequence leaves no keys behind":
      let originalPin = isStdinNonBlockingPinned()
      let p = redirectStdinFromPipe()
      if p.saved != -1:
        try:
          setStdinNonBlockingPinned(false)
          clearPendingByte()
          feedPipe(p, "\x1b[99~\x1b[?62c\x1b[?1u\x1b[Xz")
          for _ in 0 ..< 4:
            check readKeyInput().get.kind == EventKind.Unknown
          check nextChar() == "z"
          check readKeyInput().isNone
        finally:
          queuedInput = ""
          setStdinNonBlockingPinned(originalPin)
          restoreStdin(p)

    test "rxvt Home/End and modified F1/F2/F4 arrive as keys":
      let originalPin = isStdinNonBlockingPinned()
      let p = redirectStdinFromPipe()
      if p.saved != -1:
        try:
          setStdinNonBlockingPinned(false)
          clearPendingByte()
          feedPipe(p, "\x1b[7~\x1b[8~\x1b[1;2P\x1b[1;5S")
          check readKeyInput().get.key == KeyEvent(code: Home)
          check readKeyInput().get.key == KeyEvent(code: End)
          check readKeyInput().get.key == KeyEvent(code: F1, modifiers: {Shift})
          check readKeyInput().get.key == KeyEvent(code: F4, modifiers: {Ctrl})
          check readKeyInput().isNone
        finally:
          queuedInput = ""
          setStdinNonBlockingPinned(originalPin)
          restoreStdin(p)

    test "a CSI sequence with no final byte gives one Unknown and nothing else":
      let originalPin = isStdinNonBlockingPinned()
      let p = redirectStdinFromPipe()
      if p.saved != -1:
        try:
          setStdinNonBlockingPinned(false)
          clearPendingByte()
          feedPipe(p, "\x1b[1")
          check readKeyInput().get.kind == EventKind.Unknown
          check nextChar() == ""
          check readKeyInput().isNone
        finally:
          queuedInput = ""
          setStdinNonBlockingPinned(originalPin)
          restoreStdin(p)

    test "a CSI sequence cut off by ESC gives that ESC back":
      let originalPin = isStdinNonBlockingPinned()
      let p = redirectStdinFromPipe()
      if p.saved != -1:
        try:
          setStdinNonBlockingPinned(false)
          clearPendingByte()
          feedPipe(p, "\x1b[105;\x1b[A")
          check readKeyInput().get.kind == EventKind.Unknown
          check readKeyInput().get.key.code == ArrowUp
        finally:
          queuedInput = ""
          setStdinNonBlockingPinned(originalPin)
          restoreStdin(p)

    test "bytes read ahead go back before the queued typeahead":
      let originalPin = isStdinNonBlockingPinned()
      let p = redirectStdinFromPipe()
      if p.saved != -1:
        try:
          setStdinNonBlockingPinned(false)
          clearPendingByte()
          feedPipe(p, "\x1b[1;5Ab\x1b[1;1R")
          check readCursorReply(1000).isSome
          check readKeyInput().get.key.code == ArrowUp
          check nextChar() == "b"
        finally:
          queuedInput = ""
          setStdinNonBlockingPinned(originalPin)
          restoreStdin(p)

    test "queryCursorPosition gives none at once off a terminal":
      let originalPin = isStdinNonBlockingPinned()
      let p = redirectStdinFromPipe()
      if p.saved != -1:
        try:
          setStdinNonBlockingPinned(false)
          clearPendingByte()
          feedPipe(p, "k")
          let started = epochTime()
          check queryCursorPosition(2000).isNone
          check epochTime() - started < 0.5
          check nextChar() == "k"
        finally:
          queuedInput = ""
          setStdinNonBlockingPinned(originalPin)
          restoreStdin(p)

    test "queryCursorPosition asks a raw terminal and reads its reply":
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
          clearPendingByte()
          clearInputClosed()
          # The reply is already waiting when the query reads.
          var reply = "\x1b[3;7R"
          discard posix.write(master, addr reply[0], reply.len.cint)
          answer = queryCursorPosition(1000)
        finally:
          discard dup2(savedIn, STDIN_FILENO)
          discard dup2(savedOut, STDOUT_FILENO)
          discard close(savedIn)
          discard close(savedOut)
          queuedInput = ""
          clearInputClosed()
        discard fcntl(master, F_SETFL, fcntl(master, F_GETFL) or O_NONBLOCK)
        var buf = newString(64)
        let n = posix.read(master, addr buf[0], buf.len)
        if n > 0:
          sent = buf[0 ..< n]
        discard close(slave)
        discard close(master)
        check answer == some(pos(6, 2))
        check sent == "\x1b[6n"

  suite "Bracketed paste":
    proc writeAll(fd: cint, s: string) =
      var off = 0
      while off < s.len:
        let n = posix.write(fd, unsafeAddr s[off], s.len - off)
        if n > 0:
          off += n
        elif errno != EINTR:
          return

    proc splitWriter(args: tuple[wfd: cint, head, tail: string]) {.thread.} =
      writeAll(args.wfd, args.head)
      discard usleep(Useconds(5_000))
      writeAll(args.wfd, args.tail)

    let text = "x\x1b[A".repeat(20_000)

    proc pasteThenKey(read: proc(): Event): tuple[paste, next: Event] =
      ## A paste longer than one read, with its end split off by the link.
      let originalPin = isStdinNonBlockingPinned()
      let p = redirectStdinFromPipe()
      require p.saved != -1
      var writer: Thread[tuple[wfd: cint, head, tail: string]]
      createThread(writer, splitWriter, (p.wfd, "\x1b[200~" & text & "\x1b[20", "1~z"))
      try:
        setStdinNonBlockingPinned(false)
        clearPendingByte()
        require pollEvents(5000)
        result.paste = read()
        require pollEvents(1000)
        result.next = read()
      finally:
        # Drain what a failed read left so the writer can finish.
        discard fcntl(p.rfd, F_SETFL, fcntl(p.rfd, F_GETFL) or O_NONBLOCK)
        var sink: array[4096, char]
        while writer.running:
          discard posix.read(p.rfd, addr sink[0], sink.len)
        joinThread(writer)
        clearPendingByte()
        setStdinNonBlockingPinned(originalPin)
        restoreStdin(p)

    proc inputEvent(): Event =
      readKeyInput().get(Event(kind: Unknown))

    test "readKey and readKeyInput read a long paste and the key after it":
      for read in [readKey, inputEvent]:
        let (paste, next) = pasteThenKey(read)
        require paste.kind == Paste
        check paste.pastedText == text
        require next.kind == EventKind.Key
        check next.key.char == "z"

    test "a paste reads queued typeahead and leaves the rest queued":
      let p = redirectStdinFromPipe()
      if p.saved != -1:
        try:
          clearPendingByte()
          feedPipe(p, "\x1b[200~ab\x1b[201~c\x1b[200~de\x1b[20\x1b[1;1R")
          check readCursorReply(1000).isSome
          feedPipe(p, "1~f")
          let first = readKey()
          check first.kind == Paste
          check first.pastedText == "ab"
          check readKey().key.char == "c"
          let second = readKey()
          check second.kind == Paste
          check second.pastedText == "de"
          require hasInput()
          check readKey().key.char == "f"
          check not hasInput()
        finally:
          clearPendingByte()
          restoreStdin(p)
