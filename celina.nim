## Celina - A CLI library for Nim inspired by Ratatui.
##
## A powerful Terminal User Interface library for Nim, inspired by Ratatui.
## Provides high-performance, type-safe components for building interactive
## terminal applications with both synchronous and asynchronous support.
##
## Basic Usage:
## ```nim
## import pkg/celina
##
## proc main() =
##   var app = newApp()
##   app.run()
## ```
##
## Async Usage (requires `-d:asyncBackend=asyncdispatch` or `-d:asyncBackend=chronos`):
## ```nim
## import pkg/celina
##
## proc main() {.async.} =
##   var app = newAsyncApp()
##   await app.runAsync()
## ```
##
## Modules
## =======
##
## Core
## ----
## - `app <celina/core/app.html>`_ — Application lifecycle and event loop
## - `borders <celina/core/borders.html>`_ — Border kinds and characters for widgets and windows
## - `buffer <celina/core/buffer.html>`_ — Screen buffer for managing terminal content
## - `color_support <celina/core/color_support.html>`_ — Terminal color support detection
## - `colors <celina/core/colors.html>`_ — Color and style definitions
## - `config <celina/core/config.html>`_ — Application configuration (`AppConfig`)
## - `cursor <celina/core/cursor.html>`_ — Cursor control and state management
## - `errors <celina/core/errors.html>`_ — Error types
## - `events <celina/core/events.html>`_ — Keyboard and mouse event handling
## - `fps <celina/core/fps.html>`_ — Frame rate monitoring
## - `geometry <celina/core/geometry.html>`_ — Geometric types for positioning and sizing
## - `layout <celina/core/layout.html>`_ — Constraint-based layout system
## - `renderer <celina/core/renderer.html>`_ — Differential rendering and terminal output
## - `terminal <celina/core/terminal.html>`_ — Terminal control using ANSI escape sequences
## - `terminal_common <celina/core/terminal_common.html>`_ — Shared terminal algorithms and utilities
## - `windows <celina/core/windows.html>`_ — Window management with overlapping and focus support
##
## Async
## -----
## - `async_backend <celina/async/async_backend.html>`_ — Async backend configuration (asyncdispatch/chronos)
## - `async_app <celina/async/async_app.html>`_ — Async application framework and event loop
## - `async_buffer <celina/async/async_buffer.html>`_ — Async-safe buffer implementation
## - `async_events <celina/async/async_events.html>`_ — Async keyboard and mouse event handling
## - `async_terminal <celina/async/async_terminal.html>`_ — Async terminal I/O interface
##
## Widgets
## -------
## - `base <celina/widgets/base.html>`_ — Base widget traits and types
## - `button <celina/widgets/button.html>`_ — Interactive button widget
## - `container <celina/widgets/container.html>`_ — Base for widgets that hold and dispatch to children
## - `input <celina/widgets/input.html>`_ — Text input widget with cursor and selection
## - `list <celina/widgets/list.html>`_ — List widget with scrolling and selection
## - `panel <celina/widgets/panel.html>`_ — Framing widget with border, title, and padding
## - `progress <celina/widgets/progress.html>`_ — Progress bar widget
## - `scrollbar <celina/widgets/scrollbar.html>`_ — Scroll indicator with a track, thumb, and optional arrows
## - `table <celina/widgets/table.html>`_ — Table widget for structured data
## - `tabs <celina/widgets/tabs.html>`_ — Tabbed interface widget
## - `text <celina/widgets/text.html>`_ — Text rendering widget with alignment and styling

import std/unicode

import
  celina/core/[
    geometry, colors, buffer, events, terminal, layout, errors, terminal_common, app,
    app_delegation, app_handlers, renderer, cursor, fps, windows, borders, color_support,
  ]

import celina/async/async_backend

export unicode

export
  geometry, colors, events, layout, errors, app, app_delegation, app_handlers, renderer,
  cursor, fps, windows, borders

# Terminfo parsing and the lower-level detection helper stay internal to color_support.
export
  color_support.ColorSupport, color_support.ColorSupportEnv,
  color_support.currentColorSupportEnv, color_support.detectColorSupport

# The excluded procs are for the renderer only.
export buffer except addSanitizedCellSymbol, cellAt

# The inline viewport is set up through `AppConfig.viewport`.
export terminal except anchorInline, reanchorInline, viewportSize

# Exported only for screen_state, output_stream, async_terminal and the input
# readers (events, async_io).
export terminal_common except
  appendCursorCommands, showsCursor, needsFullRender, AbortPartialSeq,
  ResetAndClearScreenSeq, makeResetAndClearBelowSeq, EmergencyAltScreenTail,
  ReadOutcome, classifyReadResult, canQueryCursor, TerminalMode, ModeSequences

export async_backend, hasAsyncSupport, hasChronos, hasAsyncDispatch

when hasAsyncSupport:
  import celina/async/[async_app, async_terminal, async_buffer, async_events]

  export async_app, async_buffer, async_events
  export async_terminal except
    anchorInlineAsync, reanchorInlineAsync, viewportSize, dropExitMove, cleanupCount,
    raiseIfCleanedSince, withTurn, isLent, isWithOther, reclaim, reclaimForSetup,
    resumeInTurn, turnOnInTurn, owesModes, settleOwedAsync, whileOurs
