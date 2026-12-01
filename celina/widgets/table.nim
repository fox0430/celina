## Table widget
##
## This module provides table widgets for displaying structured data in rows
## and columns, with support for headers, selection, scrolling, and styling.

import std/[sequtils, options, strutils, unicode]

import base
import ../core/[geometry, buffer, colors, events, borders]

export
  borders.BorderKind, borders.BorderChars, borders.getBorderChars,
  borders.defaultBorderChars

{.push warning[Deprecated]: off.}
export
  borders.BorderStyle, borders.NoBorder, borders.DoubleBorder, borders.RoundedBorder,
  borders.SimpleBorder
{.pop.}

type
  ColumnAlignment* = enum
    ## Column text alignment options
    AlignLeft
    AlignCenter
    AlignRight

  Column* = object ## Table column definition
    title*: string
    width*: Option[int] # Fixed width or auto-size
    alignment*: ColumnAlignment
    style*: Option[Style]

  TableRow* = object ## Table row data
    cells*: seq[string]
    style*: Option[Style] # Optional row-level styling
    selectable*: bool

  SelectionMode* = enum
    ## Table selection behavior
    None # No selection support
    Single # Single row selection
    Multiple # Multiple row selection

  TableStyle* = object ## Style aggregate for table colors
    header*: Style ## Header row style
    normalRow*: Style ## Normal data row style
    selectedRow*: Style ## Selected row style
    highlightedRow*: Style ## Highlighted (focused navigation) row style
    border*: Style ## Border glyph style

  TableCallbacks* = object ## Callback aggregate for table events
    onSelect*: proc(index: int)
    onMultiSelect*: proc(indices: seq[int])
    onHighlight*: proc(index: int)
    onFocus*: proc() ## Called when the table gains keyboard focus
    onBlur*: proc() ## Called when the table loses keyboard focus

  Table* = ref object of Widget ## Table widget for structured data
    columns*: seq[Column]
    rows*: seq[TableRow]
    keyboardFocused*: bool
      ## Keyboard focus. `setFocus`/`isFocused` are the authoritative focus API;
      ## key navigation is gated on this so the table only consumes keys when
      ## it actually holds focus.
    # Selection and navigation
    selectionMode*: SelectionMode
    selectedIndices*: seq[int]
    highlightedIndex*: int # Currently highlighted row
    scrollOffset*: int # First visible row index
    visibleRowCount*: int # Number of data rows visible
    # Display options
    showHeader*: bool
    borderStyle*: BorderKind
    columnSpacing*: int # Space between columns
    showScrollbar*: bool
    # Styling
    headerStyle*: Style
    normalRowStyle*: Style
    selectedRowStyle*: Style
    highlightedRowStyle*: Style
    borderColor*: Style
    # Event handlers
    onSelect*: proc(index: int)
    onMultiSelect*: proc(indices: seq[int])
    onHighlight*: proc(index: int)
    onFocus*: proc() # Called when the table gains keyboard focus
    onBlur*: proc() # Called when the table loses keyboard focus

# Legacy `BorderStyle` type and `NoBorder`/`SimpleBorder`/etc. value aliases
# now live in `core/borders` and are re-exported above. Centralising them
# avoids ambiguous-identifier errors when both `widgets/input` and
# `widgets/table` are imported in the same module.

proc borderStyleOptions*(widget: Table): Style {.deprecated: "Use `borderColor`".} =
  ## Deprecated accessor – use `borderColor` instead.
  widget.borderColor

proc `borderStyleOptions=`*(
    widget: Table, val: Style
) {.deprecated: "Use `borderColor=`".} =
  ## Deprecated setter – use `borderColor=` instead.
  widget.borderColor = val

proc defaultTableStyle*(): TableStyle =
  ## Default style aggregate matching the historical per-field defaults.
  TableStyle(
    header: style(White, BrightBlack),
    normalRow: defaultStyle(),
    selectedRow: style(Black, White),
    highlightedRow: style(White, BrightBlack),
    border: style(BrightBlack),
  )

# Column constructors
proc newColumn*(
    title: string,
    width: Option[int] = none(int),
    alignment: ColumnAlignment = AlignLeft,
    style: Option[Style] = none(Style),
): Column =
  ## Create a new table column
  Column(title: title, width: width, alignment: alignment, style: style)

proc column*(title: string): Column =
  ## Convenience constructor for simple column
  newColumn(title)

proc column*(title: string, width: int): Column =
  ## Create column with fixed width
  newColumn(title, some(width))

proc column*(title: string, alignment: ColumnAlignment): Column =
  ## Create column with specific alignment
  newColumn(title, alignment = alignment)

# Row constructors
proc newTableRow*(
    cells: seq[string], style: Option[Style] = none(Style), selectable: bool = true
): TableRow =
  ## Create a new table row
  TableRow(cells: cells, style: style, selectable: selectable)

proc tableRow*(cells: seq[string]): TableRow =
  ## Convenience constructor for simple row
  newTableRow(cells)

proc tableRow*(cells: seq[string], style: Style): TableRow =
  ## Create styled row
  newTableRow(cells, some(style))

proc firstSelectable(widget: Table, first, last: int): int =
  ## First selectable row in `first .. last`, or -1 when there is none.
  var i = max(first, 0)
  let stop = min(last, widget.rows.len - 1)
  while i <= stop:
    if widget.rows[i].selectable:
      return i
    inc i
  -1

proc lastSelectable(widget: Table, first, last: int): int =
  ## Last selectable row in `first .. last`, or -1 when there is none.
  var i = min(last, widget.rows.len - 1)
  let stop = max(first, 0)
  while i >= stop:
    if widget.rows[i].selectable:
      return i
    dec i
  -1

proc nearestSelectable(widget: Table, index: int): int =
  ## First selectable row at or after `index`, else the last one before it.
  result = widget.firstSelectable(index, widget.rows.high)
  if result < 0:
    result = widget.lastSelectable(0, index - 1)

# Table widget constructors
proc newTable*(
    columns: seq[Column] = @[],
    rows: seq[TableRow] = @[],
    selectionMode: SelectionMode = Single,
    showHeader: bool = true,
    border: BorderKind = bkSimple,
    columnSpacing: int = 1,
    showScrollbar: bool = true,
    style: TableStyle = defaultTableStyle(),
    callbacks: TableCallbacks = TableCallbacks(),
): Table =
  ## Create a new Table widget using `TableStyle` and `TableCallbacks` aggregates.
  result = Table(
    columns: columns,
    rows: rows,
    keyboardFocused: false,
    selectionMode: selectionMode,
    selectedIndices: @[],
    highlightedIndex: -1,
    scrollOffset: 0,
    visibleRowCount: 0,
    showHeader: showHeader,
    borderStyle: border,
    columnSpacing: columnSpacing,
    showScrollbar: showScrollbar,
    headerStyle: style.header,
    normalRowStyle: style.normalRow,
    selectedRowStyle: style.selectedRow,
    highlightedRowStyle: style.highlightedRow,
    borderColor: style.border,
    onSelect: callbacks.onSelect,
    onMultiSelect: callbacks.onMultiSelect,
    onHighlight: callbacks.onHighlight,
    onFocus: callbacks.onFocus,
    onBlur: callbacks.onBlur,
  )
  result.highlightedIndex = result.firstSelectable(0, rows.high)

proc newTable*(
    columns: seq[Column],
    rows: seq[TableRow],
    selectionMode: SelectionMode,
    showHeader: bool,
    borderStyle: BorderKind,
    columnSpacing: int,
    showScrollbar: bool,
    headerStyle: Style,
    normalRowStyle: Style = defaultStyle(),
    selectedRowStyle: Style = style(Black, White),
    highlightedRowStyle: Style = style(White, BrightBlack),
    borderStyleOptions: Style = style(BrightBlack),
    onSelect: proc(index: int) = nil,
    onMultiSelect: proc(indices: seq[int]) = nil,
    onHighlight: proc(index: int) = nil,
): Table {.deprecated: "Use newTable with TableStyle/TableCallbacks aggregate".} =
  ## Deprecated: legacy form taking individual style and callback parameters.
  ##
  ## The required positional `headerStyle` disambiguates this overload from
  ## the aggregate-based one.
  newTable(
    columns = columns,
    rows = rows,
    selectionMode = selectionMode,
    showHeader = showHeader,
    border = borderStyle,
    columnSpacing = columnSpacing,
    showScrollbar = showScrollbar,
    style = TableStyle(
      header: headerStyle,
      normalRow: normalRowStyle,
      selectedRow: selectedRowStyle,
      highlightedRow: highlightedRowStyle,
      border: borderStyleOptions,
    ),
    callbacks = TableCallbacks(
      onSelect: onSelect, onMultiSelect: onMultiSelect, onHighlight: onHighlight
    ),
  )

proc table*(columns: seq[string]): Table =
  ## Convenience constructor from column titles
  let cols = columns.mapIt(column(it))
  newTable(cols)

proc table*(columns: seq[string], rows: seq[seq[string]]): Table =
  ## Convenience constructor from column titles and row data
  let cols = columns.mapIt(column(it))
  let tableRows = rows.mapIt(tableRow(it))
  newTable(cols, tableRows)

# Column management
proc addColumn*(widget: Table, col: Column) =
  ## Add a column to the table
  widget.columns.add(col)

proc addColumn*(widget: Table, title: string, width: Option[int] = none(int)) =
  ## Add a simple column to the table
  widget.addColumn(newColumn(title, width))

proc removeColumn*(widget: Table, index: int) =
  ## Remove a column from the table
  if index >= 0 and index < widget.columns.len:
    widget.columns.delete(index)
    # Remove corresponding cells from all rows
    for row in widget.rows.mitems:
      if index < row.cells.len:
        row.cells.delete(index)

# Focus helpers
proc isFocusable(widget: Table): bool {.inline.} =
  ## A table accepts keyboard focus only while it has at least one selectable
  ## row to navigate. Backs both `canFocus` and `syncKeyboardFocus` so the focus
  ## rule lives in a single place.
  widget.selectionMode != None and widget.rows.anyIt(it.selectable)

proc syncKeyboardFocus(widget: Table) =
  ## Relinquish keyboard focus (firing `onBlur`) when the table can no longer
  ## hold it -- e.g. after its last selectable row is removed -- so
  ## `keyboardFocused` never disagrees with `canFocus`. Mirrors `setFocus`
  ## refusing focus up front; a no-longer-focusable table neither keeps
  ## reporting focus nor silently swallows navigation keys.
  if widget.keyboardFocused and not widget.isFocusable():
    widget.updateKeyboardFocus(false)

# Row management
proc addRow*(widget: Table, row: TableRow) =
  ## Add a row to the table
  widget.rows.add(row)
  if widget.highlightedIndex < 0 and row.selectable:
    widget.highlightedIndex = widget.rows.len - 1

proc addRow*(widget: Table, cells: seq[string]) =
  ## Add a simple row to the table
  widget.addRow(tableRow(cells))

proc scrollIntoView(widget: Table, index: int) =
  ## Scroll so that `index` is visible, from either side
  if index < widget.scrollOffset:
    widget.scrollOffset = index
  elif widget.visibleRowCount > 0 and
      index >= widget.scrollOffset + widget.visibleRowCount:
    widget.scrollOffset = index - widget.visibleRowCount + 1

proc removeRow*(widget: Table, index: int) =
  ## Remove a row from the table
  if index >= 0 and index < widget.rows.len:
    let wasHighlighted = index == widget.highlightedIndex
    widget.rows.delete(index)
    if index < widget.scrollOffset:
      dec widget.scrollOffset
    # Adjust selection and highlight indices
    widget.selectedIndices = widget.selectedIndices.filterIt(it != index).mapIt(
        if it > index:
          it - 1
        else:
          it
      )
    if wasHighlighted:
      widget.highlightedIndex = widget.nearestSelectable(index)
      if widget.highlightedIndex >= 0:
        widget.scrollIntoView(widget.highlightedIndex)
    elif index < widget.highlightedIndex:
      dec widget.highlightedIndex
    if widget.highlightedIndex >= widget.rows.len:
      widget.highlightedIndex = widget.rows.len - 1
    widget.syncKeyboardFocus()

proc clearRows*(widget: Table) =
  ## Clear all rows from the table
  widget.rows = @[]
  widget.selectedIndices = @[]
  widget.highlightedIndex = -1
  widget.scrollOffset = 0
  widget.syncKeyboardFocus()

proc setData*(widget: Table, rows: seq[seq[string]]) =
  ## Replace all row data
  widget.rows = rows.mapIt(tableRow(it))
  widget.selectedIndices = @[]
  widget.highlightedIndex = if rows.len > 0: 0 else: -1
  widget.scrollOffset = 0
  widget.syncKeyboardFocus()

# Selection management
proc selectRow*(widget: Table, index: int) =
  ## Select a row (respecting selection mode)
  if index < 0 or index >= widget.rows.len or not widget.rows[index].selectable:
    return

  case widget.selectionMode
  of None:
    return
  of Single:
    widget.selectedIndices = @[index]
    if widget.onSelect != nil:
      widget.onSelect(index)
  of Multiple:
    if index notin widget.selectedIndices:
      widget.selectedIndices.add(index)
    if widget.onMultiSelect != nil:
      widget.onMultiSelect(widget.selectedIndices)

proc deselectRow*(widget: Table, index: int) =
  ## Deselect a row (for multiple selection mode)
  if widget.selectionMode == Multiple:
    widget.selectedIndices = widget.selectedIndices.filterIt(it != index)
    if widget.onMultiSelect != nil:
      widget.onMultiSelect(widget.selectedIndices)

proc toggleSelection*(widget: Table, index: int) =
  ## Toggle selection of a row
  if index < 0 or index >= widget.rows.len or not widget.rows[index].selectable:
    return

  if index in widget.selectedIndices:
    widget.deselectRow(index)
  else:
    widget.selectRow(index)

proc clearSelection*(widget: Table) =
  ## Clear all selections
  widget.selectedIndices = @[]
  case widget.selectionMode
  of Multiple:
    if widget.onMultiSelect != nil:
      widget.onMultiSelect(@[])
  of Single:
    if widget.onSelect != nil:
      widget.onSelect(-1)
  else:
    discard

proc isSelected*(widget: Table, index: int): bool =
  ## Check if a row is selected
  index in widget.selectedIndices

# Navigation
proc highlightNext*(widget: Table) =
  ## Move highlight to next selectable row
  if widget.rows.len == 0:
    return

  var newIndex = widget.highlightedIndex + 1
  while newIndex < widget.rows.len:
    if widget.rows[newIndex].selectable:
      widget.highlightedIndex = newIndex
      widget.scrollIntoView(newIndex)
      if widget.onHighlight != nil:
        widget.onHighlight(newIndex)
      return
    newIndex.inc()
  if widget.highlightedIndex in 0 ..< widget.rows.len:
    widget.scrollIntoView(widget.highlightedIndex)

proc highlightPrevious*(widget: Table) =
  ## Move highlight to previous selectable row
  if widget.rows.len == 0:
    return

  var newIndex = widget.highlightedIndex - 1
  while newIndex >= 0:
    if widget.rows[newIndex].selectable:
      widget.highlightedIndex = newIndex
      widget.scrollIntoView(newIndex)
      if widget.onHighlight != nil:
        widget.onHighlight(newIndex)
      return
    newIndex.dec()
  if widget.highlightedIndex in 0 ..< widget.rows.len:
    widget.scrollIntoView(widget.highlightedIndex)

proc scrollUp*(widget: Table, lines: int = 1) =
  ## Scroll the table up
  let maxScroll = max(0, widget.rows.len - widget.visibleRowCount)
  widget.scrollOffset = clamp(widget.scrollOffset - lines, 0, maxScroll)

proc scrollDown*(widget: Table, lines: int = 1) =
  ## Scroll the table down
  let maxScroll = max(0, widget.rows.len - widget.visibleRowCount)
  widget.scrollOffset = clamp(widget.scrollOffset + lines, 0, maxScroll)

proc highlightFirst*(widget: Table) =
  ## Move highlight to first selectable row (vim: gg)
  for i in 0 ..< widget.rows.len:
    if widget.rows[i].selectable:
      widget.highlightedIndex = i
      widget.scrollOffset = 0
      if widget.onHighlight != nil:
        widget.onHighlight(i)
      break

proc highlightLast*(widget: Table) =
  ## Move highlight to last selectable row (vim: G)
  for i in countdown(widget.rows.len - 1, 0):
    if widget.rows[i].selectable:
      widget.highlightedIndex = i
      if widget.visibleRowCount > 0:
        widget.scrollOffset = max(0, i - widget.visibleRowCount + 1)
      if widget.onHighlight != nil:
        widget.onHighlight(i)
      break

proc isRowVisible(widget: Table, index: int): bool =
  ## True when the row lies inside the drawn page.
  index >= 0 and index < widget.rows.len and widget.visibleRowCount > 0 and
    index >= widget.scrollOffset and index < widget.scrollOffset + widget.visibleRowCount

proc revealHighlight(widget: Table) =
  ## Scroll the table so that the highlighted row is visible.
  if widget.visibleRowCount <= 0 or widget.highlightedIndex < 0:
    return
  widget.scrollIntoView(widget.highlightedIndex)
  widget.scrollOffset =
    clamp(widget.scrollOffset, 0, max(0, widget.rows.len - widget.visibleRowCount))

proc normalizeHighlight(widget: Table) =
  ## Snap a highlight left past the last row back into the table. `rows` and
  ## `highlightedIndex` are public, so a caller that replaces `rows` can leave
  ## the index out of range.
  if widget.highlightedIndex >= widget.rows.len:
    widget.highlightedIndex = widget.rows.len - 1

proc selectableInPage(widget: Table, direction: int): int =
  ## First selectable row from the page edge in `direction`, looking past the
  ## page when it has none.
  let first = widget.scrollOffset
  let last = min(first + widget.visibleRowCount - 1, widget.rows.len - 1)
  if direction > 0:
    result = widget.firstSelectable(first, last)
    if result < 0:
      result = widget.firstSelectable(last + 1, widget.rows.len - 1)
  else:
    result = widget.lastSelectable(first, last)
    if result < 0:
      result = widget.lastSelectable(0, first - 1)

proc followsPageDirection(previous, landed, direction: int): bool =
  ## True when moving to `landed` does not go against the page move.
  ## `direction` is 1 for down and -1 for up.
  previous < 0 or (direction > 0 and landed >= previous) or
    (direction < 0 and landed <= previous)

proc isAheadOfPage(widget: Table, index: int, direction: int): bool =
  ## True when the row lies past the drawn page in `direction`.
  if direction > 0:
    index >= widget.scrollOffset + widget.visibleRowCount
  else:
    index < widget.scrollOffset

proc settlePageHighlight(
    widget: Table, target, previous, direction: int, previousVisible: bool
) =
  ## Keep the highlight on screen after a page move: prefer `target`, keep
  ## `previous` while it is still on screen, and otherwise search from the page
  ## edge. A row behind `previous` is not taken, so the highlight never moves
  ## against the key. A highlight that was already off screen is revealed only
  ## when it lies in the key direction, so the view never ends up scrolled
  ## against the key.
  var landed = target
  if landed >= 0 and widget.isRowVisible(landed) and
      followsPageDirection(previous, landed, direction):
    widget.highlightedIndex = landed
  elif widget.isRowVisible(previous):
    return
  else:
    landed = widget.selectableInPage(direction)
    if landed >= 0 and followsPageDirection(previous, landed, direction):
      widget.highlightedIndex = landed
    elif previous >= 0 and (
      previousVisible or widget.isAheadOfPage(previous, direction)
    ):
      widget.revealHighlight()
      return
    else:
      return
  widget.revealHighlight()
  if widget.highlightedIndex != previous and widget.onHighlight != nil:
    widget.onHighlight(widget.highlightedIndex)

proc pageUp*(widget: Table) =
  ## Scroll up by half a page, at least one row (vim: Ctrl-U). The highlight is
  ## kept visible: one above the page is revealed (even past half a page), and
  ## the move is undone rather than hiding it when no selectable row is above.
  ## A highlight already left off screen below the page is not chased.
  if widget.visibleRowCount <= 0:
    return
  if widget.rows.len == 0:
    widget.scrollOffset = 0
    return
  widget.normalizeHighlight()
  let previous = widget.highlightedIndex
  let previousVisible = widget.isRowVisible(previous)
  let scrollAmount = max(1, widget.visibleRowCount div 2)
  widget.scrollUp(scrollAmount)

  let start = max(0, min(previous, widget.rows.len - 1) - scrollAmount)
  var target = widget.lastSelectable(0, start)
  if target < 0:
    target = widget.firstSelectable(start, previous - 1)
  widget.settlePageHighlight(target, previous, -1, previousVisible)

proc pageDown*(widget: Table) =
  ## Scroll down by half a page, at least one row (vim: Ctrl-D). The highlight
  ## is kept visible: one below the page is revealed (even past half a page),
  ## and the move is undone rather than hiding it when no selectable row is
  ## below. A highlight already left off screen above the page is not chased.
  if widget.visibleRowCount <= 0:
    return
  if widget.rows.len == 0:
    widget.scrollOffset = 0
    return
  widget.normalizeHighlight()
  let previous = widget.highlightedIndex
  let previousVisible = widget.isRowVisible(previous)
  let scrollAmount = max(1, widget.visibleRowCount div 2)
  widget.scrollDown(scrollAmount)

  let start =
    min(widget.rows.len - 1, max(0, min(previous, widget.rows.len - 1) + scrollAmount))
  var target = widget.firstSelectable(start, widget.rows.len - 1)
  if target < 0:
    target = widget.lastSelectable(previous + 1, start)
  widget.settlePageHighlight(target, previous, 1, previousVisible)

proc fullPageUp*(widget: Table) =
  ## Scroll up by a full page (vim: Ctrl-B). The highlight follows the same
  ## visibility rules as `pageUp`.
  if widget.visibleRowCount <= 0:
    return
  if widget.rows.len == 0:
    widget.scrollOffset = 0
    return
  widget.normalizeHighlight()
  let previous = widget.highlightedIndex
  let previousVisible = widget.isRowVisible(previous)
  widget.scrollUp(widget.visibleRowCount)
  let last = min(widget.scrollOffset + widget.visibleRowCount - 1, widget.rows.len - 1)
  let target = widget.firstSelectable(widget.scrollOffset, last)
  widget.settlePageHighlight(target, previous, -1, previousVisible)

proc fullPageDown*(widget: Table) =
  ## Scroll down by a full page (vim: Ctrl-F). The highlight follows the same
  ## visibility rules as `pageDown`.
  if widget.visibleRowCount <= 0:
    return
  if widget.rows.len == 0:
    widget.scrollOffset = 0
    return
  widget.normalizeHighlight()
  let previous = widget.highlightedIndex
  let previousVisible = widget.isRowVisible(previous)
  widget.scrollDown(widget.visibleRowCount)
  let last = min(widget.scrollOffset + widget.visibleRowCount - 1, widget.rows.len - 1)
  let target = widget.firstSelectable(widget.scrollOffset, last)
  widget.settlePageHighlight(target, previous, 1, previousVisible)

# Event handling for vim-like navigation
proc handleKeyEvent*(widget: Table, event: KeyEvent): EventResult =
  ## Handle keyboard input for the table with vim-like navigation.
  ## Returns `erConsume` when the table reacted to the event, `erContinue`
  ## otherwise.
  # Only consume navigation/selection keys while holding keyboard focus.
  if not widget.keyboardFocused:
    return erContinue
  if widget.rows.len == 0:
    return erContinue

  case event.code
  of ArrowUp:
    widget.highlightPrevious()
    return erConsume
  of ArrowDown:
    widget.highlightNext()
    return erConsume
  of ArrowLeft, ArrowRight:
    # Reserved for future horizontal scrolling — propagate for now.
    return erContinue
  of Home:
    widget.highlightFirst()
    return erConsume
  of End:
    widget.highlightLast()
    return erConsume
  of PageUp:
    widget.fullPageUp()
    return erConsume
  of PageDown:
    widget.fullPageDown()
    return erConsume
  of Enter, Space:
    if widget.highlightedIndex >= 0 and widget.selectionMode != None:
      if event.code == Space and widget.selectionMode == Multiple:
        widget.toggleSelection(widget.highlightedIndex)
      else:
        widget.selectRow(widget.highlightedIndex)
      return erConsume
  of Char:
    case event.char
    # Vim-like navigation
    of "j": # Down
      widget.highlightNext()
      return erConsume
    of "k": # Up
      widget.highlightPrevious()
      return erConsume
    of "g": # Go to first (gg in vim, but single g for simplicity)
      widget.highlightFirst()
      return erConsume
    of "G": # Go to last
      widget.highlightLast()
      return erConsume
    of "h", "l":
      # Reserved for future horizontal scrolling — propagate for now.
      return erContinue
    # Vim-like scrolling
    of "u": # Half page up (Ctrl-U in vim)
      widget.pageUp()
      return erConsume
    of "d": # Half page down (Ctrl-D in vim)
      widget.pageDown()
      return erConsume
    of "b": # Full page up (Ctrl-B in vim)
      widget.fullPageUp()
      return erConsume
    of "f": # Full page down (Ctrl-F in vim)
      widget.fullPageDown()
      return erConsume
    # Selection
    of " ": # Space for selection
      if widget.highlightedIndex >= 0 and widget.selectionMode != None:
        if widget.selectionMode == Multiple:
          widget.toggleSelection(widget.highlightedIndex)
        else:
          widget.selectRow(widget.highlightedIndex)
        return erConsume
    of "v": # Visual mode toggle (for multiple selection)
      if widget.highlightedIndex >= 0 and widget.selectionMode == Multiple:
        widget.toggleSelection(widget.highlightedIndex)
        return erConsume
    else:
      return erContinue
  of Escape:
    # Clear selection on Escape
    if widget.selectedIndices.len > 0:
      widget.clearSelection()
      return erConsume
    return erContinue
  else:
    return erContinue

# Generated: Table currently only handles key events.
defineKeyDispatch(Table)

# Utility functions for table layout
proc calculateColumnWidths*(widget: Table, availableWidth: int): seq[int] =
  ## Calculate actual column widths based on content and constraints
  result = newSeq[int](widget.columns.len)

  if widget.columns.len == 0:
    return

  var totalFixedWidth = 0
  var flexColumns: seq[int] = @[]

  # Calculate space needed for borders and spacing
  let verticalBorders =
    if widget.borderStyle == bkNone:
      0
    else:
      widget.columns.len + 1
  let totalSpacing = (widget.columns.len - 1) * widget.columnSpacing + verticalBorders
  let contentWidth = max(0, availableWidth - totalSpacing)

  # First pass: handle fixed-width columns
  for i, col in widget.columns:
    if col.width.isSome:
      result[i] = col.width.get()
      totalFixedWidth += result[i]
    else:
      flexColumns.add(i)
      # Start with minimum width based on header
      result[i] = col.title.displayWidth

  # If total fixed width exceeds available content width, scale down proportionally.
  # Fixed columns collapse like flex columns when the area is too narrow; the
  # final guard below guarantees the total never exceeds contentWidth.
  if totalFixedWidth > contentWidth and totalFixedWidth > 0:
    let scaleFactor = contentWidth.float / totalFixedWidth.float
    for i, col in widget.columns:
      if col.width.isSome:
        result[i] = int(result[i].float * scaleFactor)

  # Footprint of the fixed columns after any scaling above.
  var fixedWidth = 0
  for i, col in widget.columns:
    if col.width.isSome:
      fixedWidth += result[i]

  # Calculate minimum widths for flex columns based on content
  for colIndex in flexColumns:
    for row in widget.rows:
      if colIndex < row.cells.len:
        result[colIndex] = max(result[colIndex], row.cells[colIndex].displayWidth)

  # Fit the flexible columns into the width left over after the fixed columns.
  if flexColumns.len > 0:
    let flexBudget = max(0, contentWidth - fixedWidth)
    let flexContentWidth = flexColumns.mapIt(result[it]).foldl(a + b, 0)
    if flexContentWidth > flexBudget:
      # Content is wider than the space available: scale the flex columns down
      # proportionally so the table stays inside its area instead of growing to
      # fit the content and overrunning the widget bounds. Columns that no
      # longer fit collapse to zero and are dropped from the render.
      if flexContentWidth > 0:
        let scaleFactor = flexBudget.float / flexContentWidth.float
        for colIndex in flexColumns:
          result[colIndex] = max(0, int(result[colIndex].float * scaleFactor))
    else:
      # Spare room: distribute it evenly among the flex columns.
      let additionalWidth = (flexBudget - flexContentWidth) div flexColumns.len
      for colIndex in flexColumns:
        result[colIndex] += additionalWidth

  # Final guard: rounding and the per-column minimum on fixed columns can still
  # leave the total over the content width. Trim the widest column (dropping it
  # entirely if need be) until the row fits, so the computed widths never imply
  # a table wider than its area no matter how wide the cell content is.
  var usedWidth = result.foldl(a + b, 0)
  while usedWidth > contentWidth:
    var widest = -1
    for i in 0 ..< result.len:
      if result[i] > 0 and (widest == -1 or result[i] > result[widest]):
        widest = i
    if widest == -1:
      break # every column already collapsed to zero
    result[widest].dec
    usedWidth.dec

proc calculateTotalLineWidth*(
    columnWidths: seq[int], columnSpacing: int, hasBorders: bool
): int =
  ## Calculate the total width needed for a table line including borders and spacing
  let visibleColumns = columnWidths.filterIt(it > 0)
  result = visibleColumns.foldl(a + b, 0)
  if visibleColumns.len > 1:
    result += (visibleColumns.len - 1) * columnSpacing
  if hasBorders:
    # Left border + one separator between each pair of visible columns + right
    # border. With no visible columns the line is still the two outer borders
    # (matching the degenerate `topLeft & topRight` the border rows emit), so
    # the minimum is 2 — never 1, which would make the empty-row width math
    # below go negative.
    if visibleColumns.len == 0:
      result += 2
    else:
      result += visibleColumns.len + 1

proc formatCell*(content: string, width: int, alignment: ColumnAlignment): string =
  ## Format a cell's content within the given width
  if content.displayWidth > width:
    if width <= 3:
      return "...".truncateToWidth(width)
    let truncated = content.truncateToWidth(width - 3) & "..."
    # truncateToWidth may leave us short when a wide char gets dropped
    return truncated & " ".repeat(max(0, width - truncated.displayWidth))

  let padding = width - content.displayWidth
  case alignment
  of AlignLeft:
    content & " ".repeat(padding)
  of AlignRight:
    " ".repeat(padding) & content
  of AlignCenter:
    let leftPad = padding div 2
    let rightPad = padding - leftPad
    " ".repeat(leftPad) & content & " ".repeat(rightPad)

proc hasVisibleColumnAfter(columnWidths: seq[int], index: int): bool =
  ## True when some column after `index` is still visible (width > 0). The last
  ## *visible* column gets no trailing spacing/separator even when later columns
  ## exist but have collapsed to zero width. Keying the separators off this
  ## (rather than the raw index) keeps the rendered line width in step with
  ## `calculateTotalLineWidth`, which counts separators per visible column — so
  ## the scrollbar lands on the real right border and no dangling separator is
  ## drawn before it.
  for j in index + 1 ..< columnWidths.len:
    if columnWidths[j] > 0:
      return true
  false

proc drawClipped(b: var Buffer, x, y: int, area: Rect, text: string, style: Style) =
  ## Write `text` on row `y`, clipped to `area`. A row outside the vertical span
  ## `[area.y, area.bottom)` is dropped whole; within a row, grapheme clusters
  ## outside the column range `[area.x, area.right)` — and any wide cluster
  ## straddling an edge — are dropped. This keeps the table strictly inside the
  ## area it was handed: border glyphs, rounding, a collapsed scrollbar position,
  ## or a line that doesn't fit the remaining height can no longer spill past any
  ## edge and corrupt the neighbouring widgets that share the screen buffer.
  ##
  ## Clip by grapheme cluster (not per code point) so the width measured here
  ## matches how `setString` lays the cluster out — a VS16/ZWJ emoji that renders
  ## in two columns is counted as two, so it can no longer sneak one column past
  ## the right edge.
  let leftEdge = area.x
  let rightEdge = area.right
  if text.len == 0 or leftEdge >= rightEdge or x >= rightEdge:
    return
  if y < area.y or y >= area.bottom:
    return
  # Measure with `clusterMetrics` (no per-cluster string build) to locate the
  # contiguous run of visible clusters as a rune range, then materialize that
  # slice once. Clusters left of `leftEdge` and the first cluster that would
  # spill past `rightEdge` (and everything after it) are excluded.
  let runes = text.toRunes
  var col = x
  var drawX = -1
  var startIdx = -1
  var endIdx = runes.len
  for (leadIdx, w) in clusterMetrics(runes):
    if col >= rightEdge or col + w > rightEdge:
      endIdx = leadIdx # this cluster would spill past the right edge
      break
    if col >= leftEdge and startIdx < 0:
      drawX = col
      startIdx = leadIdx
    # clusters left of (or straddling) leftEdge are dropped
    col += w
  if startIdx >= 0 and startIdx < endIdx:
    var visible = ""
    for j in startIdx ..< endIdx:
      visible.add($runes[j])
    b.setString(drawX, y, visible, style, tabWidth = 0)

# Table widget methods
method render*(widget: Table, area: Rect, buf: var Buffer) =
  ## Render the table widget
  if area.isEmpty or widget.columns.len == 0:
    return

  # All table drawing goes through `emit`, which clips every write to `area`
  # (both axes) so nothing can ever spill past the rectangle the table was given.
  template emit(ex, ey: int, text: string, st: Style) =
    drawClipped(buf, ex, ey, area, text, st)

  # Reserve the scrollbar column up front so the bar never sits on top of cell
  # content. Derive the row count from the fixed chrome (top border, header,
  # separator, bottom border) and assign it to `visibleRowCount` so the
  # reservation and the row loop can never disagree about how many rows fit.
  let headerRows =
    (if widget.borderStyle != bkNone: 1 else: 0) + (if widget.showHeader: 1 else: 0) +
    (if widget.showHeader and widget.borderStyle != bkNone: 1 else: 0)
  widget.visibleRowCount =
    max(0, area.height - headerRows - (if widget.borderStyle != bkNone: 1 else: 0))
  let needsScrollbar =
    widget.showScrollbar and widget.visibleRowCount > 0 and
    widget.rows.len > widget.visibleRowCount
  let scrollbarColumns = if needsScrollbar: 1 else: 0

  let columnWidths = widget.calculateColumnWidths(area.width - scrollbarColumns)
  let borderChars = getBorderChars(widget.borderStyle)

  # Calculate actual table width (the reserved scrollbar column is part of it)
  let hasBorders = widget.borderStyle != bkNone
  let actualTableWidth =
    calculateTotalLineWidth(columnWidths, widget.columnSpacing, hasBorders) +
    scrollbarColumns

  var currentY = area.y

  # Render top border
  if widget.borderStyle != bkNone:
    var borderLine = borderChars.topLeft
    for i, width in columnWidths:
      if width > 0:
        borderLine.add(borderChars.horizontal.repeat(width))
        if hasVisibleColumnAfter(columnWidths, i):
          borderLine.add(borderChars.horizontal.repeat(widget.columnSpacing))
          borderLine.add(borderChars.topT)
    if scrollbarColumns > 0:
      borderLine.add(borderChars.horizontal)
    borderLine.add(borderChars.topRight)
    emit(area.x, currentY, borderLine, widget.borderColor)
    currentY += 1

  # Render header if enabled
  if widget.showHeader and currentY < area.y + area.height:
    let hasBorders = widget.borderStyle != bkNone
    var currentX = area.x

    # Render left border
    if hasBorders:
      emit(currentX, currentY, borderChars.vertical, widget.borderColor)
      currentX += 1

    # Render each header cell with proper styling
    for i, col in widget.columns:
      if i < columnWidths.len and columnWidths[i] > 0:
        let cellContent = formatCell(col.title, columnWidths[i], col.alignment)
        let cellStyle =
          if col.style.isSome:
            col.style.get()
          else:
            widget.headerStyle
        emit(currentX, currentY, cellContent, cellStyle)
        currentX += columnWidths[i]

        # Render column spacing and separator
        if hasVisibleColumnAfter(columnWidths, i):
          emit(currentX, currentY, " ".repeat(widget.columnSpacing), widget.headerStyle)
          currentX += widget.columnSpacing
          if hasBorders:
            emit(currentX, currentY, borderChars.vertical, widget.borderColor)
            currentX += 1

    if scrollbarColumns > 0:
      emit(currentX, currentY, " ", widget.headerStyle)
      currentX += 1

    # Render right border
    if hasBorders:
      emit(currentX, currentY, borderChars.vertical, widget.borderColor)

    currentY += 1

    # Header separator
    if widget.borderStyle != bkNone:
      var separatorLine = borderChars.leftT
      for i, width in columnWidths:
        if width > 0:
          separatorLine.add(borderChars.horizontal.repeat(width))
          if hasVisibleColumnAfter(columnWidths, i):
            separatorLine.add(borderChars.horizontal.repeat(widget.columnSpacing))
            separatorLine.add(borderChars.cross)
      if scrollbarColumns > 0:
        separatorLine.add(borderChars.horizontal)
      separatorLine.add(borderChars.rightT)
      emit(area.x, currentY, separatorLine, widget.borderColor)
      currentY += 1

  # Ensure scroll offset is valid
  let maxScroll = max(0, widget.rows.len - widget.visibleRowCount)
  widget.scrollOffset = clamp(widget.scrollOffset, 0, maxScroll)

  # Position the scrollbar on its reserved column inside the right border
  let scrollbarX =
    area.x + actualTableWidth - (if widget.borderStyle != bkNone: 2 else: 1)
  var scrollbarHeight = 0
  var scrollbarPos = 0
  var scrollbarThumbSize = 0

  if needsScrollbar:
    # Calculate scrollbar metrics
    scrollbarHeight = widget.visibleRowCount
    scrollbarThumbSize =
      max(1, (widget.visibleRowCount * scrollbarHeight) div widget.rows.len)
    if widget.rows.len > widget.visibleRowCount:
      scrollbarPos =
        (widget.scrollOffset * (scrollbarHeight - scrollbarThumbSize)) div
        (widget.rows.len - widget.visibleRowCount)

  # Render visible rows
  for i in 0 ..< widget.visibleRowCount:
    if currentY >= area.y + area.height:
      break

    let rowIndex = widget.scrollOffset + i

    if rowIndex >= widget.rows.len:
      # Empty row
      var emptyLine = ""
      let hasBorders = widget.borderStyle != bkNone
      let expectedWidth =
        calculateTotalLineWidth(columnWidths, widget.columnSpacing, hasBorders) +
        scrollbarColumns

      if hasBorders:
        emptyLine =
          borderChars.vertical & " ".repeat(max(0, expectedWidth - 2)) &
          borderChars.vertical
      else:
        emptyLine = " ".repeat(expectedWidth)

      emit(area.x, currentY, emptyLine, widget.normalRowStyle)

      # Render scrollbar for empty row (inside the border)
      if needsScrollbar:
        let relativeY = i
        if relativeY >= scrollbarPos and relativeY < scrollbarPos + scrollbarThumbSize:
          emit(scrollbarX, currentY, "█", style(BrightBlack))
        else:
          emit(scrollbarX, currentY, "│", style(BrightBlack))

      currentY += 1
      continue

    let row = widget.rows[rowIndex]
    let isSelected = rowIndex in widget.selectedIndices
    let isHighlighted = rowIndex == widget.highlightedIndex and widget.keyboardFocused

    # Determine row style
    let rowStyle =
      if row.style.isSome:
        row.style.get()
      elif isSelected and isHighlighted:
        # Combine styles
        style(
          widget.highlightedRowStyle.fg, widget.selectedRowStyle.bg,
          widget.selectedRowStyle.modifiers,
        )
      elif isSelected:
        widget.selectedRowStyle
      elif isHighlighted:
        widget.highlightedRowStyle
      else:
        widget.normalRowStyle

    let hasBorders = widget.borderStyle != bkNone
    var currentX = area.x

    # Render left border
    if hasBorders:
      emit(currentX, currentY, borderChars.vertical, widget.borderColor)
      currentX += 1

    # Render each data cell with proper styling
    for colIndex, col in widget.columns:
      if colIndex < columnWidths.len and columnWidths[colIndex] > 0:
        let cellContent =
          if colIndex < row.cells.len:
            formatCell(row.cells[colIndex], columnWidths[colIndex], col.alignment)
          else:
            " ".repeat(columnWidths[colIndex])

        # Apply row style only to cell content, not borders
        let cellStyle =
          if row.style.isSome:
            row.style.get()
          else:
            rowStyle
        emit(currentX, currentY, cellContent, cellStyle)
        currentX += columnWidths[colIndex]

        # Render column spacing and separator
        if hasVisibleColumnAfter(columnWidths, colIndex):
          emit(currentX, currentY, " ".repeat(widget.columnSpacing), cellStyle)
          currentX += widget.columnSpacing
          if hasBorders:
            emit(currentX, currentY, borderChars.vertical, widget.borderColor)
            currentX += 1

    # Render scrollbar for data rows (before right border so it appears inside)
    if needsScrollbar:
      let relativeY = i
      if relativeY >= scrollbarPos and relativeY < scrollbarPos + scrollbarThumbSize:
        emit(scrollbarX, currentY, "█", style(BrightBlack))
      else:
        emit(scrollbarX, currentY, "│", style(BrightBlack))

    # Render right border
    if hasBorders:
      if scrollbarColumns > 0:
        currentX += 1
      emit(currentX, currentY, borderChars.vertical, widget.borderColor)

    currentY += 1

  # Render bottom border
  if widget.borderStyle != bkNone and currentY < area.y + area.height:
    var borderLine = borderChars.bottomLeft
    for i, width in columnWidths:
      if width > 0:
        borderLine.add(borderChars.horizontal.repeat(width))
        if hasVisibleColumnAfter(columnWidths, i):
          borderLine.add(borderChars.horizontal.repeat(widget.columnSpacing))
          borderLine.add(borderChars.bottomT)
    if scrollbarColumns > 0:
      borderLine.add(borderChars.horizontal)
    borderLine.add(borderChars.bottomRight)
    emit(area.x, currentY, borderLine, widget.borderColor)

method getMinSize*(widget: Table): Size =
  ## Get minimum size for table widget
  if widget.columns.len == 0:
    return size(0, 0)

  # Minimum width: at least 3 characters per column plus spacing and borders
  let minWidth =
    widget.columns.len * 3 + (widget.columns.len - 1) * widget.columnSpacing +
    (if widget.borderStyle != bkNone: widget.columns.len + 1
    else: 0) + (if widget.showScrollbar: 1 else: 0)

  # Minimum height: header + at least one row + borders
  let minHeight =
    (if widget.showHeader: 1 else: 0) + 1 +
    (if widget.borderStyle != bkNone: 2 + (if widget.showHeader: 1 else: 0)
    else: 0)

  size(minWidth, minHeight)

method getPreferredSize*(widget: Table, available: Size): Size =
  ## Get preferred size for table widget
  # Use all available space
  available

method canFocus*(widget: Table): bool =
  ## Tables can receive focus when they have selectable rows
  widget.isFocusable()

method setFocus*(widget: Table, focused: bool) =
  ## Set keyboard focus. Tracked via `keyboardFocused`, which gates key handling.
  ## Acquiring focus is refused when the table is not focusable (`canFocus`), so
  ## a table with no selectable rows never silently swallows navigation keys.
  ## Fires `onFocus`/`onBlur` on a real focus transition.
  if focused and not widget.isFocusable():
    return
  widget.updateKeyboardFocus(focused)

method isFocused*(widget: Table): bool =
  widget.keyboardFocused
