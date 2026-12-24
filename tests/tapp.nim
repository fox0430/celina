## Tests for App core functionality

import std/[unittest, options, monotimes, times, strutils, importutils]

import ../celina
import ../celina/core/app {.all.}
import ../celina/core/terminal {.all.}
import ../celina/core/tick_common
from ../celina/core/buffer as core_buffer import nil
from ../celina/core/screen_state import originRow
from ../celina/core/terminal_common import makeResetAndClearBelowSeq

when defined(posix):
  import std/posix
  import ./stdout_capture

# Legacy `bool`-returning handler overloads are exercised below to
# verify backward compatibility; silence their Deprecated warnings.
{.push warning[Deprecated]: off.}

suite "Module exports":
  test "renderer-only buffer procs are not exported":
    var text = ""
    let buffer = newBuffer(1, 1)
    check compiles(buffer[0, 0])
    check not compiles(buffer.cellAt(0, 0))
    check not compiles(text.addSanitizedCellSymbol("a"))
    # The same calls must exist in the module, or a rename would hide a leak.
    check compiles(core_buffer.cellAt(buffer, 0, 0))
    check compiles(core_buffer.addSanitizedCellSymbol(text, "a"))

suite "App Creation and Configuration":
  test "newApp with default config":
    let app = newApp()
    check app.getTargetFps() == 60
    check app.getWindowCount() == 0

  test "newApp with custom config":
    let config = AppConfig(
      title: "Test App",
      alternateScreen: false,
      mouseCapture: true,
      rawMode: false,
      windowMode: false,
      targetFps: 30,
    )
    let app = newApp(config)
    check app.getTargetFps() == 30

  test "newApp with window mode enabled":
    let config = AppConfig(windowMode: true)
    let app = newApp(config)
    check app.getWindowCount() == 0

suite "installDefaultCrashGuard":
  # `setControlCHook` is process-global with no `unset` counterpart, so
  # these tests intentionally leak the hook into the test runner. The
  # hook itself is a no-op until SIGINT arrives.

  test "newApp does not register a crash guard":
    # Construction must not touch the global slot; the registration is
    # explicit via `installDefaultCrashGuard`.
    let beforeGuard = crashGuardApp
    discard newApp()
    check crashGuardApp == beforeGuard

  test "installDefaultCrashGuard sets crashGuardApp":
    let app = newApp()
    installDefaultCrashGuard(app)
    check crashGuardApp == app

  test "installDefaultCrashGuard replaces the active reference":
    let app1 = newApp()
    let app2 = newApp()
    installDefaultCrashGuard(app1)
    check crashGuardApp == app1
    installDefaultCrashGuard(app2)
    check crashGuardApp == app2

suite "App Event and Render Handlers":
  test "onEvent sets event handler":
    let app = newApp()
    var handlerCalled = false

    app.onEvent proc(event: Event): bool =
      handlerCalled = true
      return true

    # Handler is set but not called until run
    check handlerCalled == false

  test "onEvent(nil) resets handler":
    let app = newApp()
    app.onEvent proc(event: Event, app: App): bool =
      return false # legacy bool: false maps to erQuit

    check app.dispatchEvent(Event(kind: Resize)) == erQuit

    let nilHandler: proc(event: Event, app: App): bool = nil
    app.onEvent(nilHandler)
    check app.dispatchEvent(Event(kind: Resize)) == erContinue

  test "onEvent(nil) resets simple-form handler":
    let app = newApp()
    app.onEvent proc(event: Event): bool =
      return false

    check app.dispatchEvent(Event(kind: Resize)) == erQuit

    let nilHandler: proc(event: Event): bool = nil
    app.onEvent(nilHandler)
    check app.dispatchEvent(Event(kind: Resize)) == erContinue

  test "onRender sets render handler":
    let app = newApp()
    var handlerCalled = false

    app.onRender proc(buffer: var Buffer) =
      handlerCalled = true

    # Handler is set but not called until run
    check handlerCalled == false

  test "onRender with App context sets render handler":
    let app = newApp()
    var handlerCalled = false
    var receivedApp: App

    app.onRender proc(buffer: var Buffer, app: App) =
      handlerCalled = true
      receivedApp = app

    # Handler is set but not called until run
    check handlerCalled == false

  test "onRender overloads are mutually exclusive":
    let app = newApp()
    var simpleCalled = false
    var appCalled = false

    # Set simple handler first
    app.onRender proc(buffer: var Buffer) =
      simpleCalled = true

    app.dispatchRender()
    check simpleCalled == true
    check appCalled == false

    # Setting App-context handler should clear simple handler
    simpleCalled = false
    app.onRender proc(buffer: var Buffer, app: App) =
      appCalled = true

    app.dispatchRender()
    check simpleCalled == false
    check appCalled == true

    # Setting simple handler again should clear App-context handler
    appCalled = false
    app.onRender proc(buffer: var Buffer) =
      simpleCalled = true

    app.dispatchRender()
    check simpleCalled == true
    check appCalled == false

  test "onRender(nil) resets handler":
    let app = newApp()
    var called = false
    app.onRender proc(buffer: var Buffer, app: App) =
      called = true

    app.dispatchRender()
    check called == true

    called = false
    let nilHandler: proc(buffer: var Buffer, app: App) = nil
    app.onRender(nilHandler)
    app.dispatchRender()
    check called == false

  test "onRender(nil) resets simple-form handler":
    let app = newApp()
    var called = false
    app.onRender proc(buffer: var Buffer) =
      called = true

    app.dispatchRender()
    check called == true

    called = false
    let nilHandler: proc(buffer: var Buffer) = nil
    app.onRender(nilHandler)
    app.dispatchRender()
    check called == false

  test "onTick sets tick handler":
    let app = newApp()
    var handlerCalled = false

    app.onTick proc(): TickResult =
      handlerCalled = true
      return trContinue

    # Handler is set but not called until run
    check handlerCalled == false

  test "onTick with App context sets tick handler":
    let app = newApp()
    var handlerCalled = false
    var receivedApp: App

    app.onTick proc(app: App): TickResult =
      handlerCalled = true
      receivedApp = app
      return trContinue

    # Handler is set but not called until run
    check handlerCalled == false

  test "onTick overloads are mutually exclusive":
    let app = newApp()
    var simpleCalled = false
    var appCalled = false

    # Set simple handler first
    app.onTick proc(): TickResult =
      simpleCalled = true
      return trContinue

    discard app.dispatchTick()
    check simpleCalled == true
    check appCalled == false

    # Setting App-context handler should clear simple handler
    simpleCalled = false
    app.onTick proc(app: App): TickResult =
      appCalled = true
      return trContinue

    discard app.dispatchTick()
    check simpleCalled == false
    check appCalled == true

    # Setting simple handler again should clear App-context handler
    appCalled = false
    app.onTick proc(): TickResult =
      simpleCalled = true
      return trContinue

    discard app.dispatchTick()
    check simpleCalled == true
    check appCalled == false

  test "onTick(nil) resets handler":
    let app = newApp()
    app.onTick proc(app: App): TickResult =
      return trQuit

    check app.dispatchTick() == trQuit

    let nilHandler: proc(app: App): TickResult = nil
    app.onTick(nilHandler)
    check app.dispatchTick() == trContinue

  test "onTick(nil) resets simple-form handler":
    let app = newApp()
    app.onTick proc(): TickResult =
      return trQuit

    check app.dispatchTick() == trQuit

    let nilHandler: proc(): TickResult = nil
    app.onTick(nilHandler)
    check app.dispatchTick() == trContinue

  test "onTick legacy bool handler maps false -> trQuit":
    {.push warning[Deprecated]: off.}
    let app = newApp()
    app.onTick proc(): bool =
      return false
    check app.dispatchTick() == trQuit

    app.onTick proc(app: App): bool =
      return true
    check app.dispatchTick() == trContinue
    {.pop.}

suite "App FPS Control":
  test "setTargetFps changes target FPS":
    let app = newApp()
    check app.getTargetFps() == 60

    app.setTargetFps(30)
    check app.getTargetFps() == 30

    app.setTargetFps(120)
    check app.getTargetFps() == 120

  test "getCurrentFps initially zero":
    let app = newApp()
    # FPS is 0 before any frames are rendered
    check app.getCurrentFps() >= 0.0

  test "setTargetFps with zero or negative raises error":
    let app = newApp()

    # FPS must be between 1 and 240, so invalid values should raise ValueError
    expect ValueError:
      app.setTargetFps(0)

    expect ValueError:
      app.setTargetFps(-10)

    expect ValueError:
      app.setTargetFps(250) # Above maximum

suite "App Cursor Control":
  test "setCursorPosition with coordinates":
    let app = newApp()
    app.setCursorPosition(10, 5)
    let (x, y) = app.getCursorPosition()
    check x == 10
    check y == 5

  test "setCursorPosition with Position type":
    let app = newApp()
    let position = pos(15, 20)
    app.setCursorPosition(position)
    let (x, y) = app.getCursorPosition()
    check x == 15
    check y == 20

  test "showCursorAt with coordinates":
    let app = newApp()
    app.showCursorAt(5, 10)
    let (x, y) = app.getCursorPosition()
    check x == 5
    check y == 10
    check app.isCursorVisible() == true

  test "showCursorAt with Position type":
    let app = newApp()
    let position = pos(8, 12)
    app.showCursorAt(position)
    let (x, y) = app.getCursorPosition()
    check x == 8
    check y == 12
    check app.isCursorVisible() == true

  test "showCursor makes cursor visible":
    let app = newApp()
    app.hideCursor()
    check app.isCursorVisible() == false
    app.showCursor()
    check app.isCursorVisible() == true

  test "hideCursor makes cursor invisible":
    let app = newApp()
    app.showCursor()
    check app.isCursorVisible() == true
    app.hideCursor()
    check app.isCursorVisible() == false

  test "setCursorStyle sets cursor style":
    let app = newApp()
    app.setCursorStyle(CursorStyle.SteadyBlock)
    check app.getCursorStyle() == CursorStyle.SteadyBlock

    app.setCursorStyle(CursorStyle.SteadyUnderline)
    check app.getCursorStyle() == CursorStyle.SteadyUnderline

    app.setCursorStyle(CursorStyle.SteadyBar)
    check app.getCursorStyle() == CursorStyle.SteadyBar

  test "moveCursorBy moves cursor relatively":
    let app = newApp()
    app.setCursorPosition(10, 10)

    app.moveCursorBy(5, 3)
    let (x1, y1) = app.getCursorPosition()
    check x1 == 15
    check y1 == 13

    app.moveCursorBy(-2, -1)
    let (x2, y2) = app.getCursorPosition()
    check x2 == 13
    check y2 == 12

  test "resetCursor resets to default state":
    let app = newApp()
    app.setCursorPosition(50, 50)
    app.setCursorStyle(CursorStyle.SteadyUnderline)
    app.hideCursor()

    app.resetCursor()

    # After reset, cursor should be at origin with default style
    let (x, y) = app.getCursorPosition()
    check x == -1 # Reset position is unset (-1)
    check y == -1
    check app.getCursorStyle() == CursorStyle.Default

suite "App Window Management":
  test "enableWindowMode enables window management":
    let app = newApp()
    check app.getWindowCount() == 0

    app.enableWindowMode()
    # Window mode enabled, still no windows
    check app.getWindowCount() == 0

  test "addWindow adds window and returns ID":
    let app = newApp()
    app.enableWindowMode()

    let window = newWindow(rect(10, 10, 30, 15), "Test Window")
    let windowId = app.addWindow(window)

    check windowId.int > 0
    check app.getWindowCount() == 1

  test "addWindow auto-enables window mode":
    let app = newApp() # windowMode = false

    let window = newWindow(rect(10, 10, 30, 15), "Test Window")
    let windowId = app.addWindow(window)

    check windowId.int > 0
    check app.getWindowCount() == 1

  test "removeWindow removes window":
    let app = newApp()
    app.enableWindowMode()

    let window = newWindow(rect(10, 10, 30, 15), "Test Window")
    let windowId = app.addWindow(window)

    check app.getWindowCount() == 1

    check app.removeWindow(windowId) == true
    check app.getWindowCount() == 0

  test "getWindow retrieves window by ID":
    let app = newApp()
    app.enableWindowMode()

    let window = newWindow(rect(10, 10, 30, 15), "Test Window")
    let windowId = app.addWindow(window)

    let retrievedOpt = app.getWindow(windowId)
    check retrievedOpt.isSome()
    check retrievedOpt.get().title == "Test Window"

  test "getWindow with invalid ID returns none":
    let app = newApp()
    app.enableWindowMode()

    let windowOpt = app.getWindow(WindowId(999))
    check windowOpt.isNone()

  test "focusWindow focuses window":
    let app = newApp()
    app.enableWindowMode()

    let window1 = newWindow(rect(10, 10, 30, 15), "Window 1")
    let window2 = newWindow(rect(20, 20, 25, 12), "Window 2")

    let id1 = app.addWindow(window1)
    discard app.addWindow(window2)

    # Focus first window
    check app.focusWindow(id1) == true

    let focusedOpt = app.getFocusedWindow()
    check focusedOpt.isSome()
    check focusedOpt.get().id == id1

  test "getFocusedWindow returns last added window":
    let app = newApp()
    app.enableWindowMode()

    let window1 = newWindow(rect(10, 10, 30, 15), "Window 1")
    let window2 = newWindow(rect(20, 20, 25, 12), "Window 2")

    discard app.addWindow(window1)
    let id2 = app.addWindow(window2)

    let focusedOpt = app.getFocusedWindow()
    check focusedOpt.isSome()
    check focusedOpt.get().id == id2

  test "focusWindow with invalid ID returns false":
    let app = newApp()
    app.enableWindowMode()

    let window = newWindow(rect(10, 10, 30, 15), "Test")
    discard app.addWindow(window)

    check app.focusWindow(WindowId(999)) == false

  test "removeWindow with invalid ID returns false":
    let app = newApp()
    app.enableWindowMode()

    let window = newWindow(rect(10, 10, 30, 15), "Test")
    discard app.addWindow(window)

    check app.removeWindow(WindowId(999)) == false
    check app.getWindowCount() == 1

  test "focusWindow with no window mode returns false":
    let app = newApp()
    check app.focusWindow(WindowId(1)) == false

  test "removeWindow with no window mode returns false":
    let app = newApp()
    check app.removeWindow(WindowId(1)) == false

  test "getWindows returns all windows":
    let app = newApp()
    app.enableWindowMode()

    check app.getWindows().len == 0

    let window1 = newWindow(rect(10, 10, 30, 15), "Window 1")
    let window2 = newWindow(rect(20, 20, 25, 12), "Window 2")

    let id1 = app.addWindow(window1)
    let id2 = app.addWindow(window2)

    let windows = app.getWindows()
    check windows.len == 2
    check windows[0].id == id1
    check windows[1].id == id2

suite "App Suspend/Resume":
  test "isSuspended initially false":
    let app = newApp()
    check app.isSuspended() == false

  test "onEvent with App context":
    let app = newApp()
    var handlerCalled = false
    var receivedApp: App

    app.onEvent proc(event: Event, app: App): bool =
      handlerCalled = true
      receivedApp = app
      return true

    # Handler is set but not called until run
    check handlerCalled == false

suite "App Integration Tests":
  test "quit sets shouldQuit flag":
    let app = newApp()
    app.quit()
    # Application should be marked for quitting
    # (Cannot test run loop without actual terminal)

  test "multiple window operations":
    let app = newApp()
    app.enableWindowMode()

    let window1 = newWindow(rect(10, 10, 30, 15), "Window 1")
    let window2 = newWindow(rect(20, 20, 25, 12), "Window 2")
    let window3 = newWindow(rect(5, 5, 20, 10), "Window 3")

    let id1 = app.addWindow(window1)
    let id2 = app.addWindow(window2)
    let id3 = app.addWindow(window3)

    check app.getWindowCount() == 3

    # Remove middle window
    check app.removeWindow(id2) == true
    check app.getWindowCount() == 2

    # Verify remaining windows
    check app.getWindow(id1).isSome()
    check app.getWindow(id2).isNone()
    check app.getWindow(id3).isSome()

  test "cursor operations persist across calls":
    let app = newApp()

    app.setCursorPosition(10, 20)
    app.setCursorStyle(CursorStyle.SteadyUnderline)
    app.showCursor()

    check app.getCursorPosition() == (10, 20)
    check app.getCursorStyle() == CursorStyle.SteadyUnderline
    check app.isCursorVisible() == true

    app.moveCursorBy(5, -3)
    check app.getCursorPosition() == (15, 17)

  test "window focus changes persist":
    let app = newApp()
    app.enableWindowMode()

    let window1 = newWindow(rect(10, 10, 30, 15), "Window 1")
    let window2 = newWindow(rect(20, 20, 25, 12), "Window 2")
    let window3 = newWindow(rect(5, 5, 20, 10), "Window 3")

    let id1 = app.addWindow(window1)
    let id2 = app.addWindow(window2)
    let id3 = app.addWindow(window3)

    # Last added should be focused
    check app.getFocusedWindowId().get() == id3

    # Change focus
    check app.focusWindow(id1) == true
    check app.getFocusedWindowId().get() == id1

    check app.focusWindow(id2) == true
    check app.getFocusedWindowId().get() == id2

suite "App State and Info":
  test "isRunning initially false":
    let app = newApp()
    check app.isRunning() == false

  test "getTerminalSize returns valid size":
    let app = newApp()
    let size = app.getTerminalSize()
    check size.width > 0
    check size.height > 0

  test "getConfig returns stored config":
    let config = AppConfig(title: "Test", targetFps: 45)
    let app = newApp(config)
    check app.getConfig().title == "Test"
    check app.getConfig().targetFps == 45

  test "getConfig returns default config when not specified":
    let app = newApp()
    let storedConfig = app.getConfig()
    check storedConfig.alternateScreen == DefaultAppConfig.alternateScreen
    check storedConfig.mouseCapture == DefaultAppConfig.mouseCapture
    check storedConfig.rawMode == DefaultAppConfig.rawMode
    check storedConfig.targetFps == DefaultAppConfig.targetFps

  test "getFrameCount initially zero":
    let app = newApp()
    check app.getFrameCount() == 0

  test "getLastFrameTime returns valid MonoTime":
    let app = newApp()
    let frameTime = app.getLastFrameTime()
    # MonoTime should be set to current time at creation
    let now = getMonoTime()
    # Check that the frame time is not too far in the past (within last second)
    check (now - frameTime).inMilliseconds < 1000

suite "App handleWindowEvent":
  test "handleWindowEvent with no window mode returns erContinue":
    let app = newApp()
    let event = Event(kind: Key)
    check app.handleWindowEvent(event) == erContinue

  test "handleWindowEvent with window mode enabled but no handlers":
    let config = AppConfig(windowMode: true)
    let app = newApp(config)
    let event = Event(kind: Key)
    # No window has handlers, so should return erContinue
    check app.handleWindowEvent(event) == erContinue

  test "handleWindowEvent with window that has key handler":
    let app = newApp()
    app.enableWindowMode()

    let window = newWindow(rect(10, 10, 30, 15), "Test Window")
    window.setKeyHandler(
      proc(w: Window, k: KeyEvent): bool =
        true
    )
    let windowId = app.addWindow(window)

    # Focus the window
    discard app.focusWindow(windowId)

    let event = Event(kind: Key)
    # Window has a key handler that returns true (consume), so erConsume
    check app.handleWindowEvent(event) == erConsume

  test "handleWindowEvent mouse event with window that has mouse handler":
    let app = newApp()
    app.enableWindowMode()

    let window = newWindow(rect(10, 10, 30, 15), "Test Window")
    window.setMouseHandler(
      proc(w: Window, m: MouseEvent): bool =
        true
    )
    discard app.addWindow(window)

    # Mouse event within window bounds
    let event = Event(kind: Mouse, mouse: MouseEvent(x: 15, y: 12))
    # Window has a mouse handler that returns true (consume), so erConsume
    check app.handleWindowEvent(event) == erConsume

  test "handleWindowEvent resize event routes to focused window":
    let app = newApp()
    app.enableWindowMode()

    let window = newWindow(rect(10, 10, 30, 15), "Test Window")
    let windowId = app.addWindow(window)

    # Focus the window
    discard app.focusWindow(windowId)

    let event = Event(kind: Resize)
    # Resize events are routed to focused window but window has no
    # event handler; resize is broadcast separately via dispatchResize.
    check app.handleWindowEvent(event) == erContinue

suite "App Application Timeout":
  test "applicationTimeout default is 0":
    let app = newApp()
    check app.getApplicationTimeout() == 0

  test "setApplicationTimeout and getApplicationTimeout":
    let app = newApp()
    app.setApplicationTimeout(500)
    check app.getApplicationTimeout() == 500

    app.setApplicationTimeout(0)
    check app.getApplicationTimeout() == 0

  test "setApplicationTimeout can update value multiple times":
    let app = newApp()
    app.setApplicationTimeout(100)
    check app.getApplicationTimeout() == 100

    app.setApplicationTimeout(200)
    check app.getApplicationTimeout() == 200

    app.setApplicationTimeout(0)
    check app.getApplicationTimeout() == 0

  test "onTimeout sets timeout handler":
    let app = newApp()
    var handlerCalled = false

    app.onTimeout proc(app: App): TickResult =
      handlerCalled = true
      return trContinue

    # Handler is set but not called until run
    check handlerCalled == false

  test "onTimeout with simple handler sets timeout handler":
    let app = newApp()
    var handlerCalled = false

    app.onTimeout proc(): TickResult =
      handlerCalled = true
      return trContinue

    # Handler is set but not called until run
    check handlerCalled == false

  test "onTimeout overloads are mutually exclusive":
    let app = newApp()
    var simpleCalled = false
    var appCalled = false

    # Set simple handler first
    app.onTimeout proc(): TickResult =
      simpleCalled = true
      return trContinue

    discard app.dispatchTimeout()
    check simpleCalled == true
    check appCalled == false

    # Setting App-context handler should clear simple handler
    simpleCalled = false
    app.onTimeout proc(app: App): TickResult =
      appCalled = true
      return trContinue

    discard app.dispatchTimeout()
    check simpleCalled == false
    check appCalled == true

    # Setting simple handler again should clear App-context handler
    appCalled = false
    app.onTimeout proc(): TickResult =
      simpleCalled = true
      return trContinue

    discard app.dispatchTimeout()
    check simpleCalled == true
    check appCalled == false

  test "onTimeout replaces previous handler":
    let app = newApp()
    var firstCalled = false
    var secondCalled = false

    app.onTimeout proc(app: App): TickResult =
      firstCalled = true
      return trContinue

    app.onTimeout proc(app: App): TickResult =
      secondCalled = true
      return trContinue

    # Both are set but neither called; second should have replaced first
    check firstCalled == false
    check secondCalled == false

  test "onTimeout(nil) resets handler":
    let app = newApp()
    app.onTimeout proc(app: App): TickResult =
      return trQuit

    check app.dispatchTimeout() == trQuit

    let nilHandler: proc(app: App): TickResult = nil
    app.onTimeout(nilHandler)
    check app.dispatchTimeout() == trContinue

  test "onTimeout(nil) resets simple-form handler":
    let app = newApp()
    app.onTimeout proc(): TickResult =
      return trQuit

    check app.dispatchTimeout() == trQuit

    let nilHandler: proc(): TickResult = nil
    app.onTimeout(nilHandler)
    check app.dispatchTimeout() == trContinue

  test "onTimeout handler can disable timeout by setting 0":
    let app = newApp()
    app.setApplicationTimeout(100)

    app.onTimeout proc(app: App): TickResult =
      app.setApplicationTimeout(0)
      return trContinue

    check app.getApplicationTimeout() == 100

  test "setApplicationTimeout does not affect handler registration":
    let app = newApp()
    var handlerSet = false

    app.onTimeout proc(app: App): TickResult =
      handlerSet = true
      return trContinue

    app.setApplicationTimeout(0)
    app.setApplicationTimeout(500)
    # Handler should still be registered regardless of timeout value changes
    check handlerSet == false
    check app.getApplicationTimeout() == 500

  test "onTimeout legacy bool handler maps false -> trQuit":
    {.push warning[Deprecated]: off.}
    let app = newApp()
    app.onTimeout proc(): bool =
      return false
    check app.dispatchTimeout() == trQuit

    app.onTimeout proc(app: App): bool =
      return true
    check app.dispatchTimeout() == trContinue
    {.pop.}

  when defined(posix):
    privateAccess(App)

    test "resume restarts the idle clock":
      # Returning from the suspended program counts as activity, so the
      # time spent suspended does not fire the timeout right after resume.
      let app = newApp()
      discard captureStdout(
        proc() =
          app.suspend()
      )
      app.timings.lastEventTime = getMonoTime() - initDuration(seconds = 10)
      let beforeResume = getMonoTime()
      discard captureStdout(
        proc() =
          app.resume()
      )
      check not app.isSuspended()
      check app.timings.lastEventTime >= beforeResume

    test "resume without suspend leaves the idle clock alone":
      let app = newApp()
      let idleSince = getMonoTime() - initDuration(seconds = 10)
      app.timings.lastEventTime = idleSince
      discard captureStdout(
        proc() =
          app.resume()
      )
      check app.timings.lastEventTime == idleSince

    test "A slow event handler does not use up the idle time":
      # The idle clock is stamped after the handler returns, so time spent in
      # the handler does not count as idle time.
      let app = newApp(AppConfig(alternateScreen: false, rawMode: false, targetFps: 60))
      app.setApplicationTimeout(100)
      app.onTimeout proc(): TickResult =
        trContinue
      var handlerReturnedAt: MonoTime
      app.onEvent proc(event: Event): EventResult =
        let busyUntil = getMonoTime() + initDuration(milliseconds = 20)
        while getMonoTime() < busyUntil:
          discard
        handlerReturnedAt = getMonoTime()
        erContinue
      proc tickOnce() =
        discard captureStdout(
          proc() =
            # Sync the resize state with the size seen while stdout is
            # redirected, or the tick reports a spurious resize.
            let size = getTerminalSizeOrDefault()
            app.state.resizeState = initResizeState(size.width, size.height)
            discard app.tick()
        )

      withStdinInput("a", tickOnce)
      check handlerReturnedAt != default(MonoTime)
      check app.timings.lastEventTime >= handlerReturnedAt

    test "A slow timeout handler does not use up the idle time":
      # Checked on the stamp itself rather than on a second tick, which
      # would depend on how fast the runner is.
      let app = newApp(AppConfig(alternateScreen: false, rawMode: false, targetFps: 60))
      app.setApplicationTimeout(150)
      var handlerReturnedAt: MonoTime
      var timeoutCalls = 0
      app.onTimeout proc(): TickResult =
        timeoutCalls.inc
        let busyUntil = getMonoTime() + initDuration(milliseconds = 20)
        while getMonoTime() < busyUntil:
          discard
        handlerReturnedAt = getMonoTime()
        trContinue
      app.timings.lastEventTime = getMonoTime() - initDuration(milliseconds = 300)
      proc tickOnce() =
        discard captureStdout(
          proc() =
            let size = getTerminalSizeOrDefault()
            app.state.resizeState = initResizeState(size.width, size.height)
            discard app.tick()
        )

      withStdinInput("", tickOnce)
      check handlerReturnedAt != default(MonoTime)
      check app.timings.lastEventTime >= handlerReturnedAt
      check timeoutCalls == 1

    test "A closed stdin reaches the global handler once":
      # A window that consumes every event must not hide the close. That the
      # poll then waits is checked on `pollEvents`: this loop rounds the frame
      # time down to whole ms, so its tick count is no measure of spinning.
      let app = newApp(
        AppConfig(
          alternateScreen: false, rawMode: false, targetFps: 60, windowMode: true
        )
      )
      let window = newWindow(rect(0, 0, 10, 5), "Swallow")
      window.setEventHandler proc(w: Window, e: Event): EventResult =
        erConsume
      discard app.addWindow(window)
      var closedEvents = 0
      app.onEvent proc(event: Event): EventResult =
        if event.kind == InputClosed:
          closedEvents.inc
        erContinue
      proc tickSome() =
        discard captureStdout(
          proc() =
            let size = getTerminalSizeOrDefault()
            app.state.resizeState = initResizeState(size.width, size.height)
            for _ in 1 .. 3:
              discard app.tick()
        )

      withEndedStdin("", tickSome)
      check closedEvents == 1

    test "A slow resize handler does not use up the idle time":
      let app = newApp(AppConfig(alternateScreen: false, rawMode: false, targetFps: 60))
      # A long timeout leaves room for a slow runner; the clock is backdated,
      # so the test does not wait for it.
      app.setApplicationTimeout(1000)
      var timeoutCalls = 0
      app.onTimeout proc(): TickResult =
        timeoutCalls.inc
        trContinue
      var handlerReturnedAt: MonoTime
      app.onEvent proc(event: Event): EventResult =
        if event.kind == Resize:
          let busyUntil = getMonoTime() + initDuration(milliseconds = 20)
          while getMonoTime() < busyUntil:
            discard
          handlerReturnedAt = getMonoTime()
        erContinue
      # Nearly idle: without the stamp the timeout would fire in this tick.
      app.timings.lastEventTime = getMonoTime() - initDuration(milliseconds = 990)
      var ranOnPty = false
      proc tickOnce() =
        # The sync `updateSize` needs a tty.
        ranOnPty = withPtyStdout(
          20,
          5,
          proc() =
            app.state.resizeState = initResizeState(1, 1)
            discard app.tick(),
        )

      withStdinInput("", tickOnce)
      if not ranOnPty:
        skip()
      else:
        check handlerReturnedAt != default(MonoTime)
        check app.timings.lastEventTime >= handlerReturnedAt
        check timeoutCalls == 0

suite "App String Representation":
  test "new app string representation":
    let app = newApp()
    let s = $app
    check "App(" in s
    check "running: false" in s
    check "frames: 0" in s
    check "windows: 0" in s

  test "app with window mode":
    let config = AppConfig(windowMode: true)
    let app = newApp(config)
    let s = $app
    check "windows: 0" in s

suite "App restoreTerminal":
  test "restoreTerminal does not crash with default config":
    let app = newApp()
    app.restoreTerminal()

  test "restoreTerminal does not crash with all features enabled":
    let config = AppConfig(
      alternateScreen: true,
      mouseCapture: true,
      rawMode: true,
      bracketedPaste: true,
      focusEvents: true,
    )
    let app = newApp(config)
    app.restoreTerminal()

  test "restoreTerminal does not crash with no features enabled":
    let config = AppConfig(
      alternateScreen: false,
      mouseCapture: false,
      rawMode: false,
      bracketedPaste: false,
      focusEvents: false,
    )
    let app = newApp(config)
    app.restoreTerminal()

  test "restoreTerminal can be called multiple times":
    let app = newApp()
    app.restoreTerminal()
    app.restoreTerminal()

suite "App emergencyRestore":
  test "emergencyRestore does not crash and can be called multiple times":
    let app = newApp()
    app.emergencyRestore()
    app.emergencyRestore()

  when defined(posix):
    privateAccess(App)
    privateAccess(Terminal)

    test "sends the full reset while run owns the terminal":
      let app = newApp()
      app.terminalActive = true
      let output = captureStdout(
        proc() =
          app.emergencyRestore()
      )
      check output == EmergencyResetSeq

    test "falls back to the flag-gated cleanup outside run":
      let app = newApp()
      let output = captureStdout(
        proc() =
          app.emergencyRestore()
      )
      check output.len > 0
      check not output.contains(EmergencyResetSeq[0])

    test "falls back to the flag-gated cleanup while suspended":
      let app = newApp()
      app.terminalActive = true
      app.terminal.suspendState.isSuspended = true
      let output = captureStdout(
        proc() =
          app.emergencyRestore()
      )
      check output.len > 0
      check not output.contains(EmergencyResetSeq[0])

suite "App run lifecycle":
  privateAccess(App)

  # `run` needs a real terminal size, so these skip without a terminal. The
  # alternate screen keeps the main screen's test output intact.
  proc hasTerminalSize(): bool =
    try:
      discard getTerminalSize()
      true
    except TerminalError:
      false

  test "A quit from the previous run does not end the next run":
    if not hasTerminalSize():
      skip()
    else:
      let config = AppConfig(alternateScreen: true, rawMode: false, targetFps: 60)
      let app = newApp(config)

      var ticks = 0
      app.onTick proc(app: App): TickResult =
        inc ticks
        if ticks == 3:
          app.quit()
        trContinue

      app.run()
      check ticks == 3
      check app.state.shouldQuit == false

      # The second run must keep ticking until its own quit.
      ticks = 0
      app.run()
      check ticks == 3

  test "A quit before run still ends the first run":
    if not hasTerminalSize():
      skip()
    else:
      let config = AppConfig(alternateScreen: true, rawMode: false, targetFps: 60)
      let app = newApp(config)

      var ticks = 0
      app.onTick proc(app: App): TickResult =
        inc ticks
        trContinue

      app.quit()
      app.run()
      check ticks == 1
      check app.state.shouldQuit == false

  when defined(posix):
    test "Each run clears the screen once and draws its first frame":
      # The first frame is a diff against the screen setup cleared, so it does
      # not clear again, and the next run does not diff against the last one.
      var app: App
      var outputs: seq[string]
      var ranOnPty = true
      proc runOnce() =
        var output: string
        ranOnPty =
          ranOnPty and
          withPtyStdout(
            20,
            5,
            output,
            proc() =
              # Created on the pty, so its buffer has the pty's size.
              if app.isNil:
                app = newApp(
                  AppConfig(alternateScreen: false, rawMode: false, targetFps: 60)
                )
                app.onRender proc(buffer: var Buffer, app: App) =
                  buffer.setString(0, 0, "hello")
                  app.quit()
              app.run(),
          )
        outputs.add output

      withStdinInput("", runOnce)
      withStdinInput("", runOnce)
      if not ranOnPty:
        skip()
      else:
        for output in outputs:
          check output.count(ClearScreenSeq) == 1
          check "hello" in output

    test "A resize clears the screen once":
      # A frame is on screen first, so the clear and the repaint in `output`
      # come from the resize.
      var app: App
      var output: string
      var ranOnPty = false
      proc drawThenResize() =
        let drawn = withPtyStdout(
          20,
          5,
          proc() =
            app =
              newApp(AppConfig(alternateScreen: false, rawMode: false, targetFps: 60))
            app.onRender proc(buffer: var Buffer, app: App) =
              buffer.setString(0, 0, "hello")
            discard app.render(),
        )
        if drawn:
          ranOnPty = withPtyStdout(
            20,
            5,
            output,
            proc() =
              app.state.resizeState = initResizeState(1, 1)
              discard app.tick(),
          )

      withStdinInput("", drawThenResize)
      if not ranOnPty:
        skip()
      else:
        check output.count(ClearScreenSeq) == 1
        check "hello" in output

  test "Idle time before run does not fire the timeout":
    if not hasTerminalSize():
      skip()
    else:
      let config = AppConfig(alternateScreen: true, rawMode: false, targetFps: 60)
      let app = newApp(config)
      app.setApplicationTimeout(1000)

      var timeouts = 0
      app.onTimeout proc(): TickResult =
        inc timeouts
        trContinue

      var ticks = 0
      app.onTick proc(app: App): TickResult =
        inc ticks
        if ticks == 3:
          app.quit()
        trContinue

      # Stand in for a long gap since `newApp` or the previous run.
      app.timings.lastEventTime = getMonoTime() - initDuration(seconds = 10)
      app.run()
      check timeouts == 0

      app.timings.lastEventTime = getMonoTime() - initDuration(seconds = 10)
      ticks = 0
      app.run()
      check timeouts == 0

  test "setup restarts the idle clock":
    # The run-based test above passes without the reset when stdin is
    # readable (e.g. /dev/null): each poll then counts as an event. Check
    # `setup` itself so the result does not depend on stdin.
    if not hasTerminalSize():
      skip()
    else:
      let config = AppConfig(alternateScreen: true, rawMode: false, targetFps: 60)
      let app = newApp(config)
      app.timings.lastEventTime = getMonoTime() - initDuration(seconds = 10)
      try:
        app.setup()
      finally:
        app.restoreTerminal()
      check getMonoTime() - app.timings.lastEventTime < initDuration(seconds = 1)

suite "App inline viewport":
  privateAccess(App)
  privateAccess(Terminal)

  test "newApp rejects an inline viewport shorter than 1 row":
    expect ValueError:
      discard newApp(DefaultAppConfig.withViewport(Viewport(kind: vkInline, height: 0)))
    check newApp(DefaultAppConfig.withViewport(Viewport(kind: vkInline, height: 1))) !=
      nil

  when defined(posix):
    proc inlineApp(height: int): App =
      # `alternateScreen` stays on: inline must ignore it. Raw mode is off
      # because the pty already is raw: entering it would flush the typed reply.
      result = newApp(
        DefaultAppConfig.withRawMode(false).withViewport(
          Viewport(kind: vkInline, height: height)
        )
      )

    test "a run starts at the cursor row and leaves the cursor below the frame":
      var output: string
      # The cursor is on row 2, past column 0, so the viewport starts on row 3.
      let ran = withRawPty(
        20,
        10,
        "\e[3;5R",
        output,
        proc() =
          let app = inlineApp(3)
          app.onRender proc(buffer: var Buffer, app: App) =
            check buffer.area == rect(0, 0, 20, 3)
            buffer.setString(0, 0, "hello")
            app.quit()
          app.run(),
      )
      if not ran:
        skip()
      else:
        check AlternateScreenEnter notin output
        check ClearScreenSeq notin output
        check CursorPositionQuerySeq & "\n\n\n" & makeResetAndClearBelowSeq(3) in output
        # The clear records the viewport, so the first frame is a diff.
        check output.count(makeResetAndClearBelowSeq(3)) == 1
        check makeCursorPositionSeq(0, 3) & "hello" in output
        check output.endsWith(makeCursorPositionSeq(0, 5) & "\r\n" & ShowCursorSeq)

    test "without a reply, a run uses the bottom rows":
      var output: string
      let ran = withRawPty(
        20,
        10,
        "",
        output,
        proc() =
          # A pipe on stdin gets no reply, and is not asked.
          withStdinInput(
            "",
            proc() =
              let app = inlineApp(3)
              app.onRender proc(buffer: var Buffer, app: App) =
                buffer.setString(0, 0, "hello")
                app.quit()
              app.run(),
          ),
      )
      if not ran:
        skip()
      else:
        check CursorPositionQuerySeq notin output
        check "\n\n\n" & makeResetAndClearBelowSeq(7) in output
        check output.endsWith(makeCursorPositionSeq(0, 9) & "\r\n" & ShowCursorSeq)

    test "the frame after a quit shows the last event":
      var output: string
      let ran = withRawPty(
        20,
        10,
        "\e[1;1Rx",
        output,
        proc() =
          let app = inlineApp(2)
          var text = "waiting"
          app.onEvent proc(event: Event): EventResult =
            if event.kind == EventKind.Key and event.key.char == "x":
              text = "pressed"
              return erQuit
            erContinue
          app.onRender proc(buffer: var Buffer) =
            buffer.setString(0, 0, text)
          app.run(),
      )
      if not ran:
        skip()
      else:
        check "pressed" in output

    test "a tick that drew before quitting is not drawn again":
      var renders = 0
      var output: string
      let ran = withRawPty(
        20,
        10,
        "\e[1;1R",
        output,
        proc() =
          let app = inlineApp(2)
          app.onRender proc(buffer: var Buffer, app: App) =
            inc renders
            app.quit()
          app.run(),
      )
      if not ran:
        skip()
      else:
        check renders == 1

    test "a resize in the tick that quit is applied before the last frame":
      var output: string
      let ran = withRawPty(
        20,
        10,
        output,
        proc(master: cint) =
          typeInto(master, "\e[3;1Rx")
          let app = inlineApp(3)
          app.onEvent proc(event: Event): EventResult =
            if event.kind == EventKind.Key and event.key.char == "x":
              # The terminal shrinks and drops the rows above the viewport.
              resizePty(master, 20, 6)
              typeInto(master, "\e[1;1R")
              return erQuit
            erContinue
          app.run(),
      )
      if not ran:
        skip()
      else:
        check output.count(CursorPositionQuerySeq) == 2
        check makeResetAndClearBelowSeq(0) in output
        check output.endsWith(makeCursorPositionSeq(0, 2) & "\r\n" & ShowCursorSeq)

    test "after a resize at quit, a tick that drew is drawn again":
      var output: string
      var renders = 0
      let ran = withRawPty(
        20,
        10,
        output,
        proc(master: cint) =
          typeInto(master, "\e[3;1R")
          let app = inlineApp(3)
          app.onRender proc(buffer: var Buffer, app: App) =
            inc renders
            buffer.setString(0, 0, "hello")
            if renders == 1:
              resizePty(master, 20, 6)
              typeInto(master, "\e[1;1R")
              app.quit()
          app.run(),
      )
      if not ran:
        skip()
      else:
        check renders == 2
        # The resize clears the viewport, so the frame must follow that clear.
        let clear = output.rfind(makeResetAndClearBelowSeq(0))
        check clear >= 0
        check "hello" in output[max(clear, 0) .. ^1]

    test "a quit tick held back by a resize draws one frame":
      var output: string
      var renders = 0
      let ran = withRawPty(
        20,
        10,
        output,
        proc(master: cint) =
          typeInto(master, "\e[3;1Rx")
          let app = inlineApp(3)
          var resized = false
          app.onEvent proc(event: Event, app: App): EventResult =
            if event.kind == EventKind.Key and event.key.char == "x":
              resizePty(master, 20, 6)
              resized = true
              app.quit()
            erContinue
          app.onTick proc(app: App): TickResult =
            # After the tick has read its input, so the reply is left for the
            # query.
            if resized:
              typeInto(master, "\e[1;1R")
              resized = false
            trContinue
          app.onRender proc(buffer: var Buffer) =
            inc renders
            buffer.setString(0, 0, "hello")
          app.run(),
      )
      if not ran:
        skip()
      else:
        check renders == 1
        # The resize clears the viewport, so the frame must follow that clear.
        let clear = output.rfind(makeResetAndClearBelowSeq(0))
        check clear >= 0
        check "hello" in output[max(clear, 0) .. ^1]

    test "a quit when the size cannot be read is not taken for a resize":
      var output: string
      var raised = false
      var app: App
      let ran = withRawPty(
        20,
        10,
        "\e[3;1Rx",
        output,
        proc() =
          app = inlineApp(3)
          var fds: array[2, cint]
          doAssert pipe(fds) == 0
          app.onEvent proc(event: Event): EventResult =
            if event.kind == EventKind.Key and event.key.char == "x":
              # As on a hung-up terminal, the size cannot be read any more.
              discard dup2(fds[1], STDOUT_FILENO)
              return erQuit
            erContinue
          try:
            app.run()
          except CatchableError:
            raised = true
          finally:
            discard close(fds[0])
            discard close(fds[1]),
      )
      if not ran:
        skip()
      else:
        check not raised
        check app.getBuffer().area == rect(0, 0, 20, 3)

    test "a second run draws its own last frame":
      var output: string
      var renders = 0
      let ran = withRawPty(
        20,
        10,
        output,
        proc(master: cint) =
          let app = inlineApp(2)
          var quitInRender = true
          app.onRender proc(buffer: var Buffer, app: App) =
            inc renders
            if quitInRender:
              app.quit()
          app.onEvent proc(event: Event): EventResult =
            if event.kind == EventKind.Key and event.key.char == "x":
              return erQuit
            erContinue
          typeInto(master, "\e[1;1R")
          app.run()
          check renders == 1

          # Quits before it draws, so only the last frame shows the run.
          quitInRender = false
          typeInto(master, "\e[1;1Rx")
          app.run()
          check(renders == 2),
      )
      if not ran:
        skip()

    test "a resize asks again and caps the height at the terminal's":
      var output: string
      let ran = withRawPty(
        20,
        10,
        output,
        proc(master: cint) =
          typeInto(master, "\e[3;1R")
          let app = inlineApp(8)
          app.setup()
          try:
            check app.terminal.screen.originRow == 2
            discard app.render()

            # Shrunk below the height asked for, with the cursor on the last row.
            resizePty(master, 20, 5)
            typeInto(master, "\e[5;1R")
            app.handleResize()
            check app.terminal.screen.originRow == 0
            check app.getBuffer().area == rect(0, 0, 20, 5)
            discard app.render()

            # Grown back, the viewport takes the height asked for again.
            resizePty(master, 20, 10)
            typeInto(master, "\e[1;1R")
            app.handleResize()
            check app.terminal.screen.originRow == 0
            check app.getBuffer().area == rect(0, 0, 20, 8)
          finally:
            app.restoreTerminal(),
      )
      if not ran:
        skip()
      else:
        check output.count(CursorPositionQuerySeq) == 3
        check makeResetAndClearBelowSeq(0) in output
        check output.endsWith(makeCursorPositionSeq(0, 7) & "\r\n" & ShowCursorSeq)

    test "after a timeout, a resize moves to the bottom rows without asking":
      var output: string
      let ran = withRawPty(
        20,
        10,
        output,
        proc(master: cint) =
          typeInto(master, "\e[3;1R")
          let app = inlineApp(3)
          app.setup()
          try:
            app.terminal.cursorReplies = false
            resizePty(master, 20, 6)
            app.handleResize()
            check app.terminal.screen.originRow == 3
          finally:
            app.restoreTerminal(),
      )
      if not ran:
        skip()
      else:
        check output.count(CursorPositionQuerySeq) == 1
        # Only setup's 2 and the exit move's: line feeds here would scroll the
        # viewport into the scrollback.
        check output.count('\n') == 3
        check makeResetAndClearBelowSeq(3) in output

    test "a second restore after the run does not move the cursor again":
      var output: string
      let ran = withRawPty(
        20,
        10,
        "\e[3;1R",
        output,
        proc() =
          let app = inlineApp(3)
          app.onRender proc(buffer: var Buffer, app: App) =
            app.quit()
          app.run()
          # As a crash guard would after `run` returned.
          app.restoreTerminal(),
      )
      if not ran:
        skip()
      else:
        check output.count(makeCursorPositionSeq(0, 4) & "\r\n") == 1

when defined(posix):
  suite "App on-demand rendering":
    privateAccess(App)

    proc onDemandApp(): App =
      newApp(
        AppConfig(
          alternateScreen: false, rawMode: false, targetFps: 60, renderMode: rmOnDemand
        )
      )

    proc syncSize(app: App) =
      let size = getTerminalSizeOrDefault()
      app.state.resizeState = initResizeState(size.width, size.height)

    proc runFrames(app: App, frames: int, each: proc(frame: int)): bool =
      ## Run `app` on a pty and idle stdin until its `frames`th frame; false if
      ## the pty cannot be set up.
      var frame = 0
      app.onFrame proc(area: Rect, app: App) =
        inc frame
        each(frame)
        if frame == frames:
          app.quit()
      var ran = false
      withStdinInput(
        "",
        proc() =
          ran = withPtyStdout(
            20,
            5,
            proc() =
              app.syncSize()
              app.run(),
          ),
      )
      ran

    test "an idle run calls the frame handler on every frame but draws the first only":
      let app = onDemandApp()
      var current = 0
      var drawnAt: seq[int]
      app.onRender proc(buffer: var Buffer) =
        drawnAt.add current
      if not app.runFrames(
        10,
        proc(frame: int) =
          current = frame,
      ):
        skip()
      else:
        check drawnAt == @[1]

    test "an idle loop wakes once per frame":
      let app = onDemandApp()
      var turns = 0
      app.onTick proc(): TickResult =
        inc turns
        trContinue
      if not app.runFrames(
        20,
        proc(frame: int) =
          discard,
      ):
        skip()
      else:
        # A wait rounded down spun through the last millisecond of each frame.
        check turns <= 22

    test "requestRender from the frame handler draws that frame":
      let app = onDemandApp()
      var current = 0
      var drawnAt: seq[int]
      app.onRender proc(buffer: var Buffer) =
        drawnAt.add current
      if not app.runFrames(
        6,
        proc(frame: int) =
          current = frame
          if frame == 3:
            app.requestRender()
        ,
      ):
        skip()
      else:
        check drawnAt == @[1, 3]

    test "a frame that does not go out in full is drawn again":
      let app = onDemandApp()
      var renders = 0
      app.onRender proc(buffer: var Buffer) =
        inc renders
        buffer.setString(0, 0, "hello")
      var requestedAfterCut = false
      var output: string
      withStdinInput(
        "",
        proc() =
          withFailingStdout(
            proc() =
              app.syncSize()
              app.state.renderRequest = true
              discard app.tick()
          )
          requestedAfterCut = app.renderRequested()
          output = captureStdout(
            proc() =
              app.syncSize()
              discard app.tick()
              discard app.tick()
          ),
      )
      check requestedAfterCut
      check renders == 2
      check "hello" in output

    test "the application timeout draws a frame":
      let app = onDemandApp()
      var timeouts, renders = 0
      app.onTimeout proc(): TickResult =
        inc timeouts
        trContinue
      app.onRender proc(buffer: var Buffer) =
        inc renders
      app.setApplicationTimeout(10)
      app.state.drawnCursor = app.renderer.getCursorManager().getState()
      app.timings.lastEventTime = getMonoTime() - initDuration(milliseconds = 50)
      withStdinInput(
        "",
        proc() =
          discard captureStdout(
            proc() =
              app.syncSize()
              discard app.tick()
          ),
      )
      check timeouts == 1
      check renders == 1

    test "a resume asks for a frame":
      let app = onDemandApp()
      discard captureStdout(
        proc() =
          app.suspend()
          app.state.renderRequest = false
          app.resume()
      )
      check app.renderRequested()

    test "the last frame runs the frame handler first":
      let app = onDemandApp()
      var frames, renders = 0
      app.onFrame proc(area: Rect) =
        inc frames
      app.onRender proc(buffer: var Buffer) =
        inc renders
      if not withPtyStdout(
        20,
        5,
        proc() =
          app.setup()
          try:
            app.drawLastFrame()
          finally:
            app.restoreTerminal(),
      ):
        skip()
      else:
        check frames == 1
        check renders == 1

  suite "App resize during a tick":
    privateAccess(App)

    type ResizeLog = ref object
      master: cint
      steady: bool ## Resize again on every resize event
      entries: seq[string]

    proc resizingApp(log: ResizeLog): App =
      ## A key suspends the app, resizes the terminal and resumes; "q" then quits.
      result = newApp(AppConfig(alternateScreen: false, rawMode: false, targetFps: 60))
      var cols = 90
      result.onEvent proc(event: Event, app: App): EventResult =
        if event.kind == Resize:
          log.entries.add "resize"
          if log.steady:
            inc cols
            resizePty(log.master, cols, 30)
        elif event.kind == EventKind.Key:
          app.withSuspend:
            resizePty(log.master, cols, 30)
          if event.key.char == "q":
            app.quit()
        erContinue
      result.onRender proc(buffer: var Buffer) =
        log.entries.add $buffer.area.width & "x" & $buffer.area.height

    proc runOnPty(log: ResizeLog, app: App, body: proc()): bool =
      var output: string
      withRawPty(
        100,
        40,
        output,
        proc(master: cint) =
          log.master = master
          app.setup()
          try:
            app.state.resizeState = initResizeState(100, 40)
            body()
          finally:
            app.restoreTerminal(),
      )

    test "a resize while a handler has the app suspended comes before the frame":
      let log = ResizeLog()
      let app = resizingApp(log)
      if not runOnPty(
        log,
        app,
        proc() =
          typeInto(log.master, "a")
          check app.tick()
          check log.entries.len == 0
          check app.tick()
        ,
      ):
        skip()
      else:
        check log.entries == @["resize", "90x30"]

    test "steady resizing does not hold back every frame":
      let log = ResizeLog(steady: true)
      let app = resizingApp(log)
      if not runOnPty(
        log,
        app,
        proc() =
          typeInto(log.master, "a")
          for _ in 1 .. 3:
            check app.tick()
        ,
      ):
        skip()
      else:
        check log.entries == @["resize", "90x30", "resize", "91x30"]

    test "a resize in the tick that quits does not drop the frame":
      let log = ResizeLog()
      let app = resizingApp(log)
      if not runOnPty(
        log,
        app,
        proc() =
          typeInto(log.master, "q")
          check not app.tick()
        ,
      ):
        skip()
      else:
        check log.entries.len == 1

{.pop.}
