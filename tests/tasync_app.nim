## Tests for AsyncApp

import std/[unittest, options]

import ../celina/async/async_backend

when hasAsyncSupport:
  import std/[strutils, importutils, monotimes, deques]
  from std/times import initDuration, inMilliseconds, `<`
  from ../celina/async/async_io import
    newAsyncInputReader, closeAsyncInputReader, withStdoutLock
  import ../celina/async/async_app {.all.}
  import ../celina/async/async_terminal {.all.}
  import
    ../celina/core/[geometry, events, windows, buffer, terminal_common, tick_common]
  from ../celina/core/terminal import getTerminalSizeOrDefault
  from ../celina/core/screen_state import originRow
  from ../celina/core/cursor import getState
  from ../celina/async/async_renderer import getCursorManager

  when defined(posix):
    import std/posix
    from std/os import sleep, execShellCmd
    import ./stdout_capture

  # Legacy `bool`-returning handler overloads are exercised below to
  # verify backward compatibility; silence their Deprecated warnings.
  {.push warning[Deprecated]: off.}

  suite "AsyncApp Creation and Configuration":
    test "newAsyncApp with default config":
      let app = newAsyncApp()
      check app.isRunning() == false
      check app.getFrameCount() == 0

    test "newAsyncApp with custom config":
      let config = AppConfig(
        title: "Test App",
        alternateScreen: false,
        mouseCapture: true,
        rawMode: false,
        windowMode: true,
        targetFps: 30,
      )
      let app = newAsyncApp(config)
      check app.isRunning() == false
      check app.getFrameCount() == 0

    test "newAsyncApp stores config for use by runAsync":
      ## Regression test: config passed to newAsyncApp should be stored
      ## and used by runAsync (GitHub issue: config not stored bug)
      let config = AppConfig(
        title: "Stored Config Test",
        alternateScreen: true,
        mouseCapture: true,
        rawMode: true,
        bracketedPaste: true,
        windowMode: false,
        targetFps: 45,
      )
      let app = newAsyncApp(config)

      # Verify config is stored and accessible
      let storedConfig = app.getConfig()
      check storedConfig.title == "Stored Config Test"
      check storedConfig.alternateScreen == true
      check storedConfig.mouseCapture == true
      check storedConfig.rawMode == true
      check storedConfig.bracketedPaste == true
      check storedConfig.windowMode == false
      check storedConfig.targetFps == 45

    test "getConfig returns same config passed to newAsyncApp":
      ## Verify that getConfig returns exactly the config passed to newAsyncApp
      let config = AppConfig(mouseCapture: true, targetFps: 120)
      let app = newAsyncApp(config)

      check app.getConfig().mouseCapture == config.mouseCapture
      check app.getConfig().targetFps == config.targetFps

    test "default config is stored when no config provided":
      let app = newAsyncApp()
      let storedConfig = app.getConfig()

      # Should match DefaultAppConfig values
      check storedConfig.alternateScreen == DefaultAppConfig.alternateScreen
      check storedConfig.mouseCapture == DefaultAppConfig.mouseCapture
      check storedConfig.rawMode == DefaultAppConfig.rawMode
      check storedConfig.targetFps == DefaultAppConfig.targetFps

  suite "AsyncApp Event and Render Handlers":
    test "onEventAsync sets event handler":
      let app = newAsyncApp()
      var handlerCalled = false

      app.onEventAsync proc(event: Event): Future[bool] {.async.} =
        handlerCalled = true
        return true

      # Handler is set but not called until run
      check handlerCalled == false

    test "onEventAsync(nil) resets handler":
      let app = newAsyncApp()
      app.onEventAsync proc(event: Event, app: AsyncApp): Future[bool] {.async.} =
        return false # legacy bool: false maps to erQuit

      check (waitFor app.dispatchEventAsync(Event(kind: Resize))) == erQuit

      let nilHandler: proc(event: Event, app: AsyncApp): Future[bool] {.async.} = nil
      app.onEventAsync(nilHandler)
      check (waitFor app.dispatchEventAsync(Event(kind: Resize))) == erContinue

    test "onEventAsync(nil) resets simple-form handler":
      let app = newAsyncApp()
      app.onEventAsync proc(event: Event): Future[bool] {.async.} =
        return false

      check (waitFor app.dispatchEventAsync(Event(kind: Resize))) == erQuit

      let nilHandler: proc(event: Event): Future[bool] {.async.} = nil
      app.onEventAsync(nilHandler)
      check (waitFor app.dispatchEventAsync(Event(kind: Resize))) == erContinue

    test "onRenderAsync sets render handler":
      let app = newAsyncApp()
      var handlerCalled = false

      app.onRenderAsync proc(buffer: var Buffer) =
        handlerCalled = true

      # Handler is set but not called until run
      check handlerCalled == false

    test "onRenderAsync with AsyncApp context sets render handler":
      let app = newAsyncApp()
      var handlerCalled = false
      var receivedApp: AsyncApp

      app.onRenderAsync proc(buffer: var Buffer, app: AsyncApp) =
        handlerCalled = true
        receivedApp = app

      # Handler is set but not called until run
      check handlerCalled == false

    test "onRenderAsync overloads are mutually exclusive":
      let app = newAsyncApp()
      var simpleCalled = false
      var appCalled = false

      # Set simple handler first
      app.onRenderAsync proc(buffer: var Buffer) =
        simpleCalled = true

      app.dispatchRenderAsync()
      check simpleCalled == true
      check appCalled == false

      # Setting App-context handler should clear simple handler
      simpleCalled = false
      app.onRenderAsync proc(buffer: var Buffer, app: AsyncApp) =
        appCalled = true

      app.dispatchRenderAsync()
      check simpleCalled == false
      check appCalled == true

      # Setting simple handler again should clear App-context handler
      appCalled = false
      app.onRenderAsync proc(buffer: var Buffer) =
        simpleCalled = true

      app.dispatchRenderAsync()
      check simpleCalled == true
      check appCalled == false

    test "onRenderAsync(nil) resets handler":
      let app = newAsyncApp()
      var called = false
      app.onRenderAsync proc(buffer: var Buffer, app: AsyncApp) =
        called = true

      app.dispatchRenderAsync()
      check called == true

      called = false
      let nilHandler: proc(buffer: var Buffer, app: AsyncApp) = nil
      app.onRenderAsync(nilHandler)
      app.dispatchRenderAsync()
      check called == false

    test "onRenderAsync(nil) resets simple-form handler":
      let app = newAsyncApp()
      var called = false
      app.onRenderAsync proc(buffer: var Buffer) =
        called = true

      app.dispatchRenderAsync()
      check called == true

      called = false
      let nilHandler: proc(buffer: var Buffer) = nil
      app.onRenderAsync(nilHandler)
      app.dispatchRenderAsync()
      check called == false

    test "onTickAsync sets tick handler":
      let app = newAsyncApp()
      var handlerCalled = false

      app.onTickAsync proc(): Future[TickResult] {.async.} =
        handlerCalled = true
        return trContinue

      # Handler is set but not called until run
      check handlerCalled == false

    test "onTickAsync with AsyncApp context sets tick handler":
      let app = newAsyncApp()
      var handlerCalled = false

      app.onTickAsync proc(app: AsyncApp): Future[TickResult] {.async.} =
        handlerCalled = true
        return trContinue

      # Handler is set but not called until run
      check handlerCalled == false

    test "onTickAsync overloads are mutually exclusive":
      let app = newAsyncApp()
      var simpleCalled = false
      var appCalled = false

      # Set simple handler first
      app.onTickAsync proc(): Future[TickResult] {.async.} =
        simpleCalled = true
        return trContinue

      discard waitFor app.dispatchTickAsync()
      check simpleCalled == true
      check appCalled == false

      # Setting App-context handler should clear simple handler
      simpleCalled = false
      app.onTickAsync proc(app: AsyncApp): Future[TickResult] {.async.} =
        appCalled = true
        return trContinue

      discard waitFor app.dispatchTickAsync()
      check simpleCalled == false
      check appCalled == true

      # Setting simple handler again should clear App-context handler
      appCalled = false
      app.onTickAsync proc(): Future[TickResult] {.async.} =
        simpleCalled = true
        return trContinue

      discard waitFor app.dispatchTickAsync()
      check simpleCalled == true
      check appCalled == false

    test "onTickAsync(nil) resets handler":
      let app = newAsyncApp()
      app.onTickAsync proc(app: AsyncApp): Future[TickResult] {.async.} =
        return trQuit

      check (waitFor app.dispatchTickAsync()) == trQuit

      let nilHandler: proc(app: AsyncApp): Future[TickResult] {.async.} = nil
      app.onTickAsync(nilHandler)
      check (waitFor app.dispatchTickAsync()) == trContinue

    test "onTickAsync(nil) resets simple-form handler":
      let app = newAsyncApp()
      app.onTickAsync proc(): Future[TickResult] {.async.} =
        return trQuit

      check (waitFor app.dispatchTickAsync()) == trQuit

      let nilHandler: proc(): Future[TickResult] {.async.} = nil
      app.onTickAsync(nilHandler)
      check (waitFor app.dispatchTickAsync()) == trContinue

    test "onTickAsync legacy bool handler maps false -> trQuit":
      {.push warning[Deprecated]: off.}
      let app = newAsyncApp()
      app.onTickAsync proc(): Future[bool] {.async.} =
        return false
      check (waitFor app.dispatchTickAsync()) == trQuit

      app.onTickAsync proc(app: AsyncApp): Future[bool] {.async.} =
        return true
      check (waitFor app.dispatchTickAsync()) == trContinue
      {.pop.}

  suite "AsyncApp State Management":
    test "isRunning returns false before run":
      let app = newAsyncApp()
      check app.isRunning() == false

    test "getFrameCount starts at zero":
      let app = newAsyncApp()
      check app.getFrameCount() == 0

    test "getTerminalSize returns valid size":
      let app = newAsyncApp()
      let size = app.getTerminalSize()
      check size.width > 0
      check size.height > 0

  suite "AsyncApp Window Management - No Window Mode":
    test "getWindow with no window mode":
      let app = newAsyncApp()
      let windowOpt = app.getWindow(WindowId(1))
      check windowOpt.isNone()

    test "focusWindow with no window mode":
      let app = newAsyncApp()
      let result = app.focusWindow(WindowId(1))
      check result == false

    test "removeWindow with no window mode":
      let app = newAsyncApp()
      let result = app.removeWindow(WindowId(1))
      check result == false

    test "getFocusedWindow with no window mode":
      let app = newAsyncApp()
      let windowOpt = app.getFocusedWindow()
      check windowOpt.isNone()

  suite "AsyncApp Window Management - Window Mode Enabled":
    test "enableWindowMode enables window management":
      let app = newAsyncApp()
      app.enableWindowMode()
      # Window mode enabled successfully (no crash)

    test "addWindow with window mode":
      let config = AppConfig(windowMode: true)
      let app = newAsyncApp(config)

      let window = newWindow(rect(10, 10, 30, 15), "Test Window")
      let windowId = app.addWindow(window)
      check windowId.int > 0

    test "addWindow enables window mode if not enabled":
      let app = newAsyncApp() # windowMode = false

      let window = newWindow(rect(10, 10, 30, 15), "Test Window")
      let windowId = app.addWindow(window)
      check windowId.int > 0

    test "getWindow retrieves added window":
      let config = AppConfig(windowMode: true)
      let app = newAsyncApp(config)

      let window = newWindow(rect(10, 10, 30, 15), "Test Window")
      let windowId = app.addWindow(window)

      let retrievedOpt = app.getWindow(windowId)
      check retrievedOpt.isSome()
      check retrievedOpt.get().title == "Test Window"

    test "getWindow with invalid ID returns none":
      let config = AppConfig(windowMode: true)
      let app = newAsyncApp(config)

      let windowOpt = app.getWindow(WindowId(999))
      check windowOpt.isNone()

    test "removeWindow removes window":
      let config = AppConfig(windowMode: true)
      let app = newAsyncApp(config)

      let window = newWindow(rect(10, 10, 30, 15), "Test Window")
      let windowId = app.addWindow(window)

      # Verify window exists
      var windowOpt = app.getWindow(windowId)
      check windowOpt.isSome()

      # Remove window
      let removed = app.removeWindow(windowId)
      check removed == true

      # Verify window no longer exists
      windowOpt = app.getWindow(windowId)
      check windowOpt.isNone()

    test "focusWindow focuses window":
      let config = AppConfig(windowMode: true)
      let app = newAsyncApp(config)

      let window1 = newWindow(rect(10, 10, 30, 15), "Window 1")
      let window2 = newWindow(rect(20, 20, 25, 12), "Window 2")

      let id1 = app.addWindow(window1)
      discard app.addWindow(window2)

      # Focus first window
      let focused = app.focusWindow(id1)
      check focused == true

      # Verify focused window
      let focusedOpt = app.getFocusedWindow()
      check focusedOpt.isSome()
      check focusedOpt.get().id == id1

    test "getFocusedWindow with multiple windows":
      let config = AppConfig(windowMode: true)
      let app = newAsyncApp(config)

      let window1 = newWindow(rect(10, 10, 30, 15), "Window 1")
      let window2 = newWindow(rect(20, 20, 25, 12), "Window 2")

      discard app.addWindow(window1)
      let id2 = app.addWindow(window2)

      # Second add takes focus with default autoFocus = true.
      let focusedOpt = app.getFocusedWindow()
      check focusedOpt.isSome()
      check focusedOpt.get().id == id2

  suite "AsyncApp Integration Tests":
    test "multiple windows management":
      let config = AppConfig(windowMode: true)
      let app = newAsyncApp(config)

      let window1 = newWindow(rect(10, 10, 30, 15), "Window 1")
      let window2 = newWindow(rect(20, 20, 25, 12), "Window 2")
      let window3 = newWindow(rect(5, 5, 20, 10), "Window 3")

      let id1 = app.addWindow(window1)
      let id2 = app.addWindow(window2)
      let id3 = app.addWindow(window3)

      # All windows should exist
      check app.getWindow(id1).isSome()
      check app.getWindow(id2).isSome()
      check app.getWindow(id3).isSome()

      # Remove middle window
      let removed = app.removeWindow(id2)
      check removed == true

      # Verify removal
      check app.getWindow(id1).isSome()
      check app.getWindow(id2).isNone()
      check app.getWindow(id3).isSome()

    test "window focus management with multiple windows":
      let config = AppConfig(windowMode: true)
      let app = newAsyncApp(config)

      let window1 = newWindow(rect(10, 10, 30, 15), "Window 1")
      let window2 = newWindow(rect(20, 20, 25, 12), "Window 2")

      let id1 = app.addWindow(window1)
      let id2 = app.addWindow(window2)

      # Second window is focused initially (autoFocus defaults to true).
      var focusedOpt = app.getFocusedWindow()
      check focusedOpt.isSome()
      check focusedOpt.get().id == id2

      # Focus first window
      discard app.focusWindow(id1)
      focusedOpt = app.getFocusedWindow()
      check focusedOpt.isSome()
      check focusedOpt.get().id == id1

      # Focus second window again
      discard app.focusWindow(id2)
      focusedOpt = app.getFocusedWindow()
      check focusedOpt.isSome()
      check focusedOpt.get().id == id2

  suite "AsyncApp Window APIs":
    test "getWindows returns all windows":
      let config = AppConfig(windowMode: true)
      let app = newAsyncApp(config)

      let window1 = newWindow(rect(10, 10, 30, 15), "Window 1")
      let window2 = newWindow(rect(20, 20, 25, 12), "Window 2")
      let window3 = newWindow(rect(5, 5, 20, 10), "Window 3")

      discard app.addWindow(window1)
      discard app.addWindow(window2)
      discard app.addWindow(window3)

      let windows = app.getWindows()
      check windows.len == 3

    test "getWindows with no window mode returns empty":
      let app = newAsyncApp()
      let windows = app.getWindows()
      check windows.len == 0

    test "getWindowCount returns correct count":
      let config = AppConfig(windowMode: true)
      let app = newAsyncApp(config)

      check app.getWindowCount() == 0

      let window1 = newWindow(rect(10, 10, 30, 15), "Window 1")
      let window2 = newWindow(rect(20, 20, 25, 12), "Window 2")

      discard app.addWindow(window1)
      check app.getWindowCount() == 1

      discard app.addWindow(window2)
      check app.getWindowCount() == 2

    test "getWindowCount with no window mode returns zero":
      let app = newAsyncApp()
      check app.getWindowCount() == 0

    test "getFocusedWindowId returns focused window ID":
      let config = AppConfig(windowMode: true)
      let app = newAsyncApp(config)

      # No window initially
      check app.getFocusedWindowId().isNone()

      let window1 = newWindow(rect(10, 10, 30, 15), "Window 1")
      let window2 = newWindow(rect(20, 20, 25, 12), "Window 2")

      let id1 = app.addWindow(window1)
      check app.getFocusedWindowId().isSome()
      check app.getFocusedWindowId().get() == id1

      let id2 = app.addWindow(window2)
      # Second window now focused (autoFocus defaults to true).
      check app.getFocusedWindowId().get() == id2

    test "getFocusedWindowId with no window mode returns none":
      let app = newAsyncApp()
      check app.getFocusedWindowId().isNone()

    test "getWindowInfo returns window information":
      let config = AppConfig(windowMode: true)
      let app = newAsyncApp(config)

      let windowArea = rect(15, 8, 40, 20)
      let window = newWindow(windowArea, "Test Window", resizable = false, modal = true)
      let windowId = app.addWindow(window)

      let windowInfo = app.getWindowInfo(windowId)
      check windowInfo.isSome()

      let info = windowInfo.get()
      check info.id == windowId
      check info.title == "Test Window"
      check info.area == windowArea
      check info.resizable == false
      check info.modal == true

    test "getWindowInfo with invalid ID returns none":
      let config = AppConfig(windowMode: true)
      let app = newAsyncApp(config)

      let windowInfo = app.getWindowInfo(WindowId(999))
      check windowInfo.isNone()

    test "getWindowInfo with no window mode returns none":
      let app = newAsyncApp()
      check app.getWindowInfo(WindowId(1)).isNone()

    test "AsyncApp.addWindow autoFocus parameter":
      let config = AppConfig(windowMode: true)
      let app = newAsyncApp(config)

      # First window is always focused regardless of autoFocus.
      let first = newWindow(rect(0, 0, 10, 10), "First")
      let firstId = app.addWindow(first, autoFocus = false)
      check first.focused == true
      check app.getFocusedWindowId() == some(firstId)

      # autoFocus = false keeps the existing focus.
      let second = newWindow(rect(10, 10, 10, 10), "Second")
      discard app.addWindow(second, autoFocus = false)
      check first.focused == true
      check second.focused == false

      # autoFocus = true (default) takes focus.
      let third = newWindow(rect(20, 20, 10, 10), "Third")
      let thirdId = app.addWindow(third)
      check third.focused == true
      check first.focused == false
      check app.getFocusedWindowId() == some(thirdId)

    test "AsyncApp.addWindow forces focus for modal windows":
      let config = AppConfig(windowMode: true)
      let app = newAsyncApp(config)

      let first = newWindow(rect(0, 0, 10, 10), "First")
      discard app.addWindow(first)
      check first.focused == true

      # Modal window must take focus even with autoFocus = false.
      let dialog = newWindow(rect(5, 5, 10, 10), "Dialog", modal = true)
      let dialogId = app.addWindow(dialog, autoFocus = false)
      check dialog.focused == true
      check first.focused == false
      check app.getFocusedWindowId() == some(dialogId)

  suite "AsyncApp quit":
    test "quit sets running to false":
      let app = newAsyncApp()

      # Initially not running
      check app.isRunning() == false

      # Quit should work even if not running
      app.quit()
      check app.isRunning() == false

  suite "AsyncApp Cursor Management":
    test "cursor is hidden by default":
      let app = newAsyncApp()
      check app.isCursorVisible() == false

    test "showCursorAt sets position and visibility":
      let app = newAsyncApp()
      app.showCursorAt(10, 5)
      check app.isCursorVisible() == true
      check app.getCursorPosition() == (10, 5)

    test "showCursorAt with Position type":
      let app = newAsyncApp()
      app.showCursorAt(pos(20, 15))
      check app.isCursorVisible() == true
      check app.getCursorPosition() == (20, 15)

    test "hideCursor hides cursor":
      let app = newAsyncApp()
      app.showCursorAt(10, 5)
      check app.isCursorVisible() == true
      app.hideCursor()
      check app.isCursorVisible() == false

    test "showCursor shows cursor without changing position":
      let app = newAsyncApp()
      app.setCursorPosition(15, 10)
      app.showCursor()
      check app.isCursorVisible() == true
      check app.getCursorPosition() == (15, 10)

    test "setCursorPosition sets position without changing visibility":
      let app = newAsyncApp()
      app.setCursorPosition(5, 3)
      check app.getCursorPosition() == (5, 3)
      check app.isCursorVisible() == false # Still hidden

    test "setCursorPosition with Position type":
      let app = newAsyncApp()
      app.setCursorPosition(pos(8, 12))
      check app.getCursorPosition() == (8, 12)

    test "moveCursorBy moves cursor relatively":
      let app = newAsyncApp()
      app.setCursorPosition(10, 10)
      app.moveCursorBy(5, -3)
      check app.getCursorPosition() == (15, 7)

    test "setCursorStyle changes cursor style":
      let app = newAsyncApp()
      check app.getCursorStyle() == CursorStyle.Default
      app.setCursorStyle(CursorStyle.BlinkingBar)
      check app.getCursorStyle() == CursorStyle.BlinkingBar

    test "resetCursor resets to default state":
      let app = newAsyncApp()
      app.showCursorAt(10, 5)
      app.setCursorStyle(CursorStyle.SteadyBlock)
      app.resetCursor()
      check app.isCursorVisible() == false
      check app.getCursorPosition() == (-1, -1)
      check app.getCursorStyle() == CursorStyle.Default

  suite "AsyncApp Application Timeout":
    test "applicationTimeout default is 0":
      let app = newAsyncApp()
      check app.getApplicationTimeout() == 0

    test "setApplicationTimeout and getApplicationTimeout":
      let app = newAsyncApp()
      app.setApplicationTimeout(500)
      check app.getApplicationTimeout() == 500

      app.setApplicationTimeout(0)
      check app.getApplicationTimeout() == 0

    test "setApplicationTimeout can update value multiple times":
      let app = newAsyncApp()
      app.setApplicationTimeout(100)
      check app.getApplicationTimeout() == 100

      app.setApplicationTimeout(200)
      check app.getApplicationTimeout() == 200

      app.setApplicationTimeout(0)
      check app.getApplicationTimeout() == 0

    test "onTimeoutAsync sets timeout handler":
      let app = newAsyncApp()
      var handlerCalled = false

      app.onTimeoutAsync proc(app: AsyncApp): Future[TickResult] {.async.} =
        handlerCalled = true
        return trContinue

      # Handler is set but not called until run
      check handlerCalled == false

    test "onTimeoutAsync with simple handler sets timeout handler":
      let app = newAsyncApp()
      var handlerCalled = false

      app.onTimeoutAsync proc(): Future[TickResult] {.async.} =
        handlerCalled = true
        return trContinue

      # Handler is set but not called until run
      check handlerCalled == false

    test "onTimeoutAsync overloads are mutually exclusive":
      let app = newAsyncApp()
      var simpleCalled = false
      var appCalled = false

      # Set simple handler first
      app.onTimeoutAsync proc(): Future[TickResult] {.async.} =
        simpleCalled = true
        return trContinue

      discard waitFor app.dispatchTimeoutAsync()
      check simpleCalled == true
      check appCalled == false

      # Setting App-context handler should clear simple handler
      simpleCalled = false
      app.onTimeoutAsync proc(app: AsyncApp): Future[TickResult] {.async.} =
        appCalled = true
        return trContinue

      discard waitFor app.dispatchTimeoutAsync()
      check simpleCalled == false
      check appCalled == true

      # Setting simple handler again should clear App-context handler
      appCalled = false
      app.onTimeoutAsync proc(): Future[TickResult] {.async.} =
        simpleCalled = true
        return trContinue

      discard waitFor app.dispatchTimeoutAsync()
      check simpleCalled == true
      check appCalled == false

    test "onTimeoutAsync replaces previous handler":
      let app = newAsyncApp()
      var firstCalled = false
      var secondCalled = false

      app.onTimeoutAsync proc(app: AsyncApp): Future[TickResult] {.async.} =
        firstCalled = true
        return trContinue

      app.onTimeoutAsync proc(app: AsyncApp): Future[TickResult] {.async.} =
        secondCalled = true
        return trContinue

      # Both are set but neither called; second should have replaced first
      check firstCalled == false
      check secondCalled == false

    test "onTimeoutAsync(nil) resets handler":
      let app = newAsyncApp()
      app.onTimeoutAsync proc(app: AsyncApp): Future[TickResult] {.async.} =
        return trQuit

      check (waitFor app.dispatchTimeoutAsync()) == trQuit

      let nilHandler: proc(app: AsyncApp): Future[TickResult] {.async.} = nil
      app.onTimeoutAsync(nilHandler)
      check (waitFor app.dispatchTimeoutAsync()) == trContinue

    test "onTimeoutAsync(nil) resets simple-form handler":
      let app = newAsyncApp()
      app.onTimeoutAsync proc(): Future[TickResult] {.async.} =
        return trQuit

      check (waitFor app.dispatchTimeoutAsync()) == trQuit

      let nilHandler: proc(): Future[TickResult] {.async.} = nil
      app.onTimeoutAsync(nilHandler)
      check (waitFor app.dispatchTimeoutAsync()) == trContinue

    test "onTimeoutAsync handler can disable timeout by setting 0":
      let app = newAsyncApp()
      app.setApplicationTimeout(100)

      app.onTimeoutAsync proc(app: AsyncApp): Future[TickResult] {.async.} =
        app.setApplicationTimeout(0)
        return trContinue

      check app.getApplicationTimeout() == 100

    test "setApplicationTimeout does not affect handler registration":
      let app = newAsyncApp()
      var handlerSet = false

      app.onTimeoutAsync proc(app: AsyncApp): Future[TickResult] {.async.} =
        handlerSet = true
        return trContinue

      app.setApplicationTimeout(0)
      app.setApplicationTimeout(500)
      # Handler should still be registered regardless of timeout value changes
      check handlerSet == false
      check app.getApplicationTimeout() == 500

    test "onTimeoutAsync legacy bool handler maps false -> trQuit":
      {.push warning[Deprecated]: off.}
      let app = newAsyncApp()
      app.onTimeoutAsync proc(): Future[bool] {.async.} =
        return false
      check (waitFor app.dispatchTimeoutAsync()) == trQuit

      app.onTimeoutAsync proc(app: AsyncApp): Future[bool] {.async.} =
        return true
      check (waitFor app.dispatchTimeoutAsync()) == trContinue
      {.pop.}

    when defined(posix):
      privateAccess(AsyncApp)

      test "resumeAsync restarts the idle clock":
        # Returning from the suspended program counts as activity, so the
        # time spent suspended does not fire the timeout right after resume.
        let app = newAsyncApp()
        discard captureStdout(
          proc() =
            waitFor app.suspendAsync()
        )
        app.timings.lastEventTime = getMonoTime() - initDuration(seconds = 10)
        let beforeResume = getMonoTime()
        discard captureStdout(
          proc() =
            waitFor app.resumeAsync()
        )
        check not app.isSuspended()
        check app.timings.lastEventTime >= beforeResume

      test "resumeAsync without suspend leaves the idle clock alone":
        let app = newAsyncApp()
        let idleSince = getMonoTime() - initDuration(seconds = 10)
        app.timings.lastEventTime = idleSince
        discard captureStdout(
          proc() =
            waitFor app.resumeAsync()
        )
        check app.timings.lastEventTime == idleSince

      test "A slow event handler does not use up the idle time":
        # The idle clock is stamped after the handler returns, so time spent
        # in the handler does not count as idle time.
        let app =
          newAsyncApp(AppConfig(alternateScreen: false, rawMode: false, targetFps: 60))
        app.setApplicationTimeout(100)
        app.onTimeoutAsync proc(): Future[TickResult] {.async.} =
          return trContinue
        var handlerReturnedAt: MonoTime
        app.onEventAsync proc(event: Event): Future[EventResult] {.async.} =
          let busyUntil = getMonoTime() + initDuration(milliseconds = 20)
          while getMonoTime() < busyUntil:
            discard
          handlerReturnedAt = getMonoTime()
          return erContinue
        proc tickOnce() =
          app.inputReader = newAsyncInputReader()
          try:
            discard captureStdout(
              proc() =
                # Sync the resize state with the size seen while stdout is
                # redirected, or the tick reports a spurious resize.
                let size = getTerminalSizeOrDefault()
                app.state.resizeState = initResizeState(size.width, size.height)
                discard waitFor app.tickAsync()
            )
          finally:
            app.inputReader.closeAsyncInputReader()
            app.inputReader = nil

        withStdinInput("a", tickOnce)
        check handlerReturnedAt != default(MonoTime)
        check app.timings.lastEventTime >= handlerReturnedAt

      test "A slow timeout handler does not use up the idle time":
        # Checked on the stamp itself rather than on a second tick, which
        # would depend on how fast the runner is.
        let app =
          newAsyncApp(AppConfig(alternateScreen: false, rawMode: false, targetFps: 60))
        app.setApplicationTimeout(150)
        var handlerReturnedAt: MonoTime
        var timeoutCalls = 0
        app.onTimeoutAsync proc(): Future[TickResult] {.async.} =
          timeoutCalls.inc
          let busyUntil = getMonoTime() + initDuration(milliseconds = 20)
          while getMonoTime() < busyUntil:
            discard
          handlerReturnedAt = getMonoTime()
          return trContinue
        app.timings.lastEventTime = getMonoTime() - initDuration(milliseconds = 300)
        proc tickOnce() =
          app.inputReader = newAsyncInputReader()
          try:
            discard captureStdout(
              proc() =
                let size = getTerminalSizeOrDefault()
                app.state.resizeState = initResizeState(size.width, size.height)
                discard waitFor app.tickAsync()
            )
          finally:
            app.inputReader.closeAsyncInputReader()
            app.inputReader = nil

        withStdinInput("", tickOnce)
        check handlerReturnedAt != default(MonoTime)
        check app.timings.lastEventTime >= handlerReturnedAt
        check timeoutCalls == 1

      test "A closed stdin reaches the global handler once and later ticks wait":
        # A window that consumes every event must not hide the close, and once
        # it is reported the poll waits out the frame instead of spinning.
        let app = newAsyncApp(
          AppConfig(
            alternateScreen: false, rawMode: false, targetFps: 60, windowMode: true
          )
        )
        let window = newWindow(rect(0, 0, 10, 5), "Swallow")
        window.setEventHandler proc(w: Window, e: Event): EventResult =
          erConsume
        discard app.addWindow(window)
        var closedEvents = 0
        app.onEventAsync proc(event: Event): Future[EventResult] {.async.} =
          if event.kind == InputClosed:
            closedEvents.inc
          return erContinue
        var laterTicksMs: int64
        proc tickSome() =
          app.inputReader = newAsyncInputReader()
          try:
            discard captureStdout(
              proc() =
                let size = getTerminalSizeOrDefault()
                app.state.resizeState = initResizeState(size.width, size.height)
                discard waitFor app.tickAsync()
                let started = getMonoTime()
                for _ in 1 .. 5:
                  discard waitFor app.tickAsync()
                laterTicksMs = (getMonoTime() - started).inMilliseconds
            )
          finally:
            app.inputReader.closeAsyncInputReader()
            app.inputReader = nil

        withEndedStdin("", tickSome)
        check closedEvents == 1
        # Five paced ticks at 60 fps take about 80ms; spinning takes under 1ms.
        check laterTicksMs >= 30

      test "A slow resize handler does not use up the idle time":
        let app =
          newAsyncApp(AppConfig(alternateScreen: false, rawMode: false, targetFps: 60))
        # A long timeout leaves room for a slow runner; the clock is backdated,
        # so the test does not wait for it.
        app.setApplicationTimeout(1000)
        var timeoutCalls = 0
        app.onTimeoutAsync proc(): Future[TickResult] {.async.} =
          timeoutCalls.inc
          return trContinue
        var handlerReturnedAt: MonoTime
        app.onEventAsync proc(event: Event): Future[EventResult] {.async.} =
          if event.kind == Resize:
            let busyUntil = getMonoTime() + initDuration(milliseconds = 20)
            while getMonoTime() < busyUntil:
              discard
            handlerReturnedAt = getMonoTime()
          return erContinue
        # Nearly idle: without the stamp the timeout would fire in this tick.
        app.timings.lastEventTime = getMonoTime() - initDuration(milliseconds = 990)
        proc tickOnce() =
          app.inputReader = newAsyncInputReader()
          try:
            discard captureStdout(
              proc() =
                app.state.resizeState = initResizeState(1, 1)
                discard waitFor app.tickAsync()
            )
          finally:
            app.inputReader.closeAsyncInputReader()
            app.inputReader = nil

        withStdinInput("", tickOnce)
        check handlerReturnedAt != default(MonoTime)
        check app.timings.lastEventTime >= handlerReturnedAt
        check timeoutCalls == 0

  suite "AsyncApp handleWindowEvent":
    test "handleWindowEvent with no window mode returns erContinue":
      let app = newAsyncApp()
      let event = Event(kind: Key)
      check app.handleWindowEvent(event) == erContinue

    test "handleWindowEvent with window mode enabled but no handlers":
      let config = AppConfig(windowMode: true)
      let app = newAsyncApp(config)
      let event = Event(kind: Key)
      check app.handleWindowEvent(event) == erContinue

    test "handleWindowEvent with window that has key handler":
      let config = AppConfig(windowMode: true)
      let app = newAsyncApp(config)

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
      let config = AppConfig(windowMode: true)
      let app = newAsyncApp(config)

      let window = newWindow(rect(10, 10, 30, 15), "Test Window")
      window.setMouseHandler(
        proc(w: Window, m: MouseEvent): bool =
          true
      )
      discard app.addWindow(window)

      # Mouse event within window bounds
      let event = Event(kind: Mouse, mouse: MouseEvent(x: 15, y: 12))
      check app.handleWindowEvent(event) == erConsume

    test "handleWindowEvent resize event":
      let config = AppConfig(windowMode: true)
      let app = newAsyncApp(config)

      let window = newWindow(rect(10, 10, 30, 15), "Test Window")
      window.setResizeHandler(
        proc(w: Window, newSize: Size): bool =
          true
      )
      discard app.addWindow(window)

      let event = Event(kind: Resize)
      # Resize is broadcast separately via dispatchResize; handleEvent
      # routes Resize to the focused window which has no event handler
      # for it, so erContinue.
      check app.handleWindowEvent(event) == erContinue
  suite "AsyncApp restoreTerminal":
    test "restoreTerminal does not crash with default config":
      let app = newAsyncApp()
      app.restoreTerminal()

    test "restoreTerminal does not crash with all features enabled":
      let config = AppConfig(
        alternateScreen: true,
        mouseCapture: true,
        rawMode: true,
        bracketedPaste: true,
        focusEvents: true,
      )
      let app = newAsyncApp(config)
      app.restoreTerminal()

    test "restoreTerminal does not crash with no features enabled":
      let config = AppConfig(
        alternateScreen: false,
        mouseCapture: false,
        rawMode: false,
        bracketedPaste: false,
        focusEvents: false,
      )
      let app = newAsyncApp(config)
      app.restoreTerminal()

    when defined(posix):
      privateAccess(AsyncApp)
      privateAccess(AsyncTerminal)

      test "emergencyRestore sends the full reset while runAsync owns the terminal":
        let app = newAsyncApp()
        app.terminalActive = true
        let output = captureStdout(
          proc() =
            app.emergencyRestore()
        )
        check output == EmergencyResetSeq

      test "emergencyRestore falls back to the flag-gated cleanup outside runAsync":
        let app = newAsyncApp()
        let output = captureStdout(
          proc() =
            app.emergencyRestore()
        )
        check output.len > 0
        check not output.contains(EmergencyResetSeq[0])

      test "emergencyRestore falls back to the flag-gated cleanup while suspended":
        let app = newAsyncApp()
        app.terminalActive = true
        discard captureStdout(
          proc() =
            waitFor app.suspendAsync()
        )
        let output = captureStdout(
          proc() =
            app.emergencyRestore()
        )
        check output.len > 0
        check not output.contains(EmergencyResetSeq[0])

    test "restoreTerminal can be called multiple times":
      let app = newAsyncApp()
      app.restoreTerminal()
      app.restoreTerminal()

  suite "AsyncApp Input Reader Lifecycle":
    test "runAsync re-creates a live input reader on a second run":
      ## Regression: cleanup closes the input reader, niling its selector; the
      ## app must also drop the reference so a second `runAsync` builds a fresh
      ## live reader instead of reusing the closed one. Reuse left
      ## `hasDataAvailable` permanently false, silently swallowing all input on
      ## every run after the first.
      let config = AppConfig(alternateScreen: false, rawMode: false, targetFps: 60)
      let app = newAsyncApp(config)

      var liveDuringRun = false
      app.onTickAsync proc(app: AsyncApp): Future[bool] {.async.} =
        liveDuringRun = app.isInputReaderLive()
        app.quit()
        return true

      # First run: reader is live mid-run, then dropped on completion.
      waitFor app.runAsync()
      check liveDuringRun == true
      check app.isInputReaderLive() == false

      # Second run must rebuild a live reader rather than reuse the closed one.
      liveDuringRun = false
      waitFor app.runAsync()
      check liveDuringRun == true
      check app.isInputReaderLive() == false

  suite "AsyncApp run lifecycle":
    privateAccess(AsyncApp)

    test "A quit from the previous run does not end the next run":
      let config = AppConfig(alternateScreen: true, rawMode: false, targetFps: 60)
      let app = newAsyncApp(config)

      var ticks = 0
      app.onTickAsync proc(app: AsyncApp): Future[bool] {.async.} =
        inc ticks
        if ticks == 3:
          app.quit()
        return true

      waitFor app.runAsync()
      check ticks == 3
      check app.state.shouldQuit == false

      # The second run must keep ticking until its own quit.
      ticks = 0
      waitFor app.runAsync()
      check ticks == 3

    test "A quit before runAsync still ends the first run":
      let config = AppConfig(alternateScreen: true, rawMode: false, targetFps: 60)
      let app = newAsyncApp(config)

      var ticks = 0
      app.onTickAsync proc(app: AsyncApp): Future[bool] {.async.} =
        inc ticks
        return true

      app.quit()
      waitFor app.runAsync()
      check ticks == 1
      check app.state.shouldQuit == false

    when defined(posix):
      test "Each run clears the screen once and draws its first frame":
        # The first frame is a diff against the screen setup cleared, so it
        # does not clear again, and the next run does not diff against the
        # last one.
        var app: AsyncApp
        var outputs: seq[string]
        proc runOnce() =
          outputs.add captureStdout(
            proc() =
              # Created on the pipe, so its buffer has the pipe's fallback size.
              if app.isNil:
                app = newAsyncApp(
                  AppConfig(alternateScreen: false, rawMode: false, targetFps: 60)
                )
                app.onRenderAsync proc(buffer: var Buffer, app: AsyncApp) =
                  buffer.setString(0, 0, "hello")
                  app.quit()
              waitFor app.runAsync()
          )

        withStdinInput("", runOnce)
        withStdinInput("", runOnce)
        check outputs.len == 2
        for output in outputs:
          check output.count(ClearScreenSeq) == 1
          check "hello" in output

      test "A resize clears the screen once":
        # A frame is on screen first, so the clear and the repaint in `output`
        # come from the resize.
        var app: AsyncApp
        var output: string
        proc drawThenResize() =
          discard captureStdout(
            proc() =
              # Created on the pipe, so the frame and the resize share its size.
              app = newAsyncApp(
                AppConfig(alternateScreen: false, rawMode: false, targetFps: 60)
              )
              app.onRenderAsync proc(buffer: var Buffer, app: AsyncApp) =
                buffer.setString(0, 0, "hello")
              discard waitFor app.renderAsync()
          )
          app.inputReader = newAsyncInputReader()
          try:
            output = captureStdout(
              proc() =
                app.state.resizeState = initResizeState(1, 1)
                discard waitFor app.tickAsync()
            )
          finally:
            app.inputReader.closeAsyncInputReader()
            app.inputReader = nil

        withStdinInput("", drawThenResize)
        check output.count(ClearScreenSeq) == 1
        check "hello" in output

    test "Idle time before runAsync does not fire the timeout":
      let config = AppConfig(alternateScreen: true, rawMode: false, targetFps: 60)
      let app = newAsyncApp(config)
      app.setApplicationTimeout(1000)

      var timeouts = 0
      app.onTimeoutAsync proc(): Future[TickResult] {.async.} =
        inc timeouts
        return trContinue

      var ticks = 0
      app.onTickAsync proc(app: AsyncApp): Future[bool] {.async.} =
        inc ticks
        if ticks == 3:
          app.quit()
        return true

      # Stand in for a long gap since `newAsyncApp` or the previous run.
      app.timings.lastEventTime = getMonoTime() - initDuration(seconds = 10)
      waitFor app.runAsync()
      check timeouts == 0

      app.timings.lastEventTime = getMonoTime() - initDuration(seconds = 10)
      ticks = 0
      waitFor app.runAsync()
      check timeouts == 0

    test "setupAsync restarts the idle clock":
      # The run-based test above passes without the reset when stdin is
      # readable (e.g. /dev/null): each poll then counts as an event. Check
      # `setupAsync` itself so the result does not depend on stdin.
      let config = AppConfig(alternateScreen: true, rawMode: false, targetFps: 60)
      let app = newAsyncApp(config)
      app.timings.lastEventTime = getMonoTime() - initDuration(seconds = 10)
      try:
        waitFor app.setupAsync()
      finally:
        waitFor cleanupQuietly(app)
        app.inputReader.closeAsyncInputReader()
        app.inputReader = nil
      check getMonoTime() - app.timings.lastEventTime < initDuration(seconds = 1)

  when hasChronos:
    import chronos

    suite "AsyncApp Shutdown and Cancellation":
      test "shutdownAsync is a no-op when runAsync has not started":
        let app = newAsyncApp()
        waitFor shutdownAsync(app)
        check app.isRunning() == false

      test "shutdownAsync cancels a running loop and awaits cleanup":
        let config = AppConfig(alternateScreen: false, rawMode: false, targetFps: 60)
        let app = newAsyncApp(config)
        let runFut = app.runAsync()

        # Let the loop enter pollEventsAsync at least once.
        waitFor sleepAsync(50.milliseconds)
        check app.isRunning() == true

        waitFor shutdownAsync(app)

        # cleanup ran in finally before shutdownAsync returned.
        check app.isRunning() == false

        # The original runAsync future surfaces the cancellation.
        expect CancelledError:
          waitFor runFut

      test "shutdownAsync called twice does not raise":
        let config = AppConfig(alternateScreen: false, rawMode: false, targetFps: 60)
        let app = newAsyncApp(config)
        let runFut = app.runAsync()
        waitFor sleepAsync(50.milliseconds)

        let f1 = shutdownAsync(app)
        let f2 = shutdownAsync(app)
        waitFor f1
        waitFor f2

        # Drain the runFuture to surface the cancellation.
        expect CancelledError:
          waitFor runFut
        check app.isRunning() == false

      test "shutdownAsync after normal quit is a no-op":
        let config = AppConfig(alternateScreen: false, rawMode: false, targetFps: 60)
        let app = newAsyncApp(config)
        app.onTickAsync proc(app: AsyncApp): Future[bool] {.async.} =
          app.quit()
          return true
        let runFut = app.runAsync()
        waitFor runFut
        check app.isRunning() == false

        # runFuture is nil after runAsync returns — shutdownAsync no-ops.
        waitFor shutdownAsync(app)

      test "installSignalHandler installs and removes without crashing":
        let config = AppConfig(
          alternateScreen: false,
          rawMode: false,
          targetFps: 60,
          installSignalHandler: true,
        )
        let app = newAsyncApp(config)
        let runFut = app.runAsync()
        waitFor sleepAsync(50.milliseconds)

        # We do not raise SIGTERM to avoid interfering with the test
        # process; just verify install + remove happens around the run.
        waitFor shutdownAsync(app)
        expect CancelledError:
          waitFor runFut
        check app.isRunning() == false

      when defined(posix):
        test "stopSignal reports the signal that cancelled the run":
          let config = AppConfig(alternateScreen: false, rawMode: false, targetFps: 60)
          let app = newAsyncApp(config)
          let runFut = app.runAsync()
          waitFor sleepAsync(50.milliseconds)

          onSigint(cast[pointer](app))
          # A later signal does not replace the first one.
          onSigterm(cast[pointer](app))
          expect CancelledError:
            waitFor runFut
          check app.isRunning() == false
          check app.stopSignal == SIGINT

        test "stopSignal is 0 for shutdownAsync and resets on the next run":
          let config = AppConfig(alternateScreen: false, rawMode: false, targetFps: 60)
          let app = newAsyncApp(config)
          let first = app.runAsync()
          waitFor sleepAsync(50.milliseconds)
          onSigterm(cast[pointer](app))
          expect CancelledError:
            waitFor first
          check app.stopSignal == SIGTERM

          let second = app.runAsync()
          waitFor sleepAsync(50.milliseconds)
          check app.stopSignal == 0
          waitFor shutdownAsync(app)
          expect CancelledError:
            waitFor second
          check app.stopSignal == 0

        test "Signal during shutdownAsync is not recorded":
          let config = AppConfig(alternateScreen: false, rawMode: false, targetFps: 60)
          let app = newAsyncApp(config)
          let runFut = app.runAsync()
          waitFor sleepAsync(50.milliseconds)

          let shutdown = shutdownAsync(app)
          onSigint(cast[pointer](app))
          waitFor shutdown
          expect CancelledError:
            waitFor runFut
          check app.stopSignal == 0

        test "Signal during cleanup is not recorded":
          privateAccess(AsyncApp)
          let config = AppConfig(alternateScreen: false, rawMode: false, targetFps: 60)
          let app = newAsyncApp(config)
          let runFut = app.runAsync()
          waitFor sleepAsync(50.milliseconds)

          # What runAsyncInner's finally sets before cleanup starts.
          app.runEnding = true
          # Not recorded, but still cancels (breaks a stuck cleanup).
          onSigint(cast[pointer](app))
          expect CancelledError:
            waitFor runFut
          check app.stopSignal == 0

        test "exitIfStoppedBySignal returns when no signal was caught":
          let app = newAsyncApp()
          app.exitIfStoppedBySignal()
          check app.stopSignal == 0

        test "exitIfStoppedBySignal ends the process by the signal":
          privateAccess(AsyncApp)
          let pid = fork()
          require pid >= 0
          if pid == 0:
            # Blocked, as a leftover chronos mask would leave it.
            var mask, oldMask: Sigset
            discard sigemptyset(mask)
            discard sigaddset(mask, SIGTERM)
            discard pthread_sigmask(SIG_BLOCK, mask, oldMask)
            let app = newAsyncApp()
            app.caughtSignal = SIGTERM
            app.exitIfStoppedBySignal()
            exitnow(0) # not reached
          var status: cint
          check waitpid(pid, status, 0) == pid
          check WIFSIGNALED(status)
          check WTERMSIG(status) == SIGTERM

        test "Signal after app.quit() still stops a stuck tick":
          var quitTickEntered = false
          let config = AppConfig(alternateScreen: false, rawMode: false, targetFps: 60)
          let app = newAsyncApp(config)
          # Quit, then stay in the tick so the quit never takes effect.
          app.onTickAsync proc(app: AsyncApp): Future[bool] {.async.} =
            if not quitTickEntered:
              quitTickEntered = true
              app.quit()
              await sleepAsync(10.seconds)
            return true
          let runFut = app.runAsync()
          waitFor sleepAsync(50.milliseconds)
          require quitTickEntered

          onSigint(cast[pointer](app))
          expect CancelledError:
            waitFor runFut
          # Recorded because it is what stopped the run.
          check app.stopSignal == SIGINT

        test "runAsync marks the run as ending before cleanup":
          privateAccess(AsyncApp)
          let config = AppConfig(alternateScreen: false, rawMode: false, targetFps: 60)
          let app = newAsyncApp(config)
          app.onTickAsync proc(app: AsyncApp): Future[bool] {.async.} =
            app.quit()
            return true
          waitFor app.runAsync()
          check app.runEnding

        test "exitIfStoppedBySignal returns while runAsync owns the terminal":
          privateAccess(AsyncApp)
          let config = AppConfig(alternateScreen: false, rawMode: false, targetFps: 60)
          let app = newAsyncApp(config)
          let runFut = app.runAsync()
          waitFor sleepAsync(50.milliseconds)
          app.caughtSignal = SIGTERM
          app.exitIfStoppedBySignal() # must not kill the test process
          waitFor shutdownAsync(app)
          expect CancelledError:
            waitFor runFut

        test "exitIfStoppedBySignal skips the app handler of a pending signal":
          privateAccess(AsyncApp)
          let pid = fork()
          require pid >= 0
          if pid == 0:
            proc appHandler(sig: cint) {.noconv.} =
              exitnow(42)

            # sigaction rather than signal: Nim 2.0's posix.signal returns void.
            var act: Sigaction
            act.sa_handler = appHandler
            discard sigemptyset(act.sa_mask)
            discard sigaction(SIGTERM, act, nil)
            var mask, oldMask: Sigset
            discard sigemptyset(mask)
            discard sigaddset(mask, SIGTERM)
            discard pthread_sigmask(SIG_BLOCK, mask, oldMask)
            # Pending while blocked; released by the helper's unblock.
            discard kill(getpid(), SIGTERM)
            let app = newAsyncApp()
            app.caughtSignal = SIGTERM
            app.exitIfStoppedBySignal()
            exitnow(0) # not reached
          var status: cint
          check waitpid(pid, status, 0) == pid
          check WIFSIGNALED(status)
          check WTERMSIG(status) == SIGTERM

        test "Cooperative fallback keeps the first signal":
          privateAccess(AsyncApp)
          # runFuture is nil: the handler falls back to shouldQuit.
          let app = newAsyncApp()
          onSigint(cast[pointer](app))
          onSigterm(cast[pointer](app))
          check app.caughtSignal == SIGINT
          check app.state.shouldQuit

        test "A real SIGTERM cancels the run and sets stopSignal":
          privateAccess(AsyncApp)
          let config = AppConfig(
            alternateScreen: false,
            rawMode: false,
            targetFps: 60,
            installSignalHandler: true,
          )
          let app = newAsyncApp(config)
          let runFut = app.runAsync()
          waitFor sleepAsync(50.milliseconds)
          # Without a handler, SIGTERM would kill the test binary.
          require app.signalHandles.len > 0

          check posix.kill(getpid(), SIGTERM) == 0
          expect CancelledError:
            waitFor runFut
          check app.stopSignal == SIGTERM
          check app.signalHandles.len == 0

        test "A SIGINT while suspended goes to the other program only":
          privateAccess(AsyncApp)
          let config = AppConfig(
            alternateScreen: false,
            rawMode: false,
            targetFps: 60,
            installSignalHandler: true,
          )
          let app = newAsyncApp(config)
          let runFut = app.runAsync()
          waitFor sleepAsync(50.milliseconds)
          require app.signalHandles.len == 2

          waitFor app.suspendAsync()
          require app.sigintLent
          check posix.kill(getpid(), SIGINT) == 0
          # The child must not inherit a blocked or ignored SIGINT.
          check execShellCmd("kill -INT $$; exit 0") != 0
          waitFor sleepAsync(50.milliseconds)
          waitFor app.resumeAsync()
          waitFor sleepAsync(50.milliseconds)
          check not runFut.finished()
          check app.stopSignal == 0

          # Watched again after the resume.
          require app.signalHandles.len == 2
          check posix.kill(getpid(), SIGINT) == 0
          expect CancelledError:
            waitFor runFut
          check app.stopSignal == SIGINT

        test "A SIGINT from before the suspend is done stops the app":
          privateAccess(AsyncApp)
          let config = AppConfig(
            alternateScreen: false,
            rawMode: false,
            targetFps: 60,
            installSignalHandler: true,
          )
          let app = newAsyncApp(config)
          let runFut = app.runAsync()
          waitFor sleepAsync(50.milliseconds)
          require app.signalHandles.len == 2

          # No poll in between, so the signal is still pending.
          check posix.kill(getpid(), SIGINT) == 0
          app.lendSigint()
          when defined(linux):
            require not app.sigintLent
            expect CancelledError:
              waitFor runFut
            check app.stopSignal == SIGINT
          else:
            app.quit()
            waitFor runFut

        test "A suspend that is done after the run started to end keeps SIGINT":
          privateAccess(AsyncApp)
          let config = AppConfig(
            alternateScreen: false,
            rawMode: false,
            targetFps: 60,
            installSignalHandler: true,
          )
          let app = newAsyncApp(config)
          let runFut = app.runAsync()
          waitFor sleepAsync(50.milliseconds)
          require app.signalHandles.len == 2

          app.runEnding = true
          waitFor app.suspendAsync()
          check app.isSuspended
          check not app.sigintLent
          check app.signalHandles.len == 2
          app.quit()
          waitFor runFut

        test "A run that ends while suspended puts the SIGINT action back":
          privateAccess(AsyncApp)
          proc currentHandler(): auto =
            var ignore, current: Sigaction
            ignore.sa_handler = SIG_IGN
            discard sigemptyset(ignore.sa_mask)
            discard sigaction(SIGINT, ignore, current)
            discard sigaction(SIGINT, current, nil)
            current.sa_handler

          let before = currentHandler()
          let config = AppConfig(
            alternateScreen: false,
            rawMode: false,
            targetFps: 60,
            installSignalHandler: true,
          )
          let app = newAsyncApp(config)
          let runFut = app.runAsync()
          waitFor sleepAsync(50.milliseconds)
          waitFor app.suspendAsync()
          require app.sigintLent

          check posix.kill(getpid(), SIGTERM) == 0
          expect CancelledError:
            waitFor runFut
          check app.stopSignal == SIGTERM
          check not app.sigintLent
          check currentHandler() == before
          var mask, none: Sigset
          discard sigemptyset(none)
          discard pthread_sigmask(SIG_BLOCK, none, mask)
          check sigismember(mask, SIGINT) == 0

  when not hasChronos:
    suite "AsyncApp shutdownAsync availability":
      test "shutdownAsync is not declared under non-chronos backends":
        check not declared(shutdownAsync)

      test "stopSignal is always 0 under non-chronos backends":
        check newAsyncApp().stopSignal == 0

  suite "quickRunAsync signature":
    test "quickRunAsync function signature":
      # Test that quickRunAsync exists and has correct signature
      # We can't actually run it in tests, but we can verify it compiles
      when declared(quickRunAsync):
        check true

        # Test that the function type matches expected signature
        proc testEventHandler(event: Event): Future[bool] {.async.} =
          return false

        proc testRenderHandler(buffer: var Buffer) =
          discard

        proc testEventHandlerWithApp(
            event: Event, app: AsyncApp
        ): Future[bool] {.async.} =
          return false

        proc testRenderHandlerWithApp(buffer: var Buffer, app: AsyncApp) =
          discard

        # Verify overload resolution selects the correct overload for each
        # handler shape. `compiles` is a compile-time check — quickRunAsync
        # itself cannot be invoked in tests because it drives a real terminal.
        check compiles(quickRunAsync(testEventHandler, testRenderHandler))
        check compiles(quickRunAsync(testEventHandlerWithApp, testRenderHandlerWithApp))

        # Mixing basic and App-aware handlers must not match any overload
        check not compiles(quickRunAsync(testEventHandler, testRenderHandlerWithApp))
        check not compiles(quickRunAsync(testEventHandlerWithApp, testRenderHandler))
      else:
        fail("quickRunAsync should be available")

  suite "AsyncApp inline viewport":
    privateAccess(AsyncApp)
    privateAccess(AsyncTerminal)

    test "newAsyncApp rejects an inline viewport shorter than 1 row":
      expect ValueError:
        discard newAsyncApp(
          DefaultAppConfig.withViewport(Viewport(kind: vkInline, height: 0))
        )

    when defined(posix):
      proc inlineApp(height: int): AsyncApp =
        # As in the sync suite: `alternateScreen` stays on, raw mode is off.
        newAsyncApp(
          DefaultAppConfig.withRawMode(false).withViewport(
            Viewport(kind: vkInline, height: height)
          )
        )

      test "a run starts at the cursor row and leaves the cursor below the frame":
        var output: string
        let ran = withRawPty(
          20,
          10,
          "\e[3;5R",
          output,
          proc() =
            let app = inlineApp(3)
            app.onRenderAsync proc(buffer: var Buffer, app: AsyncApp) =
              check buffer.area == rect(0, 0, 20, 3)
              buffer.setString(0, 0, "hello")
              app.quit()
            waitFor(app.runAsync()),
        )
        if not ran:
          skip()
        else:
          check AlternateScreenEnter notin output
          check ClearScreenSeq notin output
          check CursorPositionQuerySeq & "\n\n\n" & makeResetAndClearBelowSeq(3) in
            output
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
            withStdinInput(
              "",
              proc() =
                let app = inlineApp(3)
                app.onRenderAsync proc(buffer: var Buffer, app: AsyncApp) =
                  buffer.setString(0, 0, "hello")
                  app.quit()
                waitFor(app.runAsync()),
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
            app.onEventAsync proc(event: Event): Future[EventResult] {.async.} =
              if event.kind == EventKind.Key and event.key.char == "x":
                text = "pressed"
                return erQuit
              return erContinue
            app.onRenderAsync proc(buffer: var Buffer) =
              buffer.setString(0, 0, text)
            waitFor(app.runAsync()),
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
            app.onRenderAsync proc(buffer: var Buffer, app: AsyncApp) =
              inc renders
              app.quit()
            waitFor(app.runAsync()),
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
            app.onEventAsync proc(event: Event): Future[EventResult] {.async.} =
              if event.kind == EventKind.Key and event.key.char == "x":
                resizePty(master, 20, 6)
                typeInto(master, "\e[1;1R")
                return erQuit
              return erContinue
            waitFor(app.runAsync()),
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
            app.onRenderAsync proc(buffer: var Buffer) =
              inc renders
              buffer.setString(0, 0, "hello")
              if renders == 1:
                resizePty(master, 20, 6)
                typeInto(master, "\e[1;1R")
                app.quit()
            waitFor(app.runAsync()),
        )
        if not ran:
          skip()
        else:
          check renders == 2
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
            app.onEventAsync proc(
                event: Event, app: AsyncApp
            ): Future[EventResult] {.async.} =
              if event.kind == EventKind.Key and event.key.char == "x":
                resizePty(master, 20, 6)
                resized = true
                app.quit()
              return erContinue
            app.onTickAsync proc(app: AsyncApp): Future[TickResult] {.async.} =
              if resized:
                typeInto(master, "\e[1;1R")
                resized = false
              return trContinue
            app.onRenderAsync proc(buffer: var Buffer) =
              inc renders
              buffer.setString(0, 0, "hello")
            waitFor(app.runAsync()),
        )
        if not ran:
          skip()
        else:
          check renders == 1
          let clear = output.rfind(makeResetAndClearBelowSeq(0))
          check clear >= 0
          check "hello" in output[max(clear, 0) .. ^1]

      test "a quit when the size cannot be read is not taken for a resize":
        var output: string
        var raised = false
        var app: AsyncApp
        let ran = withRawPty(
          20,
          10,
          "\e[3;1Rx",
          output,
          proc() =
            app = inlineApp(3)
            var fds: array[2, cint]
            doAssert pipe(fds) == 0
            app.onEventAsync proc(event: Event): Future[EventResult] {.async.} =
              if event.kind == EventKind.Key and event.key.char == "x":
                discard dup2(fds[1], STDOUT_FILENO)
                return erQuit
              return erContinue
            try:
              waitFor app.runAsync()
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

      proc holdStdoutLock(release: Future[void]) {.async.} =
        withStdoutLock:
          await release

      template withInlineSetup(app: AsyncApp, body: untyped) =
        app.inputReader = newAsyncInputReader()
        try:
          waitFor app.setupAsync()
          body
        finally:
          waitFor app.cleanupAsync()
          app.inputReader.closeAsyncInputReader()
          app.inputReader = nil

      test "a quit from another task while the frame is written gets a last frame":
        var output: string
        var renders = 0
        let ran = withRawPty(
          20,
          10,
          output,
          proc(master: cint) =
            typeInto(master, "\e[3;1R")
            let app = inlineApp(3)
            app.onRenderAsync proc(buffer: var Buffer) =
              inc renders
            app.withInlineSetup:
              let release = newFuture[void]("release")
              let holder = holdStdoutLock(release)
              # The frame is built, then waits for the lock to be written.
              let frame = app.renderAsync()
              app.quit()
              release.complete()
              discard waitFor frame
              waitFor holder
              waitFor app.drawLastFrameAsync()
              check(renders == 2),
        )
        if not ran:
          skip()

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
            app.onRenderAsync proc(buffer: var Buffer, app: AsyncApp) =
              inc renders
              if quitInRender:
                app.quit()
            app.onEventAsync proc(event: Event): Future[EventResult] {.async.} =
              if event.kind == EventKind.Key and event.key.char == "x":
                return erQuit
              return erContinue
            typeInto(master, "\e[1;1R")
            waitFor app.runAsync()
            check renders == 1

            quitInRender = false
            typeInto(master, "\e[1;1Rx")
            waitFor app.runAsync()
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
            app.withInlineSetup:
              check app.terminal.screen.originRow == 2
              discard waitFor app.renderAsync()

              resizePty(master, 20, 5)
              typeInto(master, "\e[5;1R")
              waitFor app.handleResizeAsync()
              check app.terminal.screen.originRow == 0
              check app.getBuffer().area == rect(0, 0, 20, 5)
              discard waitFor app.renderAsync()

              resizePty(master, 20, 10)
              typeInto(master, "\e[1;1R")
              waitFor app.handleResizeAsync()
              check app.terminal.screen.originRow == 0
              check(app.getBuffer().area == rect(0, 0, 20, 8)),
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
            app.withInlineSetup:
              app.terminal.cursorReplies = false
              resizePty(master, 20, 6)
              waitFor app.handleResizeAsync()
              check(app.terminal.screen.originRow == 3),
        )
        if not ran:
          skip()
        else:
          check output.count(CursorPositionQuerySeq) == 1
          # Only setup's 2 and the exit move's.
          check output.count('\n') == 3
          check makeResetAndClearBelowSeq(3) in output

      test "the blocking restore moves the cursor below the viewport once":
        var output: string
        let ran = withRawPty(
          20,
          10,
          "\e[3;1R",
          output,
          proc() =
            let app = inlineApp(3)
            app.inputReader = newAsyncInputReader()
            try:
              waitFor app.setupAsync()
              app.restoreTerminal()
              app.restoreTerminal()
            finally:
              app.inputReader.closeAsyncInputReader()
              app.inputReader = nil,
        )
        if not ran:
          skip()
        else:
          check output.count(makeCursorPositionSeq(0, 4) & "\r\n") == 1

  when defined(posix):
    suite "AsyncApp renderNow":
      test "a handler draws a frame before it returns":
        var calls = 0
        var drawn = false
        var framesBefore, framesAfter: int
        var output: string
        proc runOnce() =
          output = captureStdout(
            proc() =
              let app = newAsyncApp(
                AppConfig(alternateScreen: false, rawMode: false, targetFps: 60)
              )
              var label = "start"
              app.onRenderAsync proc(buffer: var Buffer) =
                buffer.setString(0, 0, label)
              app.onEventAsync proc(
                  event: Event, app: AsyncApp
              ): Future[EventResult] {.async.} =
                label = "waiting"
                framesBefore = app.getFrameCount()
                inc calls
                drawn = app.renderNow()
                framesAfter = app.getFrameCount()
                label = "done"
                app.quit()
                return erContinue
              waitFor app.runAsync()
          )

        withStdinInput("a", runOnce)
        check calls == 1
        check drawn
        check framesAfter == framesBefore + 1
        # Only `renderNow` can have drawn it: the loop draws after the handler.
        check "waiting" in output

      test "outside a run it draws nothing":
        let app = newAsyncApp(AppConfig(alternateScreen: false, rawMode: false))
        var renders = 0
        app.onRenderAsync proc(buffer: var Buffer) =
          inc renders
        var drawn = true
        let output = captureStdout(
          proc() =
            drawn = app.renderNow()
        )
        check not drawn
        check renders == 0
        check output == ""

      test "it draws nothing while another writer holds stdout":
        var calls = 0
        var drawn = true
        var rendersInside = -1
        var renders = 0
        proc runOnce() =
          discard captureStdout(
            proc() =
              let app = newAsyncApp(
                AppConfig(alternateScreen: false, rawMode: false, targetFps: 60)
              )
              app.onRenderAsync proc(buffer: var Buffer) =
                inc renders
              app.onEventAsync proc(
                  event: Event, app: AsyncApp
              ): Future[EventResult] {.async.} =
                let before = renders
                withStdoutLock:
                  inc calls
                  drawn = app.renderNow()
                rendersInside = renders - before
                app.quit()
                return erContinue
              waitFor app.runAsync()
          )

        withStdinInput("a", runOnce)
        check calls == 1
        check not drawn
        check rendersInside == 0

      test "a change after quit and renderNow still gets a last inline frame":
        var output: string
        var drawn = false
        let ran = withRawPty(
          30,
          10,
          output,
          proc(master: cint) =
            let app = newAsyncApp(
              DefaultAppConfig.withRawMode(false).withViewport(
                Viewport(kind: vkInline, height: 2)
              )
            )
            var label = "start"
            app.onRenderAsync proc(buffer: var Buffer) =
              buffer.setString(0, 0, label)
            app.onEventAsync proc(
                event: Event, app: AsyncApp
            ): Future[EventResult] {.async.} =
              if event.kind == EventKind.Key and event.key.char == "x":
                app.quit()
                label = "formatting"
                drawn = app.renderNow()
                label = "saved"
              return erContinue
            typeInto(master, "\e[1;1R" & "x")
            waitFor(app.runAsync()),
        )
        if not ran:
          skip()
        else:
          check drawn
          check "formatting" in output
          check "saved" in output

    suite "AsyncApp suspended loop":
      privateAccess(AsyncApp)
      privateAccess(AsyncTerminal)

      type Seen = ref object
        suspendOn: string ## The key whose handler suspends the app.
        keys: string
        resizes, timeouts, ticks, renders: int

      proc watchedApp(seen: Seen): AsyncApp =
        result =
          newAsyncApp(AppConfig(alternateScreen: false, rawMode: false, targetFps: 60))
        result.onEventAsync proc(
            event: Event, app: AsyncApp
        ): Future[EventResult] {.async.} =
          if event.kind == Resize:
            inc seen.resizes
          elif event.kind == EventKind.Key:
            seen.keys.add event.key.char
            if event.key.char == seen.suspendOn:
              await app.suspendAsync()
          return erContinue
        result.onTimeoutAsync proc(): Future[TickResult] {.async.} =
          inc seen.timeouts
          return trContinue
        result.onTickAsync proc(): Future[TickResult] {.async.} =
          inc seen.ticks
          return trContinue
        result.onRenderAsync proc(buffer: var Buffer) =
          inc seen.renders

      template withReader(app: AsyncApp, body: untyped) =
        app.inputReader = newAsyncInputReader()
        try:
          let size = getTerminalSizeOrDefault()
          app.state.resizeState = initResizeState(size.width, size.height)
          body
        finally:
          app.inputReader.closeAsyncInputReader()
          app.inputReader = nil

      test "ticks leave the terminal alone until the app resumes":
        let seen = Seen()
        let app = watchedApp(seen)
        app.setApplicationTimeout(100)
        var whileSuspended: Seen
        var output = "unset"
        proc run() =
          discard captureStdout(
            proc() =
              app.withReader:
                waitFor app.suspendAsync()
                app.state.resizeState = initResizeState(1, 1)
                app.timings.lastEventTime =
                  getMonoTime() - initDuration(milliseconds = 300)
                output = captureStdout(
                  proc() =
                    for _ in 1 .. 3:
                      check waitFor app.tickAsync()
                )
                whileSuspended = Seen()
                whileSuspended[] = seen[]

                waitFor app.resumeAsync()
                check waitFor app.tickAsync()
          )

        withStdinInput("a", run)
        check output == ""
        check whileSuspended[] == Seen(ticks: 3)[]
        # Nothing was lost: the key and the resize come after the resume.
        check seen.keys == "a"
        check seen.resizes == 1
        check seen.timeouts == 0

      test "a resume during a suspended tick reports the resize before drawing":
        for viaFrame in [false, true]:
          checkpoint "viaFrame: " & $viaFrame
          let seen = Seen()
          let app = watchedApp(seen)
          var resizesAtRender = -1
          app.onRenderAsync proc(buffer: var Buffer) =
            if resizesAtRender < 0:
              resizesAtRender = seen.resizes
          if viaFrame:
            app.onFrameAsync proc(area: Rect, app: AsyncApp) =
              if app.isSuspended:
                waitFor app.resumeAsync()
          proc run() =
            discard captureStdout(
              proc() =
                app.withReader:
                  waitFor app.suspendAsync()
                  app.state.resizeState = initResizeState(1, 1)
                  let tick = app.tickAsync()
                  if not viaFrame:
                    waitFor app.resumeAsync()
                  check waitFor tick
                  for _ in 1 .. 5:
                    check waitFor app.tickAsync()
            )

          withStdinInput("", run)
          check not app.isSuspended
          check resizesAtRender == 1

      type ResizeLog = ref object
        master: cint
        steady: bool ## Resize again on every resize event
        cols: int
        entries: seq[string]

      proc resizingApp(log: ResizeLog): AsyncApp =
        ## A key suspends the app, resizes the terminal and resumes; "q" then
        ## quits.
        log.cols = 90
        result =
          newAsyncApp(AppConfig(alternateScreen: false, rawMode: false, targetFps: 60))
        result.onEventAsync proc(
            event: Event, app: AsyncApp
        ): Future[EventResult] {.async.} =
          if event.kind == Resize:
            log.entries.add "resize"
            if log.steady:
              inc log.cols
              resizePty(log.master, log.cols, 30)
          elif event.kind == EventKind.Key:
            await app.suspendAsync()
            resizePty(log.master, log.cols, 30)
            await app.resumeAsync()
            if event.key.char == "q":
              app.quit()
          return erContinue
        result.onRenderAsync proc(buffer: var Buffer) =
          log.entries.add $buffer.area.width & "x" & $buffer.area.height

      proc runOnPty(log: ResizeLog, app: AsyncApp, body: proc()): bool =
        var output: string
        withRawPty(
          100,
          40,
          output,
          proc(master: cint) =
            log.master = master
            app.withReader:
              body(),
        )

      test "a resize while a handler has the app suspended comes before the frame":
        let log = ResizeLog()
        let app = resizingApp(log)
        if not runOnPty(
          log,
          app,
          proc() =
            typeInto(log.master, "a")
            check waitFor app.tickAsync()
            check log.entries.len == 0
            check waitFor app.tickAsync()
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
              check waitFor app.tickAsync()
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
            check not waitFor app.tickAsync()
          ,
        ):
          skip()
        else:
          check log.entries.len == 1

      test "a suspend while the tick polls stops the rest of the tick":
        for input in ["", "x"]:
          checkpoint "input: " & input
          let seen = Seen()
          let app = watchedApp(seen)
          app.setApplicationTimeout(100)
          app.timings.lastEventTime = getMonoTime() - initDuration(milliseconds = 300)
          proc run() =
            discard captureStdout(
              proc() =
                app.withReader:
                  # The poll yields to other tasks before it looks at stdin.
                  let tick = app.tickAsync()
                  waitFor app.suspendAsync()
                  check waitFor tick
            )

          withStdinInput(input, run)
          check seen[] == Seen(ticks: 1)[]

      test "a resume during a suspend runs after it":
        let seen = Seen()
        let app = watchedApp(seen)
        proc run() =
          discard captureStdout(
            proc() =
              app.withReader:
                let suspend = app.suspendAsync()
                check not suspend.finished
                let resume = app.resumeAsync()
                check app.terminal.isLent
                waitFor suspend
                waitFor resume
                check not app.isSuspended
                check waitFor app.tickAsync()
          )

        withStdinInput("a", run)
        check seen.keys == "a"

      test "a resume after restoreTerminal gives the terminal back to the loop":
        for emergency in [false, true]:
          checkpoint "emergency: " & $emergency
          let seen = Seen()
          let app = watchedApp(seen)
          app.terminalActive = true
          proc run() =
            discard captureStdout(
              proc() =
                app.withReader:
                  waitFor app.suspendAsync()
                  if emergency:
                    app.emergencyRestore()
                  else:
                    app.restoreTerminal()
                  check app.isSuspended
                  check waitFor app.tickAsync()
                  check seen[] == Seen(ticks: 1)[]
                  waitFor app.resumeAsync()
                  check not app.isSuspended
                  check waitFor app.tickAsync()
            )

          withStdinInput("a", run)
          check seen.keys == "a"

      test "a handler that suspends keeps the later events for the resume":
        let seen = Seen(suspendOn: "a")
        let app = watchedApp(seen)
        var keysWhileSuspended: string
        var rendersWhileSuspended = -1
        proc run() =
          discard captureStdout(
            proc() =
              app.withReader:
                check waitFor app.tickAsync()
                check waitFor app.tickAsync()
                keysWhileSuspended = seen.keys
                rendersWhileSuspended = seen.renders
                waitFor app.resumeAsync()
                check waitFor app.tickAsync()
          )

        withStdinInput("ab", run)
        check keysWhileSuspended == "a"
        check rendersWhileSuspended == 0
        check seen.keys == "ab"

      test "the tick handler can resume or quit":
        let app =
          newAsyncApp(AppConfig(alternateScreen: false, rawMode: false, targetFps: 60))
        var ticks = 0
        var resumed = false
        app.onTickAsync proc(app: AsyncApp): Future[TickResult] {.async.} =
          inc ticks
          case ticks
          of 1, 3:
            await app.suspendAsync()
          of 2:
            await app.resumeAsync()
            resumed = not app.isSuspended
          else:
            app.quit()
          return trContinue
        proc run() =
          discard captureStdout(
            proc() =
              waitFor app.runAsync()
          )

        withStdinInput("", run)
        check resumed
        check ticks == 4

      test "the frame handler runs at the frame rate and can resume":
        let app =
          newAsyncApp(AppConfig(alternateScreen: false, rawMode: false, targetFps: 20))
        var frames, ticks, renders = 0
        var started, resumedAt: MonoTime
        app.onRenderAsync proc(buffer: var Buffer) =
          inc renders
        app.onTickAsync proc(): Future[TickResult] {.async.} =
          inc ticks
          return trContinue
        app.onFrameAsync proc(area: Rect, app: AsyncApp) =
          inc frames
          if frames == 4:
            resumedAt = getMonoTime()
            waitFor app.resumeAsync()
        proc run() =
          discard captureStdout(
            proc() =
              app.withReader:
                waitFor app.suspendAsync()
                started = getMonoTime()
                while app.isSuspended and ticks < 100:
                  check waitFor app.tickAsync()
          )

        withStdinInput("", run)
        check not app.isSuspended
        check frames == 4
        # Three frame intervals of 50 ms after the first frame.
        check (resumedAt - started).inMilliseconds >= 140
        check ticks < 20

      test "a run after a quit while suspended starts unsuspended":
        let app =
          newAsyncApp(AppConfig(alternateScreen: false, rawMode: false, targetFps: 60))
        var ticks, keys = 0
        app.onEventAsync proc(event: Event): Future[EventResult] {.async.} =
          inc keys
          return erQuit
        app.onTickAsync proc(app: AsyncApp): Future[TickResult] {.async.} =
          inc ticks
          if ticks == 1:
            await app.suspendAsync()
            app.quit()
          elif ticks > 100:
            app.quit()
          return trContinue
        proc run() =
          discard captureStdout(
            proc() =
              waitFor app.runAsync()
          )

        withStdinInput("", run)
        check not app.isSuspended
        check keys == 0
        withStdinInput("a", run)
        check keys == 1

      test "an inline app draws nothing while a resize is owed":
        let app = newAsyncApp(
          AppConfig(targetFps: 60).withViewport(Viewport(kind: vkInline, height: 2))
        )
        var renders = 0
        app.onRenderAsync proc(buffer: var Buffer, app: AsyncApp) =
          inc renders
        discard captureStdout(
          proc() =
            app.resizeOwed = true
            app.state.running = true
            app.state.renderRequest = false
            waitFor app.renderFrameAsync()
            check app.renderRequested()
            check not app.renderNow()
            check renders == 0
            app.resizeOwed = false
            waitFor app.renderFrameAsync()
        )
        app.state.running = false
        check renders == 1

      test "an exit move that did not go out is dropped with the run":
        let app = newAsyncApp(
          AppConfig(targetFps: 60).withViewport(Viewport(kind: vkInline, height: 2))
        )
        let saved = dup(STDOUT_FILENO)
        app.onRenderAsync proc(buffer: var Buffer, app: AsyncApp) =
          let readOnly = open("/dev/null", O_RDONLY)
          discard dup2(readOnly, STDOUT_FILENO)
          discard close(readOnly)
          app.quit()
        try:
          withStdinInput(
            "",
            proc() =
              waitFor app.runAsync()
            ,
          )
        finally:
          discard dup2(saved, STDOUT_FILENO)
          discard close(saved)
        let output = captureStdout(
          proc() =
            app.restoreTerminal()
        )
        check ShowCursorSeq in output
        check "\r\n" notin output

      test "a resize whose clear stalls is redone without a second event":
        let seen = Seen()
        let app = watchedApp(seen)
        var owed, running = false
        var output: string
        let ran = withRawPty(
          20,
          10,
          output,
          proc(master: cint) =
            app.withReader:
              app.state.resizeState = initResizeState(1, 1)
              stallPty()
              armWatchdog("a resize on a stalled tty", 30000)
              running = waitFor app.tickAsync()
              owed = app.resizeOwed
              drainPty(master, output)
              output = ""
              discard waitFor app.tickAsync()
              disarmWatchdog(),
        )
        if not ran:
          skip()
        else:
          check running
          check owed
          check not app.resizeOwed
          check seen.resizes == 1
          check ClearScreenSeq in output

      test "an inline resize redone at another height is reported again":
        var heights: seq[int]
        var output: string
        let ran = withRawPty(
          20,
          10,
          output,
          proc(master: cint) =
            let app = newAsyncApp(
              AppConfig(targetFps: 60).withViewport(
                Viewport(kind: vkInline, height: 10)
              )
            )
            app.onEventAsync proc(
                event: Event, app: AsyncApp
            ): Future[EventResult] {.async.} =
              if event.kind == Resize:
                {.cast(gcsafe).}:
                  heights.add app.terminal.viewportSize.height
              return erContinue
            app.withReader:
              typeInto(master, "\e[1;1R")
              waitFor app.setupAsync()
              resizePty(master, 20, 5)
              stallPty()
              armWatchdog("an inline resize on a stalled tty", 30000)
              discard waitFor app.tickAsync()
              drainPty(master, output)
              typeInto(master, "\e[1;1R")
              discard waitFor app.tickAsync()
              discard waitFor app.tickAsync()
              disarmWatchdog()
              waitFor app.cleanupAsync()
          ,
        )
        if not ran:
          skip()
        else:
          check heights == @[10, 5]

      test "a resize on a stdout that is gone raises":
        let app = watchedApp(Seen())
        proc run() =
          app.withReader:
            app.state.resizeState = initResizeState(1, 1)
            withFailingStdout(
              proc() =
                expect IOError:
                  discard waitFor app.tickAsync()
            )

        withStdinInput("", run)

      test "a failed resume leaves the loop running and can be retried":
        let seen = Seen()
        let app = watchedApp(seen)
        discard captureStdout(
          proc() =
            app.terminal.enableAlternateScreen()
        )
        var failed = false
        proc run() =
          discard captureStdout(
            proc() =
              app.withReader:
                waitFor app.suspendAsync()
                # Writes to a read-only stdout fail.
                let saved = dup(STDOUT_FILENO)
                let readOnly = open("/dev/null", O_RDONLY)
                discard dup2(readOnly, STDOUT_FILENO)
                try:
                  waitFor app.resumeAsync()
                except IOError:
                  failed = true
                finally:
                  discard dup2(saved, STDOUT_FILENO)
                  discard close(saved)
                  discard close(readOnly)
                check app.isSuspended
                check waitFor app.tickAsync()
                check seen.keys == "a"
                check seen.renders == 1
                # The loop has the terminal: sent now, and kept by the retry.
                app.enableMouse()
                check app.terminal.mouseEnabled
                waitFor app.terminal.enableFocusEventsAsync()
                check app.terminal.focusEventsEnabled
                waitFor app.resumeAsync()
                check not app.isSuspended
                check app.terminal.alternateScreen
                check app.terminal.mouseEnabled
                check app.terminal.focusEventsEnabled
          )

        withStdinInput("a", run)
        check failed

      test "a quit while suspended draws no last inline frame":
        var output: string
        var renders = 0
        let ran = withRawPty(
          20,
          10,
          output,
          proc(master: cint) =
            let app = newAsyncApp(
              DefaultAppConfig.withRawMode(false).withViewport(
                Viewport(kind: vkInline, height: 2)
              )
            )
            app.onRenderAsync proc(buffer: var Buffer) =
              inc renders
            app.onTickAsync proc(app: AsyncApp): Future[TickResult] {.async.} =
              await app.suspendAsync()
              app.quit()
              return trContinue
            typeInto(master, "\e[1;1R")
            waitFor(app.runAsync()),
        )
        if not ran:
          skip()
        else:
          check renders == 0

    suite "AsyncApp non-blocking stdout":
      privateAccess(AsyncApp)

      test "a run leaves stdout blocking":
        for rawMode in [false, true]:
          checkpoint "rawMode: " & $rawMode
          var output: string
          var during = -1
          var afterRun = -1
          let ran = withRawPty(
            20,
            10,
            output,
            proc(master: cint) =
              check (fcntl(STDOUT_FILENO, F_GETFL) and O_NONBLOCK) == 0
              let app = newAsyncApp(
                AppConfig(alternateScreen: false, rawMode: rawMode, targetFps: 60)
              )
              app.onRenderAsync proc(buffer: var Buffer, app: AsyncApp) =
                during = fcntl(STDOUT_FILENO, F_GETFL) and O_NONBLOCK
                app.quit()
              armWatchdog("a run leaves stdout blocking", 30000)
              waitFor app.runAsync()
              disarmWatchdog()
              afterRun = fcntl(STDOUT_FILENO, F_GETFL) and O_NONBLOCK,
          )
          if not ran:
            skip()
          else:
            check during == 0
            check afterRun == 0

      test "a run started on a stalled tty waits for it to drain":
        var output: string
        var renders = 0
        let ran = withRawPty(
          20,
          10,
          output,
          proc(master: cint) =
            let app = newAsyncApp(AppConfig(alternateScreen: true, targetFps: 60))
            app.onRenderAsync proc(buffer: var Buffer, app: AsyncApp) =
              inc renders
              app.quit()
            stallPty()
            armWatchdog("a run started on a stalled tty", 30000)
            let run = app.runAsync()
            waitFor sleepMs(3500)
            check not run.finished
            check renders == 0
            drainPty(master, output)
            output = ""
            waitFor run
            disarmWatchdog(),
        )
        if not ran:
          skip()
        else:
          check renders > 0
          check AlternateScreenEnter in output
          check output.endsWith(AlternateScreenExit)

      test "a cleanup ends a run that waits to start":
        var output: string
        let ran = withRawPty(
          20,
          10,
          output,
          proc(master: cint) =
            let app = newAsyncApp(
              AppConfig(alternateScreen: false, mouseCapture: true, targetFps: 60)
            )
            var renders = 0
            app.onRenderAsync proc(buffer: var Buffer, app: AsyncApp) =
              inc renders
              app.quit()
            stallPty()
            armWatchdog("a cleanup during a stalled start", 30000)
            let run = app.runAsync()
            waitFor sleepMs(10)
            waitFor app.cleanupAsync()
            drainPty(master, output)
            output = ""
            expect IOError:
              waitFor run
            disarmWatchdog()
            check renders == 0
          ,
        )
        if not ran:
          skip()
        else:
          check HideCursorSeq notin output
          check ClearScreenSeq notin output

      test "a cleanup during a stalled suspend keeps the loop off the terminal":
        var output: string
        let ran = withRawPty(
          20,
          10,
          output,
          proc(master: cint) =
            let app = newAsyncApp(AppConfig(alternateScreen: false, targetFps: 60))
            stallPty()
            armWatchdog("a cleanup during a stalled suspend", 30000)
            let suspend = app.suspendAsync()
            waitFor sleepMs(10)
            # So that the cleanup gets through; the suspend has not run on yet.
            drainPty(master, output)
            app.restoreTerminal()
            waitFor suspend
            check app.isSuspended
            check app.terminal.isLent
            waitFor app.resumeAsync()
            disarmWatchdog()
            check not app.isSuspended
          ,
        )
        if not ran:
          skip()

      test "a blocking switch that gave up goes out once the terminal drains":
        var output: string
        let ran = withRawPty(
          20,
          10,
          output,
          proc(master: cint) =
            let app = newAsyncApp(AppConfig(alternateScreen: false, targetFps: 60))
            # Opens the non-blocking tty.
            waitFor app.terminal.enableFocusEventsAsync()
            app.inputReader = newAsyncInputReader()
            stallPty()
            armWatchdog("a blocking switch that gave up", 30000)
            app.enableMouse()
            let gaveUp = not app.terminal.mouseEnabled
            drainPty(master, output)
            output = ""
            check gaveUp
            check waitFor app.tickAsync()
            disarmWatchdog()
            check app.terminal.mouseEnabled
            app.inputReader.closeAsyncInputReader()
            app.inputReader = nil,
        )
        if not ran:
          skip()
        else:
          check enableMouseMode(MouseSGR) in output

      test "a suspend during a stalled start runs after the setup":
        var output: string
        var renders = 0
        let ran = withRawPty(
          20,
          10,
          output,
          proc(master: cint) =
            let app = newAsyncApp(
              AppConfig(alternateScreen: true, mouseCapture: true, targetFps: 60)
            )
            app.onRenderAsync proc(buffer: var Buffer, app: AsyncApp) =
              inc renders
              app.quit()
            stallPty()
            armWatchdog("a suspend during a stalled start", 30000)
            let run = app.runAsync()
            waitFor sleepMs(10)
            let suspend = app.suspendAsync()
            waitFor sleepMs(10)
            check not suspend.finished
            drainPty(master, output)
            waitFor suspend
            check app.isSuspended
            check not app.terminal.alternateScreen
            check not app.terminal.mouseEnabled
            let before = renders
            drainPty(master, output)
            output = ""
            waitFor sleepMs(100)
            drainPty(master, output)
            check output == ""
            check renders == before
            waitFor app.resumeAsync()
            check app.terminal.alternateScreen
            check app.terminal.mouseEnabled
            app.quit()
            waitFor run
            disarmWatchdog(),
        )
        if not ran:
          skip()

    suite "AsyncApp readAvailableEvents":
      privateAccess(AsyncApp)

      proc keys(events: openArray[Event]): string =
        for event in events:
          result.add(
            if event.kind == EventKind.Key:
              event.key.char
            else:
              "<" & $event.kind & ">"
          )

      proc runWithInput(
          input: string, handler: proc(event: Event, app: AsyncApp): EventResult
      ) =
        proc runOnce() =
          discard captureStdout(
            proc() =
              let app = newAsyncApp(
                AppConfig(alternateScreen: false, rawMode: false, targetFps: 60)
              )
              app.onEventAsync proc(
                  event: Event, app: AsyncApp
              ): Future[EventResult] {.async.} =
                {.cast(gcsafe).}:
                  {.cast(raises: []).}:
                    return handler(event, app)
              waitFor app.runAsync()
          )

        withStdinInput(input, runOnce)

      test "a handler takes the input that came after its event":
        var dispatched, taken: string
        runWithInput(
          "abc\x03",
          proc(event: Event, app: AsyncApp): EventResult =
            dispatched.add keys([event])
            taken.add keys(app.readAvailableEvents())
            erQuit,
        )
        check dispatched == "a"
        check taken == "bc<Quit>"

      test "an unrecognized sequence does not end the take":
        var taken: string
        runWithInput(
          "a\x1b[999~\x03",
          proc(event: Event, app: AsyncApp): EventResult =
            taken.add keys(app.readAvailableEvents())
            erQuit,
        )
        check taken == "<Quit>"

      test "an async handler calls it without a raises cast":
        var dispatched: string
        proc runOnce() =
          discard captureStdout(
            proc() =
              var seen: string
              let app = newAsyncApp(
                AppConfig(alternateScreen: false, rawMode: false, targetFps: 60)
              )
              app.onEventAsync proc(
                  event: Event, app: AsyncApp
              ): Future[EventResult] {.async.} =
                seen.add keys([event])
                app.unreadEvents(app.readAvailableEvents(10))
                seen.add keys(app.readAvailableEvents())
                return erQuit
              waitFor app.runAsync()
              dispatched = seen
          )

        withStdinInput("ab", runOnce)
        check dispatched == "ab"

      test "events given back go ahead of those given back before and of input":
        proc key(c: string): Event =
          Event(kind: Key, key: KeyEvent(code: Char, char: c))

        var dispatched: string
        runWithInput(
          "abc",
          proc(event: Event, app: AsyncApp): EventResult =
            dispatched.add keys([event])
            if event.key.char == "a":
              app.unreadEvents([key("z")])
              app.unreadEvents([key("x"), key("y")])
            if event.key.char == "c": erQuit else: erContinue,
        )
        check dispatched == "axyzbc"

      test "events given back come first from readAvailableEvents":
        var taken: string
        runWithInput(
          "ab",
          proc(event: Event, app: AsyncApp): EventResult =
            app.unreadEvents([Event(kind: Key, key: KeyEvent(code: Char, char: "z"))])
            taken.add keys(app.readAvailableEvents())
            erQuit,
        )
        check taken == "zb"

      test "events given back are dropped when the run ends":
        var app: AsyncApp
        proc runOnce() =
          discard captureStdout(
            proc() =
              app = newAsyncApp(
                AppConfig(alternateScreen: false, rawMode: false, targetFps: 60)
              )
              app.onEventAsync proc(
                  event: Event, app: AsyncApp
              ): Future[EventResult] {.async.} =
                app.unreadEvents([event])
                return erQuit
              waitFor app.runAsync()
          )

        withStdinInput("a", runOnce)
        check app.typeahead.len == 0

      test "outside a run it takes and gives back nothing":
        let app = newAsyncApp(AppConfig(alternateScreen: false, rawMode: false))
        app.unreadEvents([Event(kind: Key, key: KeyEvent(code: Char, char: "z"))])
        check app.typeahead.len == 0
        check app.readAvailableEvents(10).len == 0

    suite "AsyncApp on-demand rendering":
      privateAccess(AsyncApp)

      proc onDemandApp(): AsyncApp =
        newAsyncApp(
          AppConfig(
            alternateScreen: false,
            rawMode: false,
            targetFps: 60,
            renderMode: rmOnDemand,
          )
        )

      proc key(c: string): Event =
        Event(kind: Key, key: KeyEvent(code: Char, char: c))

      proc syncSize(app: AsyncApp) =
        # The size seen while stdout is redirected, or the tick reports a
        # spurious resize.
        let size = getTerminalSizeOrDefault()
        app.state.resizeState = initResizeState(size.width, size.height)

      proc runFrames(app: AsyncApp, frames: int, onFrame: proc(frame: int)): string =
        ## Run `app` on idle stdin until its `frames`th frame, calling `onFrame`
        ## from the frame handler, and return what it wrote.
        var frame = 0
        app.onFrameAsync proc(area: Rect, app: AsyncApp) =
          inc frame
          onFrame(frame)
          if frame == frames:
            app.quit()
        var output: string
        withStdinInput(
          "",
          proc() =
            output = captureStdout(
              proc() =
                app.syncSize()
                waitFor app.runAsync()
            ),
        )
        output

      proc tickCaptured(app: AsyncApp): string =
        captureStdout(
          proc() =
            app.syncSize()
            discard waitFor app.tickAsync()
        )

      proc withIdleStdin(app: AsyncApp, body: proc()) =
        # A reader made before the swap watches the old stdin.
        withStdinInput(
          "",
          proc() =
            app.inputReader = newAsyncInputReader()
            try:
              body()
            finally:
              app.inputReader.closeAsyncInputReader()
              app.inputReader = nil,
        )

      proc settle(app: AsyncApp) =
        # As after a frame that went out in full.
        app.state.renderRequest = false
        app.state.drawnCursor = app.renderer.getCursorManager().getState()

      test "an idle run calls the frame handler on every frame but draws the first only":
        let app = onDemandApp()
        var current = 0
        var drawnAt: seq[int]
        app.onRenderAsync proc(buffer: var Buffer) =
          drawnAt.add current
        discard app.runFrames(
          10,
          proc(frame: int) =
            current = frame,
        )
        check drawnAt == @[1]
        check app.getFrameCount() == 1

      test "an idle loop wakes once per frame":
        let app = onDemandApp()
        var turns = 0
        app.onTickAsync proc(): Future[TickResult] {.async.} =
          inc turns
          return trContinue
        discard app.runFrames(
          20,
          proc(frame: int) =
            discard,
        )
        # A wait rounded down woke the loop twice per frame.
        check turns <= 22

      test "an input event draws the next frame":
        let app = onDemandApp()
        var current = 0
        var drawnAt: seq[int]
        var events = 0
        app.onRenderAsync proc(buffer: var Buffer) =
          drawnAt.add current
        app.onEventAsync proc(event: Event): Future[EventResult] {.async.} =
          inc events
          return erContinue
        discard app.runFrames(
          10,
          proc(frame: int) =
            current = frame
            if frame == 4:
              app.unreadEvents([key("a")])
          ,
        )
        check events == 1
        check drawnAt == @[1, 5]

      test "what a handler changes after renderNow is drawn":
        let app = onDemandApp()
        var label = "start"
        var drawn = false
        app.onRenderAsync proc(buffer: var Buffer) =
          buffer.setString(0, 0, label)
        app.onEventAsync proc(
            event: Event, app: AsyncApp
        ): Future[EventResult] {.async.} =
          {.cast(gcsafe).}:
            label = "waiting"
            drawn = app.renderNow()
            label = "done"
          return erContinue
        let output = app.runFrames(
          8,
          proc(frame: int) =
            if frame == 3:
              app.unreadEvents([key("a")])
          ,
        )
        check drawn
        check "waiting" in output
        check "done" in output

      test "requestRender from the frame handler draws that frame, from elsewhere the next":
        let app = onDemandApp()
        var current = 0
        var drawnAt: seq[int]
        var requested: seq[bool]
        var tickRequested = false
        app.onRenderAsync proc(buffer: var Buffer) =
          drawnAt.add current
        app.onTickAsync proc(app: AsyncApp): Future[TickResult] {.async.} =
          if current == 6 and not tickRequested:
            tickRequested = true
            app.requestRender()
          return trContinue
        discard app.runFrames(
          9,
          proc(frame: int) =
            current = frame
            if frame == 3:
              app.requestRender()
            requested.add(app.renderRequested()),
        )
        check drawnAt == @[1, 3, 7]
        check requested == @[true, false, true, false, false, false, true, false, false]

      test "a cursor the render handler sets the same way each time draws nothing more":
        let app = onDemandApp()
        var renders = 0
        var requested: seq[bool]
        app.onRenderAsync proc(buffer: var Buffer, app: AsyncApp) =
          inc renders
          app.setCursorStyle(CursorStyle.SteadyBar)
          app.showCursorAt(3, 2)
        discard app.runFrames(
          6,
          proc(frame: int) =
            requested.add(app.renderRequested()),
        )
        check renders == 1
        check requested == @[true, false, false, false, false, false]

      test "a cursor moved, restyled or hidden outside the render handler draws a frame":
        let app = onDemandApp()
        var current = 0
        var drawnAt: seq[int]
        app.onRenderAsync proc(buffer: var Buffer) =
          drawnAt.add current
        app.showCursorAt(1, 1)
        discard app.runFrames(
          11,
          proc(frame: int) =
            current = frame
            case frame
            of 3:
              app.setCursorPosition(5, 1)
            of 5:
              app.setCursorStyle(CursorStyle.BlinkingBar)
            of 7:
              app.hideCursor()
            of 9:
              # Hidden, so there is nothing to show.
              app.setCursorPosition(6, 1)
            else:
              discard,
        )
        check drawnAt == @[1, 3, 5, 7]

      test "a frame that does not go out in full is drawn again":
        let app = onDemandApp()
        var renders = 0
        app.onRenderAsync proc(buffer: var Buffer) =
          inc renders
          buffer.setString(0, 0, "hello")
        var requestedAfterCut = false
        var output: string
        app.withIdleStdin(
          proc() =
            withFailingStdout(
              proc() =
                app.syncSize()
                app.state.renderRequest = true
                discard waitFor app.tickAsync()
            )
            requestedAfterCut = app.renderRequested()
            output = captureStdout(
              proc() =
                app.syncSize()
                discard waitFor app.tickAsync()
                discard waitFor app.tickAsync()
            )
        )
        check requestedAfterCut
        check renders == 2
        check "hello" in output

      test "invalidate redraws the whole screen and the cursor style":
        let app = onDemandApp()
        var renders = 0
        app.onRenderAsync proc(buffer: var Buffer, app: AsyncApp) =
          inc renders
          buffer.setString(0, 0, "hello")
          app.setCursorStyle(CursorStyle.SteadyBar)
          app.showCursorAt(1, 0)
        var first, idle, after: string
        app.withIdleStdin(
          proc() =
            app.state.renderRequest = true
            first = app.tickCaptured()
            idle = app.tickCaptured()
            app.invalidate()
            after = app.tickCaptured()
        )
        check renders == 2
        check "hello" in first
        check idle == ""
        check "hello" in after
        check getCursorStyleSeq(CursorStyle.SteadyBar) in after

      test "a resize draws a frame":
        let app = onDemandApp()
        var renders = 0
        app.onRenderAsync proc(buffer: var Buffer) =
          inc renders
        app.withIdleStdin(
          proc() =
            discard captureStdout(
              proc() =
                app.state.resizeState = initResizeState(1, 1)
                discard waitFor app.tickAsync()
            )
        )
        check renders == 1

      test "the application timeout draws a frame":
        let app = onDemandApp()
        var timeouts, renders = 0
        app.onTimeoutAsync proc(): Future[TickResult] {.async.} =
          inc timeouts
          return trContinue
        app.onRenderAsync proc(buffer: var Buffer) =
          inc renders
        app.setApplicationTimeout(10)
        app.settle()
        app.timings.lastEventTime = getMonoTime() - initDuration(milliseconds = 50)
        app.withIdleStdin(
          proc() =
            discard app.tickCaptured()
        )
        check timeouts == 1
        check renders == 1

      test "a resume asks for a frame":
        let app = onDemandApp()
        discard captureStdout(
          proc() =
            app.settle()
            waitFor app.resumeAsync()
            check not app.renderRequested()
            waitFor app.suspendAsync()
            app.settle()
            waitFor app.resumeAsync()
            check app.renderRequested()
        )

      test "window changes ask for a frame, window queries do not":
        let app = onDemandApp()
        app.settle()
        check app.getWindowCount() == 0
        check not app.renderRequested()
        app.enableWindowMode()
        check app.renderRequested()
        app.settle()
        let id = app.addWindow(newWindow(rect(0, 0, 10, 5), "w"))
        check app.renderRequested()
        app.settle()
        app.enableWindowMode()
        check app.getWindow(id).isSome
        check app.getFocusedWindowId().isSome
        check not app.renderRequested()
        check app.focusWindow(id)
        check app.renderRequested()
        app.settle()
        discard app.handleWindowEvent(key("a"))
        check app.renderRequested()
        app.settle()
        check app.removeWindow(id)
        check app.renderRequested()
        app.settle()
        check not app.removeWindow(id)
        check not app.renderRequested()

      test "taking events asks for a frame, taking none does not":
        let app = onDemandApp()
        app.withIdleStdin(
          proc() =
            app.settle()
            check app.readAvailableEvents().len == 0
            check not app.renderRequested()
            app.unreadEvents([key("a")])
            check app.readAvailableEvents().len == 1
            check app.renderRequested()
        )

      test "a frame requested inside renderNow is drawn by it, not again by the loop":
        let app = onDemandApp()
        var renders = 0
        var turns = 0
        var wantRequest = false
        var drawn = false
        app.onRenderAsync proc(buffer: var Buffer) =
          inc renders
        app.onTickAsync proc(app: AsyncApp): Future[TickResult] {.async.} =
          inc turns
          if turns == 3:
            wantRequest = true
            drawn = app.renderNow()
            wantRequest = false
          return trContinue
        discard app.runFrames(
          8,
          proc(frame: int) =
            if wantRequest:
              app.requestRender()
          ,
        )
        check drawn
        check renders == 2

      test "renderNow that cannot draw keeps the request":
        let app = onDemandApp()
        var renders = 0
        var turns = 0
        var drawn = true
        var kept = false
        app.onRenderAsync proc(buffer: var Buffer) =
          inc renders
        app.onTickAsync proc(app: AsyncApp): Future[TickResult] {.async.} =
          inc turns
          if turns == 3:
            app.requestRender()
            withStdoutLock:
              drawn = app.renderNow()
            kept = app.renderRequested()
          return trContinue
        discard app.runFrames(
          8,
          proc(frame: int) =
            discard,
        )
        check not drawn
        check kept
        check renders == 2

      test "renderNow from the frame or render handler draws nothing":
        let app = onDemandApp()
        var renders = 0
        var results: seq[bool]
        app.onRenderAsync proc(buffer: var Buffer, app: AsyncApp) =
          inc renders
          results.add app.renderNow()
        discard app.runFrames(
          4,
          proc(frame: int) =
            if frame == 2:
              results.add(app.renderNow())
          ,
        )
        check results == @[false, false]
        check renders == 1

      test "renderNow from the tick handler takes the frame in rmContinuous":
        let app =
          newAsyncApp(AppConfig(alternateScreen: false, rawMode: false, targetFps: 60))
        var frames, renders, turns = 0
        var drawn = false
        var after, next: (int, int)
        app.onRenderAsync proc(buffer: var Buffer) =
          inc renders
        app.onTickAsync proc(app: AsyncApp): Future[TickResult] {.async.} =
          inc turns
          if turns == 3:
            drawn = app.renderNow()
            after = (frames, renders)
          elif turns == 4:
            next = (frames, renders)
          return trContinue
        discard app.runFrames(
          8,
          proc(frame: int) =
            frames = frame,
        )
        check drawn
        check next == after

      test "renderNow runs the frame handler only when a frame is due":
        let app =
          newAsyncApp(AppConfig(alternateScreen: false, rawMode: false, targetFps: 10))
        var frames, turns, draws, during, elapsed = 0
        app.onTickAsync proc(app: AsyncApp): Future[TickResult] {.async.} =
          inc turns
          if turns == 2:
            let before = frames
            let start = getMonoTime()
            for _ in 0 ..< 10:
              if app.renderNow():
                inc draws
              sleep(5)
            during = frames - before
            elapsed = (getMonoTime() - start).inMilliseconds.int
            app.quit()
          return trContinue
        discard app.runFrames(
          100,
          proc(frame: int) =
            frames = frame,
        )
        check draws == 10
        # A frame falls due every 100 ms; the first call may take an overdue one.
        check during <= 2 + elapsed div 100

      test "the last frame runs the frame handler first":
        let app = onDemandApp()
        var frames, renders = 0
        app.onFrameAsync proc(area: Rect) =
          inc frames
        app.onRenderAsync proc(buffer: var Buffer) =
          inc renders
        app.inputReader = newAsyncInputReader()
        try:
          discard captureStdout(
            proc() =
              waitFor app.setupAsync()
              waitFor app.drawLastFrameAsync()
          )
        finally:
          app.inputReader.closeAsyncInputReader()
          app.inputReader = nil
        check frames == 1
        check renders == 1

  {.pop.}
else:
  echo "Skipping AsyncApp tests - no async backend available"
