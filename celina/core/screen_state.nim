## Screen state: what the terminal shows, and the one frame protocol
##
## While `known`, `lastBuffer` is on screen and the next frame may be a diff;
## unknown (cut write, `suspend`, `invalidate`) forces a full render. A write
## that sent nothing keeps the screen known, unless it was staged.
##
## Present paths plan one frame, write it, record the outcome. Copy paths use
## `finish`, adopt paths `finishAdopt`. An adopt path whose grid other tasks can
## reach during the write (the async backend awaits) `stage`s it first:
##
## ```nim
## if force: screen.invalidate()
## var plan = screen.planFrame(buffer, cursor, wrap)
## screen.markSent(plan)
## when adopt and shared:
##   screen.stage(plan, buffer)
## let outcome = outcomeOf(writeStream(plan.bytes, plan.onPartial), plan.bytes.len)
## when adopt:
##   screen.finishAdopt(plan, buffer, outcome)
## else:
##   screen.finish(plan, buffer, outcome)
## ```
##
## `planFrame` decides full-vs-diff, appends cursor commands, wraps in sync
## output and names the partial-write reset. `markSent` must come before the
## write, so a hand back after a cut frame still resets the cursor style. `stage`/`finishAdopt` keep
## `lastBuffer` to frames actually shown. Writes live in output_stream.nim.
##
## An inline viewport (`setViewport`) puts the buffer's row 0 at `originRow`
## and clears from there down. Its frames leave the cursor at the app cursor
## or at the origin, and `cursorRow` records which row, for re-anchoring.
## `planStart`, `planInline` and `planBottom` place the viewport, `enterInline`
## records it.
##
## Pure: no I/O, shared by both backends and driven directly by tests.

import std/options

import buffer, geometry, terminal_common, output_stream

type
  ScreenState* = object
    lastBuffer: Buffer ## the frame the screen showed, while `known`
    known: bool
    epoch: int ## bumped by every change to unknown
    inline: bool
    originRow: int ## screen row of the buffer's row 0; 0 unless inline
    cursorRow: int ## inline: the cursor's row in the viewport
    height: int ## inline: the viewport's height
    exitArmed: bool ## inline: `takeExitMove` still has to move below the viewport
    cursorStyle: CursorStyle ## the style the last cursor frame applied in full
    styleSent: bool ## a non-default DECSCUSR may have gone out since the last reset
    styleUnknown: bool ## a cut write or an off-model one: `cursorStyle` may be wrong

  CursorRequest* = object
    enabled*: bool ## false for the paths that leave the cursor alone
    x*, y*: int
    visible*: bool
    style*: CursorStyle
    lastStyle*: Option[CursorStyle]
      ## The caller's own record, for the deprecated `lastCursorStyle`
      ## overloads; `none` compares with the style the terminal shows.

  PlanKind* = enum
    pkFrame ## a frame: a full render or a diff against `lastBuffer`
    pkClear ## a full-screen clear; `lastBuffer` becomes blank

  Staging = enum
    stNone ## not staged: `finishAdopt` adopts after a write that went out in full
    stSwap ## `lastBuffer` and the grid swapped storage; rolled back on failure
    stCopy ## `lastBuffer` is a copy of the grid (a size change); nothing to roll back

  FramePlan* = object
    bytes*: string ## ready to write; "" = nothing to write
    onPartial*: set[StreamReset] ## what a partial write of these bytes needs undone
    kind*: PlanKind
    epoch: int ## `ScreenState.epoch` when the plan was made
    newStyle, lastStyle: CursorStyle
    setsStyle: bool ## the bytes carry a DECSCUSR
    clearedSize: Size ## pkClear: the size of the blank `lastBuffer`
    staging: Staging ## pkFrame: how `stage` adopted the frame before the write
    cursorRow: int ## inline: the cursor's row after the write; -1 = not tracked

  Presented* = object ## What a present path reports back
    outcome*: StreamWrite ## how much of the frame went out
    style*: CursorStyle ## the cursor style the terminal now shows

  InlineAnchor* = object ## Where a `plan` proc puts an inline viewport
    origin*: int ## the viewport's first screen row
    height*: int ## the viewport's rows: the height asked for, at most the terminal's
    lines*: int ## line feeds to write first, from the cursor
    cursorRow*: int ## the cursor's row in the viewport after them

const InlineQueryTimeoutMs* = 2000
  ## How long anchoring waits for the cursor position, as crossterm does.

const noCursor* = CursorRequest()
  ## The request of a path that leaves the cursor alone (`draw`, the low-level
  ## `render`): no cursor commands, and the tracked style does not change. In
  ## an inline viewport a frame still ends with the cursor at the origin.

proc cursorRequest*(
    x, y: int, visible: bool, style: CursorStyle, lastStyle = none(CursorStyle)
): CursorRequest {.inline.} =
  ## The request of a `drawWithCursor` path.
  CursorRequest(
    enabled: true, x: x, y: y, visible: visible, style: style, lastStyle: lastStyle
  )

proc lastBuffer*(s: var ScreenState): var Buffer {.inline.} =
  ## The frame the terminal shows while the screen is known. Writable, as in
  ## v0.13.0: assigning it or mutating a cell still compiles, and assigning a
  ## buffer of another size makes the next frame a full render.
  s.lastBuffer

proc `lastBuffer=`*(s: var ScreenState, buffer: Buffer) {.inline.} =
  ## Assignment half of `lastBuffer`. Needed separately because a `var` return
  ## alone is not an assignment target on Nim 2.0.x.
  s.lastBuffer = buffer

proc known*(s: ScreenState): bool {.inline.} =
  ## Whether `lastBuffer` is what the screen shows.
  s.known

proc invalidate*(s: var ScreenState, cursorStyle = false) =
  ## Mark unknown so the next frame is a full render. For off-model writes
  ## (free `clearScreen`, `renderCell`, another program) and forced frames.
  ## `cursorStyle`, for off-model writes, also makes the next cursor frame send
  ## its style again, `CursorStyle.Default` only while a reset is owed.
  s.known = false
  inc s.epoch
  if cursorStyle:
    s.styleUnknown = true

proc isInline*(s: ScreenState): bool {.inline.} =
  ## Whether the viewport is inline.
  s.inline

proc originRow*(s: ScreenState): int {.inline.} =
  ## The screen row of the buffer's row 0; 0 unless inline.
  s.originRow

proc cursorRow*(s: ScreenState): int {.inline.} =
  ## Inline: the cursor's row in the viewport after the last frame or clear
  ## that sent anything. A cut write records 0 (best effort).
  s.cursorRow

proc setViewport*(s: var ScreenState, inline: bool, originRow: int = 0) =
  ## Set the viewport: fullscreen, or inline with the buffer's row 0 at
  ## `originRow` (clamped at 0; ignored unless inline). A change marks the
  ## screen unknown: `needsFullRender` only compares areas.
  let row =
    if inline:
      max(originRow, 0)
    else:
      0
  if inline != s.inline or row != s.originRow:
    s.inline = inline
    s.originRow = row
    s.invalidate()

proc viewportRows(termHeight, height: int): int =
  max(min(height, termHeight), 1)

proc planInline*(
    reply: Option[Position], cursorRow, termHeight, height: int
): InlineAnchor =
  ## Place an inline viewport of `height` rows (at most `termHeight`) as
  ## Ratatui does: the cursor is on the row of `reply` and should end up on
  ## viewport row `cursorRow` (-1: the row above the viewport). Append the
  ## rows the viewport needs below the cursor, and move the origin up by the
  ## rows that scrolled the screen. With no reply, line feeds free the bottom
  ## rows wherever the cursor is, and the last row stands in for the cursor's
  ## unknown row: nothing asks again.
  result.height = viewportRows(termHeight, height)
  if reply.isNone:
    result.origin = max(termHeight - result.height, 0)
    result.lines = result.height
    result.cursorRow = result.height - 1
    return
  let row = reply.get.y
  result.lines = max(result.height - cursorRow - 1, 0)
  let missing = max(result.lines - max(termHeight - row - 1, 0), 0)
  result.origin =
    clamp(row - missing - cursorRow, 0, max(termHeight - result.height, 0))
  result.cursorRow = max(min(row + result.lines, termHeight - 1) - result.origin, 0)

proc planStart*(reply: Option[Position], termHeight, height: int): InlineAnchor =
  ## `planInline` at start: from the cursor row, or the next row when the
  ## cursor is not in column 0, so a prompt such as `Name:` stays on its row.
  let cursorRow = if reply.isSome and reply.get.x != 0: -1 else: 0
  planInline(reply, cursorRow, termHeight, height)

proc planBottom*(cursorRow, termHeight, height: int): InlineAnchor =
  ## The bottom rows, for a resize the terminal is not asked about. No line
  ## feeds: they would scroll the viewport into the scrollback each time. The
  ## cursor's row is kept as it was.
  result.height = viewportRows(termHeight, height)
  result.origin = max(termHeight - result.height, 0)
  result.cursorRow = cursorRow

proc enterInline*(s: var ScreenState, anchor: InlineAnchor) =
  ## Record the inline viewport `anchor` places, once its line feeds went out,
  ## and arm `takeExitMove`. The screen becomes unknown even at the same
  ## origin: the line feeds may have scrolled it.
  s.setViewport(true, anchor.origin)
  s.invalidate()
  s.height = anchor.height
  s.cursorRow = anchor.cursorRow
  s.exitArmed = true

proc viewportSize*(s: ScreenState, termSize: Size): Size =
  ## The size frames are drawn at: `termSize`, or its width by the inline
  ## viewport's height.
  if s.inline:
    size(termSize.width, s.height)
  else:
    termSize

proc cursorStyle*(s: ScreenState): CursorStyle {.inline.} =
  ## The cursor style the terminal shows, as far as cursor frames applied it in
  ## full. `CursorStyle.Default` again after `recordCursorReset`.
  s.cursorStyle

proc cursorReset*(s: ScreenState): string =
  ## The bytes that put the cursor style back before the terminal is handed
  ## back: `CursorStyleDefault` if a frame may have left another style, else
  ## "", since `\e[0 q` prints a stray `q` on the Linux console. Write them
  ## under the stdout lock, then `recordCursorReset`.
  if s.styleSent: CursorStyleDefault else: ""

proc cursorResetOwed*(s: ScreenState): bool {.inline.} =
  ## Whether `cursorReset` is non-empty. For a signal handler, which writes
  ## `CursorStyleDefault` itself rather than copy a string.
  s.styleSent

proc markSent*(s: var ScreenState, plan: FramePlan) =
  ## Call before writing `plan`: a restore from a signal that cuts the frame
  ## still knows a non-default DECSCUSR may be out.
  if plan.setsStyle and plan.newStyle != CursorStyle.Default:
    s.styleSent = true

proc recordCursorReset*(s: var ScreenState, outcome: StreamWrite) =
  ## Record the hand back: the next run or resume sends the app's style again.
  ## A reset that did not go out in full stays owed, for a later cleanup, and
  ## leaves the style unknown.
  if outcome == swAll:
    s.styleSent = false
  s.cursorStyle = CursorStyle.Default
  s.styleUnknown = outcome != swAll

template writeCursorReset*(s: var ScreenState, write: untyped) =
  ## Write `cursorReset` with `write`, an expression over the injected `bytes`
  ## that returns the count written, and record the outcome.
  block:
    let bytes {.inject.} = s.cursorReset()
    s.recordCursorReset(outcomeOf(write, bytes.len))

proc takeExitMove*(s: var ScreenState): string =
  ## Inline, once per `enterInline`: the bytes that put the cursor at the start
  ## of the row below the viewport, so the shell continues under the last
  ## frame. CR LF, because raw mode turns off the LF to CR LF mapping.
  if s.inline and s.exitArmed:
    s.exitArmed = false
    result = makeCursorPositionSeq(0, s.originRow + s.height - 1) & "\r\n"

proc rearmExitMove*(s: var ScreenState) =
  ## Make the next `takeExitMove` return the move again: it did not go out.
  s.exitArmed = true

proc planFrame*(
    s: ScreenState, buffer: Buffer, cursor: CursorRequest, wrap: bool
): FramePlan {.raises: [].} =
  ## Plan the next frame: full render while unknown or after resize, else diff.
  ## `wrap` adds DEC 2026 sync output (and `srSyncEnd` to `onPartial`); pass
  ## false when unwrapped or app-managed. Cursor commands go inside the wrap.
  result.epoch = s.epoch
  result.lastStyle = s.cursorStyle
  result.cursorRow = -1
  if not s.known or needsFullRender(s.lastBuffer, buffer, false):
    result.bytes = buildFullRenderOutput(buffer, s.originRow, s.inline)
  else:
    result.bytes = buildDifferentialOutput(s.lastBuffer, buffer, s.originRow)
  # Inline, a cursor below the viewport would land on the lines under it.
  let shown =
    cursor.enabled and showsCursor(cursor.x, cursor.y, cursor.visible) and
    (not s.inline or cursor.y < buffer.area.height)
  if cursor.enabled:
    # A deprecated caller's `lastStyle` that differs also sends the style. One
    # equal to the style can be stale after a hand back, so it is not used.
    if cursor.lastStyle.isSome and cursor.lastStyle.get != cursor.style:
      result.lastStyle = cursor.lastStyle.get
    # `\e[0 q` prints a stray `q` on the Linux console: resend the default
    # only while a reset is owed.
    let send =
      cursor.style != result.lastStyle or
      (s.styleUnknown and (cursor.style != CursorStyle.Default or s.styleSent))
    result.setsStyle = appendCursorCommands(
      result.bytes, cursor.x, cursor.y, shown, cursor.style, send, s.originRow
    )
    result.newStyle = if result.setsStyle: cursor.style else: result.lastStyle
  else:
    result.newStyle = result.lastStyle
  if s.inline and result.bytes.len > 0:
    if shown:
      result.cursorRow = cursor.y
    else:
      # Park at the origin, so re-anchoring knows the cursor's row.
      result.bytes.add(makeCursorPositionSeq(0, s.originRow))
      result.cursorRow = 0
  if wrap and result.bytes.len > 0:
    result.bytes = wrapWithSyncOutput(result.bytes)
    result.onPartial = {srOsc8, srSgr, srSyncEnd}
  else:
    result.onPartial = {srOsc8, srSgr}

proc planClear*(s: ScreenState, size: Size): FramePlan =
  ## Plan a full-screen clear of a `size`-sized screen, recorded as blank at
  ## that size once it goes out. Not wrapped, and a partial write of it leaves
  ## nothing open that the next write has to undo. Inline, it clears from the
  ## origin down instead and leaves the cursor there.
  ## A clear plan names no cursor style: `ResetAndClearScreenSeq` resets SGR but
  ## not DECSCUSR, so `newStyle` stays `CursorStyle.Default`.
  result.kind = pkClear
  result.epoch = s.epoch
  result.clearedSize = size
  if s.inline:
    result.bytes = makeResetAndClearBelowSeq(s.originRow)
    result.cursorRow = 0
  else:
    result.bytes = ResetAndClearScreenSeq
    result.cursorRow = -1

proc stage*(s: var ScreenState, plan: var FramePlan, buffer: var Buffer) =
  ## Adopt `buffer` before the write, so a task that mutates it while the write
  ## runs cannot reach `lastBuffer`. Swaps on matching area (zero-copy steady
  ## state), else copies; `finishAdopt` rolls a swap back on failure.
  if plan.kind == pkFrame:
    if s.lastBuffer.area == buffer.area:
      swap(s.lastBuffer, buffer)
      plan.staging = stSwap
    else:
      s.lastBuffer = buffer
      plan.staging = stCopy
    s.lastBuffer.clearDirty()

proc applyOutcome(s: var ScreenState, plan: FramePlan, outcome: StreamWrite) =
  ## The `known`, `epoch`, cursor row and cursor style half of `finish`,
  ## shared by every variant.
  if plan.setsStyle:
    case outcome
    of swAll:
      s.cursorStyle = plan.newStyle
      # An `invalidate` during the write may have been an off-model style.
      if s.epoch == plan.epoch:
        s.styleUnknown = false
      # Set again: a reset during the write may have cleared it.
      s.styleSent = plan.newStyle != CursorStyle.Default
    of swPartial:
      # The DECSCUSR may or may not have gone out.
      s.styleUnknown = true
    of swNone:
      discard
  if plan.cursorRow >= 0 and outcome != swNone:
    s.cursorRow = if outcome == swAll: plan.cursorRow else: 0
  if outcome == swPartial:
    # Some bytes went out: the screen shows a mix of two frames.
    s.known = false
    inc s.epoch
  elif outcome == swAll and s.epoch == plan.epoch:
    # The frame is on screen, unless something invalidated the screen while the
    # write was in flight: a concurrent `invalidate`, `suspend` or `resume`
    # does not take the stdout lock, and its unknown is the newer truth.
    s.known = true

proc finish*(
    s: var ScreenState, plan: FramePlan, buffer: Buffer, outcome: StreamWrite
) =
  ## Record a written frame whose content the caller keeps (`draw`,
  ## `drawWithCursor`, the low-level `render`): `lastBuffer` becomes `buffer`
  ## when the frame went out in full.
  if plan.kind == pkFrame and outcome == swAll:
    s.lastBuffer = buffer
    s.lastBuffer.clearDirty()
  s.applyOutcome(plan, outcome)

proc finishAdopt*(
    s: var ScreenState, plan: FramePlan, buffer: var Buffer, outcome: StreamWrite
) =
  ## Record a written frame the caller gave up (`drawAdopt`,
  ## `drawWithCursorAdopt`, `drawWithCursorAdoptAsync`): while the screen is
  ## known, `lastBuffer` is the frame it shows, and a caller whose frame did not
  ## go out in full keeps the grid it rendered.
  ##
  ## Unstaged, the frame is adopted after a write that went out in full. Staged,
  ## a swap is rolled back on failure, unless the grid was resized meanwhile
  ## (the screen is unknown then anyway). A staged frame that sent nothing
  ## leaves the screen unknown: the rolled-back storage may have been mutated
  ## during the write, and a copy has already replaced the frame on screen.
  if plan.kind == pkFrame:
    case plan.staging
    of stNone:
      if outcome == swAll:
        if s.lastBuffer.area == buffer.area:
          swap(s.lastBuffer, buffer)
        else:
          s.lastBuffer = buffer
        s.lastBuffer.clearDirty()
    of stSwap:
      if outcome != swAll:
        if s.lastBuffer.area == buffer.area:
          swap(s.lastBuffer, buffer)
          s.lastBuffer.clearDirty()
    of stCopy:
      discard
    if plan.staging != stNone and outcome == swNone:
      s.invalidate()
  s.applyOutcome(plan, outcome)

proc finishClear*(s: var ScreenState, plan: FramePlan, outcome: StreamWrite) =
  ## Record a written clear: the screen shows a blank grid of the cleared size.
  if outcome == swAll:
    s.lastBuffer = newBuffer(plan.clearedSize.width, plan.clearedSize.height)
  s.applyOutcome(plan, outcome)

proc appliedStyle*(plan: FramePlan, outcome: StreamWrite): CursorStyle =
  ## The cursor style the terminal now shows: the one the plan sent when the
  ## frame went out in full, else the previous one, so the next frame sends its
  ## DECSCUSR again.
  if outcome == swAll: plan.newStyle else: plan.lastStyle
