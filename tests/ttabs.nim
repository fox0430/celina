## Test suite for tabs widget

import std/[unittest, strformat, strutils]

import ../celina/widgets/[base, tabs, text]
import ../celina/core/[geometry, buffer, colors]

suite "Tabs Widget":
  test "Tab creation":
    let tab = tab("Test Tab", newText("Test Content"))
    check tab.title == "Test Tab"
    check tab.content != nil

  test "Tabs widget initialization":
    let tabs = @[
      tab("Tab 1", newText("Content 1")),
      tab("Tab 2", newText("Content 2")),
      tab("Tab 3", newText("Content 3")),
    ]

    let widget = newTabs(tabs, activeIndex = 1)
    check widget.tabs.len == 3
    check widget.activeIndex == 1
    check widget.position == Top
    check widget.showBorder == true

  test "Add and remove tabs":
    var widget = newTabs()
    check widget.tabs.len == 0

    widget.addTab("Tab 1", newText("Content 1"))
    widget.addTab("Tab 2", newText("Content 2"))
    check widget.tabs.len == 2

    widget.removeTab(0)
    check widget.tabs.len == 1
    check widget.tabs[0].title == "Tab 2"

  test "Tab navigation":
    let tabs = @[
      tab("Tab 1", newText("Content 1")),
      tab("Tab 2", newText("Content 2")),
      tab("Tab 3", newText("Content 3")),
    ]

    var widget = newTabs(tabs, activeIndex = 0)
    check widget.activeIndex == 0

    widget.nextTab()
    check widget.activeIndex == 1

    widget.nextTab()
    check widget.activeIndex == 2

    widget.nextTab() # Should wrap to 0
    check widget.activeIndex == 0

    widget.prevTab() # Should wrap to 2
    check widget.activeIndex == 2

    widget.setActiveTab(1)
    check widget.activeIndex == 1

  test "Tab widget rendering":
    let tabs = @[tab("Tab 1", newText("Content 1")), tab("Tab 2", newText("Content 2"))]

    let widget = newTabs(tabs, activeIndex = 0)
    var buf = newBuffer(40, 10)

    widget.render(rect(0, 0, 40, 10), buf)

    # Check that something was rendered
    var hasContent = false
    for y in 0 ..< 10:
      for x in 0 ..< 40:
        let cell = buf[x, y]
        if cell.symbol != " " and cell.symbol != "":
          hasContent = true
          break
      if hasContent:
        break

    check hasContent

  test "Tab styles":
    let customStyle = TabStyle(
      activeStyle: style(White, Blue),
      inactiveStyle: style(BrightBlack),
      borderStyle: style(Green),
      dividerChar: "|",
    )

    let widget = newTabs(@[], tabStyle = customStyle)
    check widget.tabStyle.dividerChar == "|"
    # Style is properly set - we can't directly compare ColorValue with Color enum

  test "Calculate tab widths":
    # This tests the internal width calculation logic
    let tabs = @[
      tab("Short", newText("")),
      tab("Very Long Tab Title That Should Be Truncated", newText("")),
      tab("Medium Tab", newText("")),
    ]

    let widget = newTabs(tabs)
    var buf = newBuffer(30, 5)

    # Render to trigger width calculations
    widget.render(rect(0, 0, 30, 5), buf)

    # Just check that rendering completes without error
    check true

  test "Tab position":
    let tabs = @[tab("Test", newText("Content"))]

    let topWidget = newTabs(tabs, position = Top)
    check topWidget.position == Top

    let bottomWidget = newTabs(tabs, position = Bottom)
    check bottomWidget.position == Bottom

  test "Border toggle":
    let tabs = @[tab("Test", newText("Content"))]

    let withBorder = newTabs(tabs, showBorder = true)
    check withBorder.showBorder == true

    let withoutBorder = newTabs(tabs, showBorder = false)
    check withoutBorder.showBorder == false

  test "Builder methods":
    let tabs = @[tab("Test", newText("Content"))]
    let widget = newTabs(tabs)

    let styledWidget = widget.withStyle(defaultTabStyle())
    check styledWidget.tabs.len == widget.tabs.len

    let bottomWidget = widget.withPosition(Bottom)
    check bottomWidget.position == Bottom

    let noBorderWidget = widget.withBorder(false)
    check noBorderWidget.showBorder == false

  test "Simple tabs constructor":
    let titles = @["Tab 1", "Tab 2", "Tab 3"]
    let contents: seq[Widget] = @[
      Widget(newText("Content 1")),
      Widget(newText("Content 2")),
      Widget(newText("Content 3")),
    ]

    let widget = simpleTabs(titles, contents)
    check widget.tabs.len == 3
    check widget.tabs[0].title == "Tab 1"
    check widget.tabs[1].title == "Tab 2"
    check widget.tabs[2].title == "Tab 3"

  test "Text tabs constructor":
    let items = @[("Tab 1", "This is content 1"), ("Tab 2", "This is content 2")]

    let widget = textTabs(items)
    check widget.tabs.len == 2
    check widget.tabs[0].title == "Tab 1"
    check widget.tabs[1].title == "Tab 2"

  test "Minimum size":
    let tabs = @[tab("Tab 1", newText("Content")), tab("Tab 2", newText("Content"))]

    let widget = newTabs(tabs)
    let minSize = widget.getMinSize()

    check minSize.width >= 10
    check minSize.height >= 3 # Tab bar + borders

  test "Can focus":
    let widget = newTabs(@[])
    check widget.canFocus() == true

  test "Empty tabs widget":
    let widget = newTabs(@[])
    var buf = newBuffer(20, 10)

    # Should not crash when rendering empty tabs
    widget.render(rect(0, 0, 20, 10), buf)
    check widget.tabs.len == 0

  test "Active index bounds":
    let tabs = @[tab("Tab 1", newText("Content 1")), tab("Tab 2", newText("Content 2"))]

    # Test with out of bounds index - should clamp to valid range
    let widget = newTabs(tabs, activeIndex = 10)
    check widget.activeIndex == 1 # Should be clamped to tabs.len - 1

    let widget2 = newTabs(tabs, activeIndex = -1)
    check widget2.activeIndex == 0 # Should be clamped to 0

  test "Remove tab edge cases":
    let tabs = @[
      tab("Tab 1", newText("Content 1")),
      tab("Tab 2", newText("Content 2")),
      tab("Tab 3", newText("Content 3")),
    ]

    # Test removing tab before active tab
    var widget = newTabs(tabs, activeIndex = 2)
    widget.removeTab(0) # Remove first tab
    check widget.activeIndex == 1 # Should decrement from 2 to 1
    check widget.tabs.len == 2
    check widget.tabs[0].title == "Tab 2"

    # Test removing active tab
    widget.removeTab(1) # Remove active tab
    check widget.activeIndex == 0 # Should adjust to valid index
    check widget.tabs.len == 1

    # Test removing last tab
    widget.removeTab(0)
    check widget.activeIndex == 0
    check widget.tabs.len == 0

  test "Extreme rendering conditions":
    let tabs = @[tab("VeryLongTabTitleThatWouldNormallyBeVeryLong", newText(""))]
    let widget = newTabs(tabs)

    # Test with very small buffer
    var smallBuf = newBuffer(5, 3)
    widget.render(rect(0, 0, 5, 3), smallBuf)
    check true # Should not crash

    # Test with single character width
    var tinyBuf = newBuffer(1, 1)
    widget.render(rect(0, 0, 1, 1), tinyBuf)
    check true # Should not crash

    # Test with zero width
    var zeroBuf = newBuffer(10, 10)
    widget.render(rect(0, 0, 0, 5), zeroBuf)
    check true # Should not crash

  test "Tab width calculation edge cases":
    # This tests extreme conditions in width calculations
    let manyTabs = @[
      tab("A", newText("")),
      tab("B", newText("")),
      tab("C", newText("")),
      tab("D", newText("")),
      tab("E", newText("")),
    ]

    let widget = newTabs(manyTabs)
    var buf = newBuffer(8, 5) # Very constrained width

    widget.render(rect(0, 0, 8, 5), buf)
    check true # Should handle gracefully without crashing

  test "Unicode and wide character handling":
    # Test with Japanese, Chinese, and emojis
    let unicodeTabs = @[
      tab("日本語", newText("Japanese content")),
      tab("中文", newText("Chinese content")),
      tab("🚀✨", newText("Emoji content")),
      tab("Mixed英語", newText("Mixed content")),
    ]

    let widget = newTabs(unicodeTabs)
    var buf = newBuffer(40, 10)

    # Should render without crashing
    widget.render(rect(0, 0, 40, 10), buf)

    # Check that wide characters are handled properly
    var foundWideChar = false
    for y in 0 ..< buf.area.height:
      for x in 0 ..< buf.area.width:
        let cell = buf[x, y]
        if cell.symbol.len > 1:
          foundWideChar = true
          break
    check foundWideChar # Should find multi-byte characters

  test "Content area calculation and rendering":
    let testContent = newText("This is test content")
    let tabs = @[tab("Test", testContent)]

    # Test with border
    let widgetWithBorder = newTabs(tabs, showBorder = true)
    var buf = newBuffer(20, 8)
    widgetWithBorder.render(rect(0, 0, 20, 8), buf)

    # Check that content is rendered in correct area
    var contentFound = false
    # Content should be inside borders (x: 1..18, y: 2..6)
    for y in 2 ..< 7:
      for x in 1 ..< 19:
        let cell = buf[x, y]
        if cell.symbol != " " and cell.symbol != "":
          contentFound = true
          break
    check contentFound

    # Test without border
    let widgetNoBorder = newTabs(tabs, showBorder = false)
    buf = newBuffer(20, 8)
    widgetNoBorder.render(rect(0, 0, 20, 8), buf)
    check true # Should render successfully

  test "Tab bar visual verification":
    let tabs = @[
      tab("Active", newText("Active content")),
      tab("Inactive", newText("Inactive content")),
    ]

    let widget = newTabs(tabs, activeIndex = 0)
    var buf = newBuffer(30, 5)
    widget.render(rect(0, 0, 30, 5), buf)

    # Check tab bar is on first row
    var tabBarContent = ""
    for x in 0 ..< buf.area.width:
      let cell = buf[x, 0]
      tabBarContent.add(cell.symbol)

    # Should contain both tab titles
    check tabBarContent.contains("Active")
    check tabBarContent.contains("Inactive")

    # Test bottom position
    let bottomWidget = newTabs(tabs, position = Bottom)
    buf = newBuffer(30, 5)
    bottomWidget.render(rect(0, 0, 30, 5), buf)

    # Check tab bar is on last row
    tabBarContent = ""
    for x in 0 ..< buf.area.width:
      let cell = buf[x, buf.area.height - 1]
      tabBarContent.add(cell.symbol)

    check tabBarContent.contains("Active") or tabBarContent.contains("Inactive")

  test "Invalid operations handling":
    var widget = newTabs(@[tab("Test", newText("Content"))])

    # Test removing invalid indices
    widget.removeTab(-1) # Should not crash
    check widget.tabs.len == 1

    widget.removeTab(10) # Should not crash
    check widget.tabs.len == 1

    # Test setting invalid active tab
    widget.setActiveTab(-1) # Should not change active index
    check widget.activeIndex == 0

    widget.setActiveTab(10) # Should not change active index
    check widget.activeIndex == 0

    # Test navigation on empty tabs
    var emptyWidget = newTabs(@[])
    emptyWidget.nextTab() # Should not crash
    emptyWidget.prevTab() # Should not crash
    check emptyWidget.activeIndex == 0

  test "Nil content handling":
    # Test tab with nil content
    let tab1 = Tab(title: "Valid", content: newText("Content"))
    let tab2 = Tab(title: "Nil Content", content: nil)

    let widget = newTabs(@[tab1, tab2])
    var buf = newBuffer(20, 8)

    # Should render without crashing even with nil content
    widget.render(rect(0, 0, 20, 8), buf)
    check widget.tabs.len == 2

    # Test switching to tab with nil content
    widget.setActiveTab(1)
    widget.render(rect(0, 0, 20, 8), buf)
    check widget.activeIndex == 1

  test "Stress test with many tabs":
    # Create many tabs to test performance
    var manyTabs: seq[Tab] = @[]
    for i in 1 .. 20:
      manyTabs.add(tab(&"Tab{i}", newText(&"Content {i}")))

    let widget = newTabs(manyTabs)
    var buf = newBuffer(100, 20)

    # Should handle many tabs without issues
    widget.render(rect(0, 0, 100, 20), buf)
    check widget.tabs.len == 20

    # Test navigation through all tabs
    for i in 0 ..< 20:
      widget.setActiveTab(i)
      check widget.activeIndex == i

  test "Border rendering accuracy":
    let tabs = @[tab("Test", newText("Content"))]
    let widget = newTabs(tabs, showBorder = true)
    var buf = newBuffer(20, 8)

    widget.render(rect(0, 0, 20, 8), buf)

    # Check corners are rendered
    check buf[0, 1].symbol == "┌" # Top-left
    check buf[19, 1].symbol == "┐" # Top-right
    check buf[0, 7].symbol == "└" # Bottom-left
    check buf[19, 7].symbol == "┘" # Bottom-right

    # Check borders are rendered
    check buf[0, 2].symbol == "│" # Left border
    check buf[19, 2].symbol == "│" # Right border
    check buf[1, 1].symbol == "─" # Top border
    check buf[1, 7].symbol == "─" # Bottom border

  test "Wide-character tab title fits its display width":
    # "日本語" = 6 cols. Natural width = 6 + 2 padding = 8.
    let tabs = @[tab("日本語", newText("c"))]
    let widget = newTabs(tabs, showBorder = false)
    var buf = newBuffer(20, 1)
    widget.render(rect(0, 0, 20, 1), buf)
    # Layout: " " + "日本語" + " " => starts at x=1
    check buf[0, 0].symbol == " "
    check buf[1, 0].symbol == "日"
    check buf[3, 0].symbol == "本"
    check buf[5, 0].symbol == "語"
    check buf[7, 0].symbol == " "

  test "setFocus/isFocused round-trip":
    let widget =
      newTabs(@[tab("Tab 1", newText("Content 1")), tab("Tab 2", newText("Content 2"))])
    check not widget.isFocused()
    check not widget.keyboardFocused

    widget.setFocus(true)
    check widget.isFocused()
    check widget.keyboardFocused

    widget.setFocus(false)
    check not widget.isFocused()
    check not widget.keyboardFocused

  test "Tab key is not consumed when not focused":
    let widget = newTabs(
      @[
        tab("Tab 1", newText("Content 1")),
        tab("Tab 2", newText("Content 2")),
        tab("Tab 3", newText("Content 3")),
      ]
    )
    let area = rect(0, 0, 40, 10)
    check widget.activeIndex == 0

    # Unfocused: Tab falls through (content forwarding) without cycling tabs.
    let tabEvent =
      Event(kind: Key, key: KeyEvent(code: KeyCode.Tab, char: "", modifiers: {}))
    check widget.handleEvent(tabEvent, area) == erContinue
    check widget.activeIndex == 0

    # BackTab is likewise ignored while unfocused.
    let backTabEvent =
      Event(kind: Key, key: KeyEvent(code: KeyCode.BackTab, char: "", modifiers: {}))
    check widget.handleEvent(backTabEvent, area) == erContinue
    check widget.activeIndex == 0

  test "Tab cycles tabs when focused":
    let widget = newTabs(
      @[
        tab("Tab 1", newText("Content 1")),
        tab("Tab 2", newText("Content 2")),
        tab("Tab 3", newText("Content 3")),
      ]
    )
    widget.setFocus(true)
    let area = rect(0, 0, 40, 10)
    check widget.activeIndex == 0

    let tabEvent =
      Event(kind: Key, key: KeyEvent(code: KeyCode.Tab, char: "", modifiers: {}))
    check widget.handleEvent(tabEvent, area) == erConsume
    check widget.activeIndex == 1

    check widget.handleEvent(tabEvent, area) == erConsume
    check widget.activeIndex == 2

    # Shift+Tab cycles backwards.
    let shiftTabEvent =
      Event(kind: Key, key: KeyEvent(code: KeyCode.Tab, char: "", modifiers: {Shift}))
    check widget.handleEvent(shiftTabEvent, area) == erConsume
    check widget.activeIndex == 1

  test "Mouse tab selection works regardless of focus":
    let widget = newTabs(
      @[
        tab("Tab 1", newText("Content 1")),
        tab("Tab 2", newText("Content 2")),
        tab("Tab 3", newText("Content 3")),
      ]
    )
    let area = rect(0, 0, 40, 10)
    check widget.activeIndex == 0

    # Click the second tab while unfocused: selection still works.
    let bar = widget.tabBarRect(area)
    # Find an x that hits tab index 1.
    var targetX = -1
    for x in area.x ..< area.x + area.width:
      if widget.tabIndexAt(area, x, bar.y) == 1:
        targetX = x
        break
    check targetX >= 0
    let clickEvent = Event(
      kind: Mouse,
      mouse: MouseEvent(kind: Press, button: Left, x: targetX, y: bar.y, modifiers: {}),
    )
    check widget.handleEvent(clickEvent, area) == erConsume
    check widget.activeIndex == 1

  test "setFocus fires onFocus/onBlur on transition":
    var focusCount = 0
    var blurCount = 0
    let widget =
      newTabs(@[tab("Tab 1", newText("Content 1")), tab("Tab 2", newText("Content 2"))])
    widget.onFocus = proc() =
      focusCount.inc()
    widget.onBlur = proc() =
      blurCount.inc()

    widget.setFocus(true)
    check focusCount == 1
    check blurCount == 0

    # Re-focusing an already-focused widget does not re-fire onFocus.
    widget.setFocus(true)
    check focusCount == 1

    widget.setFocus(false)
    check focusCount == 1
    check blurCount == 1

    # Re-blurring does not re-fire onBlur.
    widget.setFocus(false)
    check blurCount == 1

  test "newTabs wires onFocus/onBlur callbacks":
    # Constructor parity with List/Table: focus callbacks can be passed at
    # construction, not only assigned afterwards.
    var focusCount = 0
    var blurCount = 0
    let widget = newTabs(
      @[tab("Tab 1", newText("Content 1")), tab("Tab 2", newText("Content 2"))],
      onFocus = proc() =
        focusCount.inc(),
      onBlur = proc() =
        blurCount.inc(),
    )
    check widget.onFocus != nil
    check widget.onBlur != nil

    widget.setFocus(true)
    check focusCount == 1
    widget.setFocus(false)
    check blurCount == 1

  test "active tab is underlined only while the widget holds keyboard focus":
    let widget =
      newTabs(@[tab("Tab 1", newText("Content 1")), tab("Tab 2", newText("Content 2"))])

    proc topRowHasUnderline(w: Tabs): bool =
      var buf = newBuffer(40, 10)
      w.render(rect(0, 0, 40, 10), buf)
      for x in 0 ..< 40:
        if Underline in buf[x, 0].style.modifiers:
          return true
      false

    # Unfocused: the active tab carries no focus underline.
    check not widget.topRowHasUnderline()

    # Focused: the active tab picks up the underline focus cue.
    widget.setFocus(true)
    check widget.topRowHasUnderline()

    # Blurring removes it again.
    widget.setFocus(false)
    check not widget.topRowHasUnderline()

  test "Tab in a title draws as one cell":
    var buf = newBuffer(12, 1)
    buf.fill(buf.area, cell("#"))
    newTabs(@[tab("a\tb", newText(""))]).render(rect(0, 0, 7, 1), buf)
    check buf[1, 0].symbol == "a"
    check buf[2, 0].symbol == " "
    check buf[3, 0].symbol == "b"
    for x in 7 ..< 12:
      check buf[x, 0].symbol == "#"

  test "Tab bar stays inside the area when the tabs do not fit":
    proc fiveTabs(): Tabs =
      newTabs(
        @[
          tab("Alpha", newText("")),
          tab("Beta", newText("")),
          tab("Gamma", newText("")),
          tab("Delta", newText("")),
          tab("Eps", newText("")),
        ]
      )

    # Beta starts at col 8 of 10 and is cut at the edge.
    var buf = newBuffer(16, 1)
    buf.fill(buf.area, cell("#"))
    fiveTabs().render(rect(0, 0, 10, 1), buf)
    check buf[8, 0].symbol == " "
    check buf[9, 0].symbol == "B"
    for x in 10 ..< 16:
      check buf[x, 0].symbol == "#"

    # Area not at the left edge: Beta starts at col 11 of 3..11.
    buf.fill(buf.area, cell("#"))
    fiveTabs().render(rect(3, 0, 9, 1), buf)
    check buf[11, 0].symbol == " "
    for x in 12 ..< 16:
      check buf[x, 0].symbol == "#"

    # Bottom bar
    var tall = newBuffer(16, 3)
    tall.fill(tall.area, cell("#"))
    fiveTabs().withPosition(Bottom).render(rect(0, 0, 10, 3), tall)
    check tall[9, 2].symbol == "B"
    for x in 10 ..< 16:
      check tall[x, 2].symbol == "#"

  test "Tab layout uses the display width of the divider":
    var style = defaultTabStyle()
    style.dividerChar = "｜"
    let wide = newTabs(
      @[
        tab("Alpha", newText("")),
        tab("Beta", newText("")),
        tab("Gamma", newText("")),
        tab("Delta", newText("")),
      ],
      activeIndex = 3,
      tabStyle = style,
    )
    var buf = newBuffer(16, 1)
    buf.fill(buf.area, cell("#"))
    wide.render(rect(0, 0, 8, 1), buf)
    check buf[3, 0].symbol == "｜"
    check buf[6, 0].symbol == "D"
    for x in 8 ..< 16:
      check buf[x, 0].symbol == "#"

    # One col left after Alpha: no divider without a tab after it.
    buf.fill(buf.area, cell("#"))
    wide.setActiveTab(0)
    wide.render(rect(0, 0, 8, 1), buf)
    for x in 7 ..< 16:
      check buf[x, 0].symbol == "#"

    let two = newTabs(@[tab("A", newText("")), tab("B", newText(""))], tabStyle = style)
    let area = rect(0, 0, 20, 1)
    check two.tabIndexAt(area, 2, 0) == 0
    check two.tabIndexAt(area, 3, 0) == -1
    check two.tabIndexAt(area, 4, 0) == -1
    check two.tabIndexAt(area, 5, 0) == 1

    style.dividerChar = ""
    let packed = newTabs(
      @[tab("A", newText("")), tab("B", newText("")), tab("C", newText(""))],
      tabStyle = style,
    )
    let area2 = rect(0, 0, 12, 1)
    var buf2 = newBuffer(12, 1)
    packed.render(area2, buf2)
    check buf2[4, 0].symbol == "B"
    check buf2[7, 0].symbol == "C"
    for x in 0 ..< 9:
      check packed.tabIndexAt(area2, x, 0) == x div 3
    check packed.tabIndexAt(area2, 9, 0) == -1

    style.dividerChar = "\t"
    let tabbed =
      newTabs(@[tab("Alpha", newText("")), tab("Beta", newText(""))], tabStyle = style)
    var buf3 = newBuffer(16, 1)
    buf3.fill(buf3.area, cell("#"))
    tabbed.render(rect(0, 0, 10, 1), buf3)
    check buf3[7, 0].symbol == " "
    check buf3[9, 0].symbol == "B"
    for x in 10 ..< 16:
      check buf3[x, 0].symbol == "#"

  test "Shrunk tab titles keep their first characters":
    let tabs = newTabs(
      @[
        tab("Alpha", newText("")),
        tab("Beta", newText("")),
        tab("日本語", newText("")),
        tab("Delta", newText("")),
        tab("Eps", newText("")),
      ],
      activeIndex = 4,
    )
    proc row(buf: Buffer, w: int): string =
      for x in 0 ..< w:
        result.add buf[x, 0].symbol

    # 4 cols per tab: a 2-col title
    var buf = newBuffer(24, 1)
    tabs.render(rect(0, 0, 24, 1), buf)
    check row(buf, 24) == " A… │ B… │ 日 │ D… │ E… "

    # 3 cols per tab: a 1-col title
    buf = newBuffer(19, 1)
    tabs.render(rect(0, 0, 19, 1), buf)
    check row(buf, 19) == " A │ B │ … │ D │ E "

  test "Active tab stays on the bar when the tabs overflow":
    proc fiveTabs(activeIndex: int): Tabs =
      newTabs(
        @[
          tab("Alpha", newText("")),
          tab("Beta", newText("")),
          tab("Gamma", newText("")),
          tab("Delta", newText("")),
          tab("Eps", newText("")),
        ],
        activeIndex = activeIndex,
      )

    proc row(buf: Buffer, w: int): string =
      for x in 0 ..< w:
        result.add buf[x, 0].symbol

    # The active tab is last: the bar drops the tabs that do not fit.
    var buf = newBuffer(16, 1)
    buf.fill(buf.area, cell("#"))
    let last = fiveTabs(4)
    last.render(rect(0, 0, 10, 1), buf)
    check row(buf, 10) == " De… │ E… "
    for x in 10 ..< 16:
      check buf[x, 0].symbol == "#"

    # Hit testing follows the scrolled layout: tabs scrolled out are unreachable.
    for x in 0 .. 4:
      check last.tabIndexAt(rect(0, 0, 10, 1), x, 0) == 3
    check last.tabIndexAt(rect(0, 0, 10, 1), 5, 0) == -1
    for x in 6 .. 9:
      check last.tabIndexAt(rect(0, 0, 10, 1), x, 0) == 4

    # A middle active tab keeps the preceding tabs that still fit.
    buf.fill(buf.area, cell("#"))
    let middle = fiveTabs(2)
    middle.render(rect(0, 0, 10, 1), buf)
    check row(buf, 10) == " Be… │ G… "
    check middle.tabIndexAt(rect(0, 0, 10, 1), 0, 0) == 1
    for x in 0 ..< 10:
      check middle.tabIndexAt(rect(0, 0, 10, 1), x, 0) != 0
    for x in 10 ..< 16:
      check buf[x, 0].symbol == "#"

    # The scroll keeps working with an offset area and a bottom bar.
    var tall = newBuffer(20, 3)
    tall.fill(tall.area, cell("#"))
    let bottom = fiveTabs(4).withPosition(Bottom)
    bottom.render(rect(2, 0, 10, 3), tall)
    check tall[2, 2].symbol == " "
    check tall[3, 2].symbol == "D"
    check tall[12, 2].symbol == "#"
    let bottomArea = rect(2, 0, 10, 3)
    check bottom.tabIndexAt(bottomArea, 3, 2) == 3
    check bottom.tabIndexAt(bottomArea, 11, 2) == 4

  test "The bar keeps its scroll position while the active tab is on it":
    let widget = newTabs(
      @[
        tab("Alpha", newText("")),
        tab("Beta", newText("")),
        tab("Gamma", newText("")),
        tab("Delta", newText("")),
        tab("Eps", newText("")),
      ],
      activeIndex = 4,
    )
    let area = rect(0, 0, 12, 1)

    proc draw(widget: Tabs, width = 12): string =
      var buf = newBuffer(width, 1)
      widget.render(rect(0, 0, width, 1), buf)
      for x in 0 ..< width:
        result.add buf[x, 0].symbol

    check widget.draw() == " G… │ D │ E "

    # Clicking a visible tab does not move the bar.
    discard widget.handleEvent(
      Event(kind: Mouse, mouse: MouseEvent(kind: Press, button: Left, x: 0, y: 0)), area
    )
    check widget.activeIndex == 2
    check widget.draw() == " G… │ D │ E "
    check widget.tabIndexAt(area, 0, 0) == 2

    # Hit testing uses the drawn bar until the next render.
    widget.activeIndex = 0
    check widget.tabIndexAt(area, 6, 0) == 3
    check widget.draw() == " Alpha │ B… "
    check widget.tabIndexAt(area, 8, 0) == 1

    # Leading tabs come back once the whole bar fits.
    widget.activeIndex = 4
    check widget.draw() == " G… │ D │ E "
    check widget.draw(40).startsWith(" Alpha │ Beta │")

  test "The bar follows width changes and removed tabs":
    proc fiveTabs(): Tabs =
      newTabs(
        @[
          tab("Alpha", newText("")),
          tab("Beta", newText("")),
          tab("Gamma", newText("")),
          tab("Delta", newText("")),
          tab("Eps", newText("")),
        ],
        activeIndex = 4,
      )

    proc draw(widget: Tabs, width = 12): string =
      var buf = newBuffer(width, 1)
      widget.render(rect(0, 0, width, 1), buf)
      for x in 0 ..< width:
        result.add buf[x, 0].symbol

    # Widening shows the leading tabs again even when titles stay shrunk.
    let wide = fiveTabs()
    check wide.draw() == " G… │ D │ E "
    check wide.draw(20) == fiveTabs().draw(20)
    check wide.draw(20) == " A… │ B │ G │ D │ E "

    # Removing a tab before the bar keeps the drawn tabs in place.
    let removed = fiveTabs()
    check removed.draw() == " G… │ D │ E "
    removed.removeTab(0)
    check removed.tabIndexAt(rect(0, 0, 12, 1), 0, 0) == 1
    check removed.draw() == " G… │ D │ E "

  test "Clicking a tab cut at the right edge scrolls it in":
    var tabList: seq[Tab]
    for c in "ABCDEFGH":
      tabList.add tab($c, newText(""))
    let widget = newTabs(tabList)
    let area = rect(0, 0, 21, 1)

    proc draw(widget: Tabs): string =
      var buf = newBuffer(21, 1)
      widget.render(area, buf)
      for x in 0 ..< 21:
        result.add buf[x, 0].symbol

    check widget.draw() == " A │ B │ C │ D │ E │ "
    discard widget.handleEvent(
      Event(kind: Mouse, mouse: MouseEvent(kind: Press, button: Left, x: 20, y: 0)),
      area,
    )
    check widget.activeIndex == 5
    check widget.draw() == " B │ C │ D │ E │ F │ "

  test "Hit testing after a resize ignores the old bar":
    let widget = newTabs(
      @[
        tab("Alpha", newText("")),
        tab("Beta", newText("")),
        tab("Gamma", newText("")),
        tab("Delta", newText("")),
        tab("Eps", newText("")),
      ],
      activeIndex = 4,
    )
    var buf = newBuffer(12, 1)
    widget.render(rect(0, 0, 12, 1), buf)
    check widget.tabIndexAt(rect(0, 0, 12, 1), 0, 0) == 2
    check widget.tabIndexAt(rect(0, 0, 40, 1), 0, 0) == 0

  test "A bar outside the buffer is not used for hit testing":
    let widget = newTabs(
        @[
          tab("Alpha", newText("")),
          tab("Beta", newText("")),
          tab("Gamma", newText("")),
          tab("Delta", newText("")),
          tab("Eps", newText("")),
        ],
        activeIndex = 4,
      )
      .withPosition(Bottom)
    var buf = newBuffer(12, 1)
    widget.render(rect(0, 0, 12, 3), buf)
    widget.activeIndex = 0
    check widget.tabIndexAt(rect(0, 0, 12, 3), 1, 2) == 0

  test "Hit testing uses the drawn widths until the next render":
    let widget = newTabs(
      @[
        tab("Alpha", newText("")),
        tab("Beta", newText("")),
        tab("Gamma", newText("")),
        tab("Delta", newText("")),
        tab("Eps", newText("")),
      ],
      activeIndex = 4,
    )
    let area = rect(0, 0, 12, 1)
    var buf = newBuffer(12, 1)
    widget.render(area, buf)
    widget.addTab("Zeta", newText(""))
    widget.tabs[2].title = "G"
    check widget.tabIndexAt(area, 3, 0) == 2
    check widget.tabIndexAt(area, 4, 0) == -1
    check widget.tabIndexAt(area, 8, 0) == -1
    check widget.tabIndexAt(area, 9, 0) == 4

  test "Builder copies do not reuse the drawn bar":
    let widget = newTabs(
      @[
        tab("Alpha", newText("")),
        tab("Beta", newText("")),
        tab("Gamma", newText("")),
        tab("Delta", newText("")),
        tab("Eps", newText("")),
      ],
      activeIndex = 4,
    )
    let area = rect(0, 0, 12, 1)
    var buf = newBuffer(12, 1)
    widget.render(area, buf)
    var style = defaultTabStyle()
    style.dividerChar = "||"
    let copy = widget.withStyle(style)

    proc hits(t: Tabs): seq[int] =
      for x in 0 ..< 12:
        result.add t.tabIndexAt(area, x, 0)

    let before = copy.hits()
    copy.render(area, buf)
    check before == copy.hits()

  test "Active tab is drawn at every width":
    proc fiveTabs(activeIndex: int): Tabs =
      newTabs(
        @[
          tab("Alpha", newText("")),
          tab("Beta", newText("")),
          tab("Gamma", newText("")),
          tab("Delta", newText("")),
          tab("Eps", newText("")),
        ],
        activeIndex = activeIndex,
      )

    for active in 0 .. 4:
      for width in 1 .. 20:
        let widget = fiveTabs(active)
        let area = rect(0, 0, width, 1)
        var buf = newBuffer(width + 4, 1)
        buf.fill(buf.area, cell("#"))
        widget.render(area, buf)

        var activeDrawn = false
        for x in 0 ..< width:
          if widget.tabIndexAt(area, x, 0) == active and buf[x, 0].symbol != " ":
            activeDrawn = true
        check activeDrawn
        for x in width ..< width + 4:
          check buf[x, 0].symbol == "#"

  test "Active tab narrower than its minimum width drops the padding":
    let widget =
      newTabs(@[tab("Alpha", newText("")), tab("Eps", newText(""))], activeIndex = 1)
    for (width, expected) in [(1, "E"), (2, "E…")]:
      var buf = newBuffer(width, 1)
      widget.render(rect(0, 0, width, 1), buf)
      var rendered = ""
      for x in 0 ..< width:
        rendered.add buf[x, 0].symbol
      check rendered == expected

  test "Tabs after the active one do not shrink it":
    var tabList: seq[Tab]
    for i in 0 .. 11:
      tabList.add tab("Tab" & $i, newText(""))
    let widget = newTabs(tabList)
    let area = rect(0, 0, 20, 1)

    proc draw(widget: Tabs): string =
      var buf = newBuffer(20, 1)
      widget.render(area, buf)
      for x in 0 ..< 20:
        result.add buf[x, 0].symbol

    check widget.draw() == " Tab0 │ Tab1 │ Tab2 "
    check widget.tabIndexAt(area, 19, 0) == 2

    # Selecting a tab on the bar keeps the bar.
    widget.setActiveTab(2)
    check widget.draw() == " Tab0 │ Tab1 │ Tab2 "

    # Selecting a narrowed tab on the bar keeps the bar too.
    let abg = newTabs(
      @[tab("Alpha", newText("")), tab("Beta", newText("")), tab("Gamma", newText(""))]
    )
    proc draw12(widget: Tabs): string =
      var buf = newBuffer(12, 1)
      widget.render(rect(0, 0, 12, 1), buf)
      for x in 0 ..< 12:
        result.add buf[x, 0].symbol

    check abg.draw12() == " Alpha │ B… "
    abg.setActiveTab(1)
    check abg.draw12() == " Alpha │ B… "

    # Removing a tab that is not on the bar keeps the bar.
    var names: seq[Tab]
    for t in ["Alphabet", "Bravo12", "Charlie", "Delta", "Echo", "Foxtrot"]:
      names.add tab(t, newText(""))
    let removed = newTabs(names, activeIndex = 3)
    check removed.draw() == " Al… │ B… │ C… │ D… "
    removed.setActiveTab(1)
    removed.removeTab(5)
    check removed.tabIndexAt(rect(0, 0, 20, 1), 7, 0) == 1
    check removed.withBorder(false).tabIndexAt(rect(0, 0, 20, 1), 7, 0) == 1
    check removed.draw() == " Al… │ B… │ C… │ D… "

    # A tab with no column left is not drawn, nor the divider before it.
    let three = newTabs(
      @[tab("Alpha", newText("")), tab("Beta", newText("")), tab("Gamma", newText(""))]
    )
    var buf = newBuffer(12, 1)
    buf.fill(buf.area, cell("#"))
    three.render(rect(0, 0, 8, 1), buf)
    var rendered = ""
    for x in 0 ..< 7:
      rendered.add buf[x, 0].symbol
    check rendered == " Alpha "
    for x in 7 ..< 12:
      check buf[x, 0].symbol == "#"

    # A bar narrower than the minimum tab shows the active tab alone.
    buf.fill(buf.area, cell("#"))
    three.render(rect(0, 0, 2, 1), buf)
    check buf[0, 0].symbol == "A"
    check buf[1, 0].symbol == "…"
