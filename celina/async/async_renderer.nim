## Async Renderer Module
## =====================
##
## Handles all async rendering operations including buffer management,
## differential rendering, and terminal output coordination.
## This mirrors the sync Renderer but uses AsyncTerminal and AsyncBuffer.

import std/options

import async_backend, async_terminal, async_buffer
import ../core/[buffer, cursor, terminal_common, geometry, colors]

when hasChronos:
  # Name collision avoidance
  type AsyncBuffer = async_buffer.AsyncBuffer

type AsyncRenderer* = ref object
  ## Manages async rendering operations and buffer management
  terminal: AsyncTerminal
  asyncBuffer: AsyncBuffer
  cursorManager: CursorManager

proc newAsyncRenderer*(terminal: AsyncTerminal): AsyncRenderer =
  ## Create a new async renderer with the given terminal
  let termSize = terminal.getSize()
  result = AsyncRenderer(
    terminal: terminal,
    asyncBuffer: newAsyncBuffer(termSize.width, termSize.height),
    cursorManager: newCursorManager(),
  )

proc getAsyncBuffer*(renderer: AsyncRenderer): AsyncBuffer {.inline.} =
  ## Get the internal async buffer for thread-safe operations
  renderer.asyncBuffer

proc getBuffer*(renderer: AsyncRenderer): var Buffer =
  ## Get mutable reference to the internal buffer for synchronous operations
  ## Note: This provides direct access to the underlying buffer and should be used
  ## carefully in async contexts. For thread-safe access, use getAsyncBuffer().
  renderer.asyncBuffer.withBufferAsync:
    return buffer

proc getCursorManager*(renderer: AsyncRenderer): CursorManager {.inline.} =
  ## Get the cursor manager
  renderer.cursorManager

proc resize*(renderer: AsyncRenderer, width, height: int) =
  ## Resize the internal buffer
  let newArea = Rect(x: 0, y: 0, width: width, height: height)
  renderer.asyncBuffer.withBufferAsync:
    buffer.resize(newArea)

proc resize*(renderer: AsyncRenderer) =
  ## Resize based on current terminal size, or the inline viewport's
  let size = renderer.terminal.viewportSize()
  renderer.resize(size.width, size.height)

proc clear*(renderer: AsyncRenderer) {.inline.} =
  ## Clear the buffer
  renderer.asyncBuffer.clear()

{.push warning[Deprecated]: off.}
proc keepLastStyle(renderer: AsyncRenderer) =
  ## Keep the deprecated `CursorManager.lastStyle` up to date until its removal.
  renderer.cursorManager.setLastStyle(renderer.terminal.shownCursorStyle)

{.pop.}

proc presentAsync*(
    renderer: AsyncRenderer, force: bool = false
): Future[StreamWrite] {.async.} =
  ## `renderAsync` that reports how much of the frame went out: `swNone` while
  ## another program has the terminal.
  let cursorState = renderer.cursorManager.getState()

  # Zero-copy: hand the live AsyncBuffer straight to the terminal. It swaps the
  # rendered content into `lastBuffer` and recycles the previous frame's storage
  # back into our AsyncBuffer, so there is no per-frame snapshot copy. Safe
  # because the renderer owns the buffer and re-fills it every frame (renderAsync
  # below / AsyncApp.renderAsync call renderer.clear() first).
  let outcome = await renderer.terminal.presentWithCursorAdoptAsync(
    renderer.asyncBuffer,
    cursorState.x,
    cursorState.y,
    cursorState.visible,
    cursorState.style,
    force = force,
  )

  # Reset dirty tracking for the next frame. No-op when the buffer was swapped
  # out and recycled (it already arrives clean); needed on the copy fallback
  # path (first frame / after a resize) where the live buffer keeps its dirt.
  renderer.asyncBuffer.withBufferAsync:
    buffer.clearDirty()

  renderer.keepLastStyle()
  return outcome

proc renderAsync*(renderer: AsyncRenderer, force: bool = false) {.async.} =
  ## Render the buffer to terminal with cursor support
  discard await renderer.presentAsync(force)

proc present*(renderer: AsyncRenderer, force: bool = false): Option[StreamWrite] =
  ## Blocking `presentAsync`, for code that cannot await. None, writing
  ## nothing, while another writer holds the stdout lock or another program has
  ## the terminal.
  let cursorState = renderer.cursorManager.getState()
  result = renderer.terminal.presentWithCursorAdopt(
    renderer.asyncBuffer,
    cursorState.x,
    cursorState.y,
    cursorState.visible,
    cursorState.style,
    force = force,
  )
  if result.isSome:
    renderer.keepLastStyle()

proc render*(renderer: AsyncRenderer, force: bool = false): bool =
  ## Blocking `renderAsync`, for code that cannot await. Returns false, writing
  ## nothing, while another writer holds the stdout lock or another program has
  ## the terminal.
  renderer.present(force).isSome

proc renderDiffAsync*(renderer: AsyncRenderer) {.async.} =
  ## Render only the differences from last frame
  await renderer.renderAsync(force = false)

proc forceRenderAsync*(renderer: AsyncRenderer) {.async.} =
  ## Force full screen redraw
  await renderer.renderAsync(force = true)

# Cursor control delegation
proc setCursorPosition*(renderer: AsyncRenderer, x, y: int) {.inline.} =
  ## Set cursor position without changing visibility
  renderer.cursorManager.setPosition(x, y)

proc setCursorPosition*(renderer: AsyncRenderer, pos: Position) {.inline.} =
  ## Set cursor position using Position type without changing visibility
  renderer.cursorManager.setPosition(pos.x, pos.y)

proc showCursorAt*(renderer: AsyncRenderer, x, y: int) {.inline.} =
  ## Set cursor position and make it visible
  renderer.cursorManager.showAt(x, y)

proc showCursorAt*(renderer: AsyncRenderer, pos: Position) {.inline.} =
  ## Set cursor position using Position type and make it visible
  renderer.cursorManager.showAt(pos.x, pos.y)

proc showCursor*(renderer: AsyncRenderer) {.inline.} =
  ## Show cursor at current position
  renderer.cursorManager.show()

proc hideCursor*(renderer: AsyncRenderer) {.inline.} =
  ## Hide cursor
  renderer.cursorManager.hide()

proc setCursorStyle*(renderer: AsyncRenderer, style: CursorStyle) {.inline.} =
  ## Set cursor style
  renderer.cursorManager.setStyle(style)

proc getCursorPosition*(renderer: AsyncRenderer): (int, int) {.inline.} =
  ## Get current cursor position
  renderer.cursorManager.getPosition()

proc isCursorVisible*(renderer: AsyncRenderer): bool {.inline.} =
  ## Check if cursor is visible
  renderer.cursorManager.isVisible()

# Direct buffer operations
proc setString*(
    renderer: AsyncRenderer,
    x, y: int,
    text: string,
    style: Style,
    hyperlink: string = "",
) {.inline.} =
  ## Set string directly in buffer (thread-safe)
  ## If hyperlink is provided, the text becomes a clickable link (OSC 8)
  renderer.asyncBuffer.setString(x, y, text, style, hyperlink)

proc setStringAsync*(
    renderer: AsyncRenderer,
    x, y: int,
    text: string,
    style: Style = defaultStyle(),
    hyperlink: string = "",
) {.async.} =
  ## Set string directly in buffer asynchronously
  ## If hyperlink is provided, the text becomes a clickable link (OSC 8)
  await renderer.asyncBuffer.setStringAsync(x, y, text, style, hyperlink)
