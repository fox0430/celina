## Tab widget for Celina CLI library
##
## This module provides a tabbed interface widget that allows switching between
## multiple content panels.

import std/[strutils, sequtils]

import base, text

import ../core/[geometry, buffer, colors]

type
  TabPosition* = enum
    ## Position of the tab bar
    Top
    Bottom

  TabStyle* = object ## Styling for tabs
    activeStyle*: Style
    inactiveStyle*: Style
    borderStyle*: Style
    dividerChar*: string

  Tab* = object ## Individual tab data
    title*: string
    content*: Widget

  Tabs* = ref object of Widget
    ## Tab widget that displays multiple tabs with switchable content
    tabs*: seq[Tab]
      ## Prefer `addTab`/`removeTab`: inserting or replacing tabs directly
      ## shifts the bar until the next render.
    activeIndex*: int
    position*: TabPosition
    tabStyle*: TabStyle
    showBorder*: bool
    keyboardFocused*: bool
      ## Keyboard focus. `setFocus`/`isFocused` are the authoritative focus API;
      ## Tab/Shift+Tab cycling is gated on this so the keys fall through to the
      ## caller's focus cycling when the widget is not focused.
    onFocus*: proc() ## Called when the tabs widget gains keyboard focus
    onBlur*: proc() ## Called when the tabs widget loses keyboard focus
    scrollStart: int ## First tab drawn on the bar by the last render
    scrollKeep: int ## Last tab the last render's layout was built to keep
    keepWidth: int ## Bar width `scrollKeep` is valid for; 0 when invalid
    barDrawn: bool ## Whether `scrollStart` comes from a render
    barWidth: int ## Width of the bar drawn by the last render
    drawnWidths: seq[int] ## Tab widths drawn by the last render
    drawnDivider: int ## Divider width drawn by the last render

# Default tab styles
proc defaultTabStyle*(): TabStyle =
  ## Create default tab styling
  TabStyle(
    activeStyle: style(White, Blue),
    inactiveStyle: style(BrightBlack),
    borderStyle: style(BrightBlack),
    dividerChar: "│",
  )

# Tab widget constructors
proc newTabs*(
    tabs: seq[Tab] = @[],
    activeIndex: int = 0,
    position: TabPosition = Top,
    tabStyle: TabStyle = defaultTabStyle(),
    showBorder: bool = true,
    onFocus: proc() = nil,
    onBlur: proc() = nil,
): Tabs =
  ## Create a new Tabs widget
  Tabs(
    tabs: tabs,
    activeIndex: max(0, min(activeIndex, tabs.len - 1)),
    position: position,
    tabStyle: tabStyle,
    showBorder: showBorder,
    keyboardFocused: false,
    onFocus: onFocus,
    onBlur: onBlur,
  )

proc tabs*(
    tabs: seq[Tab],
    activeIndex: int = 0,
    position: TabPosition = Top,
    tabStyle: TabStyle = defaultTabStyle(),
    showBorder: bool = true,
    onFocus: proc() = nil,
    onBlur: proc() = nil,
): Tabs =
  ## Convenience constructor for Tabs widget
  newTabs(tabs, activeIndex, position, tabStyle, showBorder, onFocus, onBlur)

proc tab*(title: string, content: Widget): Tab =
  ## Create a single tab
  Tab(title: title, content: content)

# Tab management methods
proc addTab*(widget: Tabs, title: string, content: Widget) =
  ## Add a new tab
  widget.tabs.add(Tab(title: title, content: content))

proc removeTab*(widget: Tabs, index: int) =
  ## Remove a tab at the given index
  if index >= 0 and index < widget.tabs.len:
    widget.tabs.delete(index)
    if index <= widget.scrollKeep:
      widget.scrollKeep -= 1
    if index < widget.scrollStart:
      widget.scrollStart -= 1
    else:
      widget.barDrawn = false
      if widget.scrollKeep < widget.scrollStart:
        widget.keepWidth = 0
    # Adjust active index if necessary
    if widget.tabs.len == 0:
      widget.activeIndex = 0
    elif index <= widget.activeIndex:
      # If we removed a tab before or at the active tab, adjust the index
      if widget.activeIndex > 0:
        widget.activeIndex -= 1
      # If we removed the last tab and active was pointing to it
      if widget.activeIndex >= widget.tabs.len:
        widget.activeIndex = widget.tabs.len - 1

proc setActiveTab*(widget: Tabs, index: int) =
  ## Set the active tab
  if index >= 0 and index < widget.tabs.len:
    widget.activeIndex = index

proc nextTab*(widget: Tabs) =
  ## Switch to the next tab (with wrapping)
  if widget.tabs.len > 0:
    widget.activeIndex = (widget.activeIndex + 1) mod widget.tabs.len

proc prevTab*(widget: Tabs) =
  ## Switch to the previous tab (with wrapping)
  if widget.tabs.len > 0:
    widget.activeIndex = (widget.activeIndex - 1 + widget.tabs.len) mod widget.tabs.len

# Helper functions for rendering
proc calculateTabWidths(
    titles: seq[string], availableWidth: int, dividerWidth: int
): seq[int] =
  ## Calculate the width for each tab
  if titles.len == 0 or availableWidth <= 0:
    return @[]

  let totalDividers = max(0, titles.len - 1) * dividerWidth
  let minTabWidth = 3 # Padding plus one column for the title
  var widths = newSeq[int](titles.len)

  # Handle extreme cases
  if availableWidth < totalDividers + titles.len:
    # Not enough space even for minimum widths
    for i in 0 ..< titles.len:
      widths[i] = 1
    return widths

  # Calculate natural widths (title + padding)
  var naturalWidths = newSeq[int](titles.len)
  var totalNaturalWidth = 0

  for i, title in titles:
    # Add padding, ensure minimum
    naturalWidths[i] = max(minTabWidth, title.displayWidth + 2)
    totalNaturalWidth += naturalWidths[i]

  totalNaturalWidth += totalDividers # Account for dividers

  if totalNaturalWidth <= availableWidth:
    # All tabs fit naturally
    widths = naturalWidths
  else:
    # Need to shrink tabs
    let availableForTabs = availableWidth - totalDividers
    let evenWidth = availableForTabs div titles.len

    if evenWidth >= minTabWidth:
      # Distribute evenly
      for i in 0 ..< titles.len:
        widths[i] = evenWidth
      # Distribute remainder
      let remainder = availableForTabs mod titles.len
      for i in 0 ..< remainder:
        widths[i] += 1
    else:
      # Not enough space, use minimum widths
      for i in 0 ..< titles.len:
        widths[i] = minTabWidth

  # Final bounds check
  for i in 0 ..< widths.len:
    widths[i] = max(1, widths[i])

  widths

proc fitsBar(widths: seq[int], availableWidth, dividerWidth: int): bool =
  var total = -dividerWidth
  for w in widths:
    total += w + dividerWidth
  total <= availableWidth

proc tabsFrom(
    titles: seq[string], start, active, availableWidth, dividerWidth: int
): seq[int] =
  ## Widths of the tabs from `start` on. Tabs after `active` keep their natural
  ## width and are added while they fit; the first one that does not gets the
  ## space left (cut at the edge when under 3 cols). The first tab never
  ## exceeds the bar.
  result = calculateTabWidths(titles[start .. active], availableWidth, dividerWidth)
  result[0] = min(result[0], availableWidth)
  var x = -dividerWidth
  for w in result:
    x += w + dividerWidth
  for i in active + 1 ..< titles.len:
    let left = availableWidth - x - dividerWidth
    if left <= 0:
      break
    let natural = max(3, titles[i].displayWidth + 2)
    result.add(
      if left >= 3:
        min(natural, left)
      else:
        natural
    )
    x += dividerWidth + result[^1]
    if natural > left:
      break

proc activeFits(
    widths: seq[int], start, active, availableWidth, dividerWidth: int
): bool =
  var x = 0
  for i in start ..< active:
    x += widths[i - start] + dividerWidth
  x + widths[active - start] <= availableWidth

proc calculateVisibleTabs(
    titles: seq[string],
    activeIndex, prevStart, prevKeep, availableWidth, dividerWidth: int,
): tuple[start, keep: int, widths: seq[int]] =
  ## Lay out the tab bar from `prevStart`, scrolling only as far as needed to
  ## keep the active tab's cells inside `availableWidth`. Its title may still
  ## be truncated. Selecting a tab cut at the right edge scrolls it in.
  ## While the start stays, the layout built for `prevKeep` is reused as long
  ## as the active tab is drawn whole in it, so selecting a tab already on the
  ## bar does not move the others.
  if titles.len == 0 or availableWidth <= 0:
    return (0, 0, @[])

  let active = clamp(activeIndex, 0, titles.len - 1)
  var first = clamp(prevStart, 0, active)

  # Show the leading tabs again once everything from them fits.
  for start in 0 ..< first:
    let widths = calculateTabWidths(titles[start .. ^1], availableWidth, dividerWidth)
    if widths.fitsBar(availableWidth, dividerWidth):
      first = start
      break

  if first == prevStart and prevKeep >= first and prevKeep < titles.len:
    let widths = tabsFrom(titles, first, prevKeep, availableWidth, dividerWidth)
    if active < first + widths.len and
        widths.activeFits(first, active, availableWidth, dividerWidth):
      return (first, prevKeep, widths)

  for start in first ..< active:
    let widths = tabsFrom(titles, start, active, availableWidth, dividerWidth)
    if widths.activeFits(start, active, availableWidth, dividerWidth):
      return (start, active, widths)

  (active, active, tabsFrom(titles, active, active, availableWidth, dividerWidth))

proc truncateTitle(title: string, width: int): string =
  ## Truncate a title to fit within the given width
  if title.displayWidth <= width:
    return title

  if width <= 0:
    return ""

  let cut = title.truncateToWidth(width - 1)
  if cut.len == 0:
    # No room for the ellipsis: show the first character alone when it fits
    let head = title.truncateToWidth(width)
    return if head.len > 0: head else: "…"

  cut & "…"

proc renderTabBar(widget: Tabs, area: Rect, buf: var Buffer): int =
  ## Render the tab bar and return the height used
  if widget == nil or widget.tabs.len == 0 or area.isEmpty or area.width <= 0 or
      area.height <= 0:
    return 0

  let titles = widget.tabs.mapIt(it.title)
  let dividerWidth = widget.tabStyle.dividerChar.displayWidth
  let prevKeep = if widget.keepWidth == area.width: widget.scrollKeep else: -1
  let (start, keep, widths) = calculateVisibleTabs(
    titles, widget.activeIndex, widget.scrollStart, prevKeep, area.width, dividerWidth
  )

  # Safety check for widths array
  if widths.len == 0 or start + widths.len > titles.len:
    return 0

  var x = area.x
  let y =
    if widget.position == Top:
      area.y
    else:
      area.y + area.height - 1

  # Bounds check for y coordinate
  if y < 0 or y >= buf.area.height:
    return 0

  widget.scrollStart = start
  widget.scrollKeep = keep
  widget.keepWidth = area.width
  widget.barWidth = area.width
  widget.drawnWidths = widths
  widget.drawnDivider = dividerWidth
  widget.barDrawn = true

  for offset, width in widths:
    if x >= area.x + area.width:
      break # No more space

    let i = start + offset
    let tab = widget.tabs[i]
    let tabWidth = max(1, width) # Ensure positive width
    let availablePadding = max(0, tabWidth - 2) # Available space for title after padding
    let truncated = truncateTitle(tab.title, availablePadding)
    let rawPadded =
      if tabWidth >= 3:
        " " & truncated & " ".repeat(max(0, tabWidth - truncated.displayWidth - 2)) & " "
      else:
        # Too narrow for padding: keep the leading cells of the title so the
        # tab (and in particular the active one) is still identifiable.
        truncateTitle(tab.title, tabWidth)
    # Fill any remaining width when a wide character was dropped during truncation
    let padded = rawPadded & " ".repeat(max(0, tabWidth - rawPadded.displayWidth))

    let style =
      if i == widget.activeIndex:
        # While the Tabs widget holds keyboard focus, underline the active tab so
        # focus is visible during focus cycling. Derived from the user's
        # `activeStyle` (rather than a separate, easily-unset style field) so it
        # never overrides their configured colors.
        if widget.keyboardFocused:
          widget.tabStyle.activeStyle.addModifier(Underline)
        else:
          widget.tabStyle.activeStyle
      else:
        widget.tabStyle.inactiveStyle

    # The last tab that starts inside the area is cut at its right edge.
    let finalString = padded.truncateToWidth(min(tabWidth, area.x + area.width - x))
    if x >= 0 and y >= 0 and x < buf.area.width and y < buf.area.height and
        finalString.len > 0:
      buf.setString(x, y, finalString, style, tabWidth = 0)

    x += tabWidth

    if offset < widths.len - 1 and dividerWidth > 0:
      let divider =
        widget.tabStyle.dividerChar.truncateToWidth(max(0, area.x + area.width - x))
      if divider.len > 0 and x >= 0 and x < buf.area.width:
        buf.setString(x, y, divider, widget.tabStyle.borderStyle, tabWidth = 0)
      x += dividerWidth

  return 1

proc renderBorder(widget: Tabs, area: Rect, tabBarY: int, buf: var Buffer) =
  ## Render the border around the content area
  if not widget.showBorder or area.isEmpty or area.width < 2 or area.height < 2:
    return

  let contentTop =
    if widget.position == Top:
      area.y + 1
    else:
      area.y
  let contentBottom =
    if widget.position == Top:
      area.y + area.height - 1
    else:
      area.y + area.height - 2

  # Bounds validation
  if contentTop < 0 or contentBottom >= buf.area.height or contentTop >= contentBottom:
    return
  if area.x < 0 or area.x + area.width > buf.area.width:
    return

  # Top border
  if widget.position == Bottom or contentTop != tabBarY:
    if contentTop >= 0 and contentTop < buf.area.height:
      for x in max(0, area.x) ..< min(buf.area.width, area.x + area.width):
        buf.setString(x, contentTop, "─", widget.tabStyle.borderStyle)

  # Bottom border
  if widget.position == Top or contentBottom != tabBarY:
    if contentBottom >= 0 and contentBottom < buf.area.height:
      for x in max(0, area.x) ..< min(buf.area.width, area.x + area.width):
        buf.setString(x, contentBottom, "─", widget.tabStyle.borderStyle)

  # Left border
  if area.x >= 0 and area.x < buf.area.width:
    for y in max(0, contentTop + 1) ..< min(buf.area.height, contentBottom):
      buf.setString(area.x, y, "│", widget.tabStyle.borderStyle)

  # Right border
  let rightX = area.x + area.width - 1
  if rightX >= 0 and rightX < buf.area.width:
    for y in max(0, contentTop + 1) ..< min(buf.area.height, contentBottom):
      buf.setString(rightX, y, "│", widget.tabStyle.borderStyle)

  # Corners with bounds checking
  if area.x >= 0 and area.x < buf.area.width and contentTop >= 0 and
      contentTop < buf.area.height:
    buf.setString(area.x, contentTop, "┌", widget.tabStyle.borderStyle)
  if rightX >= 0 and rightX < buf.area.width and contentTop >= 0 and
      contentTop < buf.area.height:
    buf.setString(rightX, contentTop, "┐", widget.tabStyle.borderStyle)
  if area.x >= 0 and area.x < buf.area.width and contentBottom >= 0 and
      contentBottom < buf.area.height:
    buf.setString(area.x, contentBottom, "└", widget.tabStyle.borderStyle)
  if rightX >= 0 and rightX < buf.area.width and contentBottom >= 0 and
      contentBottom < buf.area.height:
    buf.setString(rightX, contentBottom, "┘", widget.tabStyle.borderStyle)

  # Connect tab bar to border (for active tab)
  # Note: We keep the border intact for a cleaner look
  # The active tab is distinguished by its background color only

proc computeContentArea(widget: Tabs, area: Rect, tabBarHeight: int): Rect =
  ## Shared layout: shrink `area` by `tabBarHeight` on the bar side and,
  ## when `showBorder` is enabled and the remaining height has room, by
  ## one cell on each border edge.
  if area.isEmpty or widget.tabs.len == 0:
    return Rect(x: area.x, y: area.y, width: 0, height: 0)

  var content = area
  if widget.position == Top:
    content.y += tabBarHeight
    content.height = max(0, content.height - tabBarHeight)
  else:
    content.height = max(0, content.height - tabBarHeight)

  if widget.showBorder and content.height > 2:
    content.x += 1
    content.y += 1
    content.width = max(0, content.width - 2)
    content.height = max(0, content.height - 2)

  content

# Tab widget methods
method render*(widget: Tabs, area: Rect, buf: var Buffer) =
  ## Render the tabs widget
  if area.isEmpty or widget.tabs.len == 0:
    return

  # Render tab bar
  let tabBarHeight = renderTabBar(widget, area, buf)

  # Compute content area (pre-border) to decide if borders fit
  let preBorderContent =
    if widget.position == Top:
      Rect(
        x: area.x,
        y: area.y + tabBarHeight,
        width: area.width,
        height: max(0, area.height - tabBarHeight),
      )
    else:
      Rect(
        x: area.x,
        y: area.y,
        width: area.width,
        height: max(0, area.height - tabBarHeight),
      )

  # Render border if enabled
  if widget.showBorder and preBorderContent.height > 2:
    renderBorder(
      widget,
      area,
      if widget.position == Top:
        area.y
      else:
        area.y + area.height - 1,
      buf,
    )

  let contentArea = widget.computeContentArea(area, tabBarHeight)

  # Render active tab content
  if widget.activeIndex < widget.tabs.len and not contentArea.isEmpty:
    let activeTab = widget.tabs[widget.activeIndex]
    if activeTab.content != nil:
      activeTab.content.render(contentArea, buf)

method getMinSize*(widget: Tabs): Size =
  ## Get minimum size for tabs widget
  var minWidth = 10 # Minimum for tab bar
  var minHeight = 1 # Tab bar height

  if widget.showBorder:
    minHeight += 2 # Top and bottom borders
    minWidth = max(minWidth, 4) # Left and right borders

  # Consider content minimum sizes
  for tab in widget.tabs:
    if tab.content != nil:
      let contentMin = tab.content.getMinSize()
      minWidth = max(minWidth, contentMin.width + (if widget.showBorder: 2 else: 0))
      minHeight =
        max(minHeight, contentMin.height + 1 + (if widget.showBorder: 2 else: 0))

  size(minWidth, minHeight)

method getPreferredSize*(widget: Tabs, available: Size): Size =
  ## Get preferred size for tabs widget
  available # Use all available space by default

method canFocus*(widget: Tabs): bool =
  ## Tabs widget can receive focus for keyboard navigation
  true

method setFocus*(widget: Tabs, focused: bool) =
  ## Set keyboard focus. Tracked via `keyboardFocused`, which gates Tab cycling.
  ## Acquiring focus is refused when the widget is not focusable (`canFocus`).
  ## Fires `onFocus`/`onBlur` on a real focus transition.
  if focused and not widget.canFocus():
    return
  widget.updateKeyboardFocus(focused)

method isFocused*(widget: Tabs): bool =
  widget.keyboardFocused

func tabBarHeight*(widget: Tabs): int =
  ## Height of the tab bar row (1 when tabs exist, 0 otherwise).
  if widget.tabs.len > 0: 1 else: 0

proc contentArea*(widget: Tabs, area: Rect): Rect =
  ## Compute the rect where the active tab's content is rendered. Shares
  ## its layout logic with `render` via `computeContentArea`, so event
  ## dispatch and hit testing stay in sync with what's drawn.
  widget.computeContentArea(area, widget.tabBarHeight())

proc tabBarRect*(widget: Tabs, area: Rect): Rect =
  ## The 1-row strip where tab headings are drawn. Empty rect when there
  ## are no tabs or the area is empty.
  if area.isEmpty or widget.tabs.len == 0:
    return rect(area.x, area.y, 0, 0)
  let y =
    if widget.position == Top:
      area.y
    else:
      area.y + area.height - 1
  rect(area.x, y, area.width, 1)

proc tabIndexAt*(widget: Tabs, area: Rect, x, y: int): int =
  ## Hit-test the tab bar: return the tab index at `(x, y)`, or `-1` if
  ## the point is outside the bar, on a divider, on a tab scrolled out of the
  ## bar, or beyond the last tab. Uses the tabs drawn by the last render, so a
  ## click lands on what is on screen even if `activeIndex` changed since.
  let bar = widget.tabBarRect(area)
  if bar.width <= 0 or bar.height <= 0 or not bar.contains(x, y):
    return -1
  var start, dividerWidth: int
  var widths: seq[int]
  if widget.barDrawn and widget.barWidth == area.width:
    (start, widths, dividerWidth) =
      (widget.scrollStart, widget.drawnWidths, widget.drawnDivider)
  else:
    dividerWidth = widget.tabStyle.dividerChar.displayWidth
    (start, _, widths) = calculateVisibleTabs(
      widget.tabs.mapIt(it.title),
      widget.activeIndex,
      widget.scrollStart,
      if widget.keepWidth == area.width: widget.scrollKeep else: -1,
      area.width,
      dividerWidth,
    )
  var cur = area.x
  for offset, w in widths:
    let i = start + offset
    if x >= cur and x < cur + w:
      return (if i < widget.tabs.len: i else: -1)
    cur += w
    # Divider cells between tabs are not part of any tab.
    if offset < widths.len - 1:
      if x >= cur and x < cur + dividerWidth:
        return -1
      cur += dividerWidth
  -1

method handleEvent*(widget: Tabs, event: Event, area: Rect): EventResult =
  ## Tabs event dispatch:
  ##
  ## 1. Tab / Shift+Tab cycles the active tab (consumed).
  ## 2. Left-button press on the tab bar selects that tab (consumed).
  ## 3. Other events are forwarded to the active tab's `content` widget,
  ##    with the computed content area so child mouse hit-testing works.
  if widget.tabs.len == 0:
    return erContinue

  # Tab cycling only fires while the Tabs widget holds keyboard focus. When it
  # does not, the key is NOT consumed here; it is instead forwarded to the
  # active tab's content below, and only reaches the caller's focus cycling
  # (as erContinue) if that child does not consume it either.
  if event.kind == EventKind.Key and widget.keyboardFocused:
    let key = event.key
    case key.code
    of KeyCode.Tab:
      if Shift in key.modifiers:
        widget.prevTab()
      else:
        widget.nextTab()
      return erConsume
    of KeyCode.BackTab:
      widget.prevTab()
      return erConsume
    else:
      discard

  if event.kind == EventKind.Mouse:
    let m = event.mouse
    if m.kind == MouseEventKind.Press and m.button == MouseButton.Left:
      let idx = widget.tabIndexAt(area, m.x, m.y)
      if idx >= 0:
        widget.setActiveTab(idx)
        return erConsume

  if widget.activeIndex >= 0 and widget.activeIndex < widget.tabs.len:
    let active = widget.tabs[widget.activeIndex].content
    if active != nil:
      return active.handleEvent(event, widget.contentArea(area))

  erContinue

# Builder methods
proc withStyle*(widget: Tabs, tabStyle: TabStyle): Tabs =
  ## Create a copy with different styling
  result = copyWidget(widget)
  result.tabStyle = tabStyle
  result.barDrawn = false

proc withPosition*(widget: Tabs, position: TabPosition): Tabs =
  ## Create a copy with different tab position
  result = copyWidget(widget)
  result.position = position
  result.barDrawn = false

proc withBorder*(widget: Tabs, showBorder: bool): Tabs =
  ## Create a copy with border enabled/disabled
  result = copyWidget(widget)
  result.showBorder = showBorder
  result.barDrawn = false

# Convenience constructors
proc simpleTabs*(titles: seq[string], contents: seq[Widget]): Tabs =
  ## Create tabs from title and content sequences
  var tabs = newSeq[Tab]()
  for i in 0 ..< min(titles.len, contents.len):
    tabs.add(Tab(title: titles[i], content: contents[i]))
  newTabs(tabs)

proc textTabs*(items: seq[(string, string)]): Tabs =
  ## Create tabs with text content
  var tabs = newSeq[Tab]()
  for (title, content) in items:
    let textWidget = Text(content: content, style: defaultStyle())
    tabs.add(Tab(title: title, content: textWidget))
  newTabs(tabs)
