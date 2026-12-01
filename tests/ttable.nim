## Unit tests for table widget

import std/[unittest, sequtils, options, strformat, strutils, unicode]

import ../celina/core/[geometry, colors, buffer, events]
import ../celina/widgets/table {.all.}

suite "Table Widget Tests":
  test "Table creation and initialization":
    # Test basic table creation
    let columns = @["Name", "Age", "City"]
    let tableWidget = table(columns)

    check:
      tableWidget.columns.len == 3
      tableWidget.rows.len == 0
      tableWidget.selectionMode == Single
      tableWidget.highlightedIndex == -1
      tableWidget.selectedIndices.len == 0
      tableWidget.scrollOffset == 0
      tableWidget.showHeader == true
      tableWidget.borderStyle == bkSimple

  test "Column creation":
    # Test Column creation
    let col1 = column("Simple")
    let col2 = column("Fixed Width", 20)
    let col3 = column("Centered", AlignCenter)
    let col4 = newColumn("Styled", some(15), AlignRight, some(style(color(Red))))

    check:
      col1.title == "Simple"
      col1.width.isNone
      col1.alignment == AlignLeft
      col1.style.isNone

      col2.title == "Fixed Width"
      col2.width.isSome
      col2.width.get() == 20

      col3.alignment == AlignCenter

      col4.title == "Styled"
      col4.width.get() == 15
      col4.alignment == AlignRight
      col4.style.isSome

  test "Row creation":
    # Test TableRow creation
    let row1 = tableRow(@["John", "30", "NYC"])
    let row2 = tableRow(@["Jane", "25", "LA"], style(color(Blue)))
    let row3 = newTableRow(@["Bob", "35", "SF"], some(style(color(Green))), false)

    check:
      row1.cells.len == 3
      row1.cells[0] == "John"
      row1.style.isNone
      row1.selectable == true

      row2.style.isSome
      row2.selectable == true

      row3.selectable == false

  test "Table with data creation":
    # Test table creation with columns and rows
    let columns = @["Name", "Age"]
    let rows = @[@["Alice", "28"], @["Bob", "32"], @["Charlie", "24"]]
    let tableWidget = table(columns, rows)

    check:
      tableWidget.columns.len == 2
      tableWidget.rows.len == 3
      tableWidget.highlightedIndex == 0
      tableWidget.rows[0].cells[0] == "Alice"
      tableWidget.rows[2].cells[1] == "24"

  test "Empty table handling":
    # Test empty table behavior
    let emptyTable = newTable()

    check:
      emptyTable.columns.len == 0
      emptyTable.rows.len == 0
      emptyTable.highlightedIndex == -1
      emptyTable.selectedIndices.len == 0

  test "Column management":
    # Test adding and removing columns
    var tableWidget = table(@["Col1", "Col2"])

    check tableWidget.columns.len == 2

    tableWidget.addColumn("Col3")
    check:
      tableWidget.columns.len == 3
      tableWidget.columns[2].title == "Col3"

    tableWidget.removeColumn(1)
    check:
      tableWidget.columns.len == 2
      tableWidget.columns[1].title == "Col3"

  test "Row management":
    # Test adding and removing rows
    var tableWidget = table(@["Name", "Value"])

    check tableWidget.rows.len == 0

    tableWidget.addRow(@["Test", "123"])
    check:
      tableWidget.rows.len == 1
      tableWidget.highlightedIndex == 0
      tableWidget.rows[0].cells[0] == "Test"

    tableWidget.addRow(tableRow(@["Another", "456"]))
    check tableWidget.rows.len == 2

    tableWidget.removeRow(0)
    check:
      tableWidget.rows.len == 1
      tableWidget.rows[0].cells[0] == "Another"

    tableWidget.clearRows()
    check:
      tableWidget.rows.len == 0
      tableWidget.highlightedIndex == -1

  test "Data replacement":
    # Test setData functionality
    var tableWidget = table(@["A", "B"])
    tableWidget.addRow(@["1", "2"])

    let newData = @[@["X", "Y"], @["Z", "W"]]
    tableWidget.setData(newData)

    check:
      tableWidget.rows.len == 2
      tableWidget.rows[0].cells[0] == "X"
      tableWidget.rows[1].cells[1] == "W"
      tableWidget.selectedIndices.len == 0
      tableWidget.highlightedIndex == 0

  test "removeRow resets highlight to -1 when emptied":
    var tableWidget = table(@["Name"], @[@["Only"]])
    check tableWidget.highlightedIndex == 0

    tableWidget.removeRow(0)
    check:
      tableWidget.rows.len == 0
      tableWidget.highlightedIndex == -1

  test "removeRow keeps highlight on the same row when removing before it":
    var tableWidget = table(@["Name"], @[@["A"], @["B"], @["C"], @["D"]])
    tableWidget.highlightedIndex = 2 # "C"

    # Removing a row before the highlight should keep the highlight on "C"
    tableWidget.removeRow(0)
    check:
      tableWidget.rows.len == 3
      tableWidget.highlightedIndex == 1
      tableWidget.rows[tableWidget.highlightedIndex].cells[0] == "C"

    # Removing the highlighted row clamps within range
    tableWidget.removeRow(2) # remove "D"
    check tableWidget.highlightedIndex == 1 # still "C"

    tableWidget.removeRow(1) # remove highlighted "C"
    check:
      tableWidget.rows.len == 1
      tableWidget.highlightedIndex == 0

  test "Single selection":
    # Test single selection mode
    let rows = @[@["A", "1"], @["B", "2"], @["C", "3"]]
    var tableWidget = table(@["Letter", "Number"], rows)
    tableWidget.selectionMode = Single

    check tableWidget.selectedIndices.len == 0

    tableWidget.selectRow(1)
    check:
      tableWidget.selectedIndices == @[1]
      tableWidget.isSelected(1) == true
      tableWidget.isSelected(0) == false

    # Selecting another row should clear previous selection
    tableWidget.selectRow(2)
    check:
      tableWidget.selectedIndices == @[2]
      tableWidget.isSelected(1) == false
      tableWidget.isSelected(2) == true

  test "Multiple selection":
    # Test multiple selection mode
    let rows = @[@["A", "1"], @["B", "2"], @["C", "3"]]
    var tableWidget = table(@["Letter", "Number"], rows)
    tableWidget.selectionMode = Multiple

    tableWidget.selectRow(0)
    tableWidget.selectRow(2)
    check:
      tableWidget.selectedIndices.len == 2
      tableWidget.isSelected(0) == true
      tableWidget.isSelected(2) == true
      tableWidget.isSelected(1) == false

    tableWidget.toggleSelection(1)
    check:
      tableWidget.selectedIndices.len == 3
      tableWidget.isSelected(1) == true

    tableWidget.toggleSelection(0)
    check:
      tableWidget.selectedIndices.len == 2
      tableWidget.isSelected(0) == false

    tableWidget.clearSelection()
    check tableWidget.selectedIndices.len == 0

  test "No selection mode":
    # Test that no selection mode prevents selection
    let rows = @[@["A", "1"], @["B", "2"]]
    var tableWidget = table(@["Letter", "Number"], rows)
    tableWidget.selectionMode = None

    tableWidget.selectRow(0)
    check tableWidget.selectedIndices.len == 0

  test "Navigation":
    # Test navigation functions
    let rows = @[
      tableRow(@["A", "1"]),
      newTableRow(@["B", "2"], none(Style), false), # Non-selectable
      tableRow(@["C", "3"]),
    ]
    var tableWidget = newTable(@[column("Letter"), column("Number")], rows)
    tableWidget.highlightedIndex = 0

    # Should skip non-selectable row
    tableWidget.highlightNext()
    check tableWidget.highlightedIndex == 2

    tableWidget.highlightPrevious()
    check tableWidget.highlightedIndex == 0

  test "Column width calculation":
    # Test calculateColumnWidths function
    let columns = @[column("Short"), column("Very Long Header"), column("Med", 10)]
    let rows = @[
      tableRow(@["A", "Medium length content", "X"]),
      tableRow(@["Really long content here", "B", "Y"]),
    ]
    var tableWidget = newTable(columns, rows)

    let widths = tableWidget.calculateColumnWidths(80)

    # Should have calculated reasonable widths
    check:
      widths.len == 3
      widths[2] == 10 # Fixed width column
      widths.foldl(a + b, 0) <= 80 - 2 - 2 # Account for spacing and borders

  test "Cell formatting":
    # Test formatCell function
    check:
      formatCell("Hello", 10, AlignLeft) == "Hello     "
      formatCell("Hello", 10, AlignRight) == "     Hello"
      formatCell("Hello", 10, AlignCenter) == "  Hello   "
      formatCell("Very long content", 8, AlignLeft) == "Very ..."
      formatCell("Short", 3, AlignLeft) == "..."

  test "Cell formatting with wide characters":
    # 日本 is 4 display columns; pad to width 6
    check formatCell("日本", 6, AlignLeft) == "日本  "
    check formatCell("日本", 6, AlignRight) == "  日本"
    # Truncation: "日本語" (6 cols) into width 5 -> keep "日" + "..." plus pad
    # width-3 = 2 columns -> "日" (2 cols) + "..." = "日..." (5 cols)
    check formatCell("日本語", 5, AlignLeft) == "日..."

  test "Border characters":
    # Test getBorderChars function
    let simple = getBorderChars(bkSimple)
    check:
      simple.horizontal == "-"
      simple.vertical == "|"
      simple.topLeft == "+"

    let none = getBorderChars(bkNone)
    check:
      none.horizontal == ""
      none.vertical == ""

  test "Minimum and preferred size":
    # Test size calculations
    let columns = @[column("A"), column("B"), column("C")]
    let tableWidget = newTable(columns)

    let minSize = tableWidget.getMinSize()
    check:
      minSize.width > 0
      minSize.height > 0

    let prefSize = tableWidget.getPreferredSize(size(100, 50))
    check:
      prefSize.width == 100
      prefSize.height == 50

  test "Minimum width fits every column, border and the scrollbar":
    # Regression: the border term was a fixed two columns, so a layout that
    # reserved `getMinSize().width` squeezed multi-column tables below the
    # promised three characters per column.
    for count in 1 .. 4:
      let columns = (0 ..< count).mapIt(column($char(ord('A') + it)))
      let tableWidget = newTable(
        columns = columns,
        rows = (0 ..< 10).mapIt(tableRow(columns.mapIt(it.title))),
        border = bkSingle,
        showScrollbar = true,
      )
      let minWidth = tableWidget.getMinSize().width
      # The renderer takes the scrollbar column out of this width.
      let widths = tableWidget.calculateColumnWidths(minWidth - 1)
      check widths.allIt(it >= 3)

  test "Focus capability":
    # Test canFocus method
    let noSelectionTable = newTable(@[column("A")])
    noSelectionTable.selectionMode = None
    check noSelectionTable.canFocus() == false

    let emptyTable = newTable(@[column("A")])
    check emptyTable.canFocus() == false

    var focusableTable = table(@["A"], @[@["1"]])
    check focusableTable.canFocus() == true

    # Make all rows non-selectable
    focusableTable.rows[0].selectable = false
    check focusableTable.canFocus() == false

  test "Scrolling":
    # Test scrolling functionality
    let rows = (0 .. 10).mapIt(@[&"Row {it}", &"Value {it}"])
    var tableWidget = table(@["Name", "Value"], rows)
    tableWidget.visibleRowCount = 5

    check tableWidget.scrollOffset == 0

    tableWidget.scrollDown(3)
    check tableWidget.scrollOffset == 3

    tableWidget.scrollUp(1)
    check tableWidget.scrollOffset == 2

    # Test bounds
    tableWidget.scrollDown(20)
    check tableWidget.scrollOffset <= tableWidget.rows.len - tableWidget.visibleRowCount

    tableWidget.scrollUp(20)
    check tableWidget.scrollOffset == 0

  test "Negative scroll offsets clamp to the first row":
    var t = newTable(@[column("A")], (0 .. 19).mapIt(tableRow(@[$it])))
    var expected = newBuffer(10, 8)
    t.render(expected.area, expected)

    t.scrollDown(3)
    t.scrollDown(-1)
    check t.scrollOffset == 2
    t.scrollDown(-5)
    check t.scrollOffset == 0
    t.scrollDown(100)
    check t.scrollOffset == 16
    t.scrollUp(-10)
    check t.scrollOffset == 16

    t.scrollOffset = -3
    var buf = newBuffer(10, 8)
    t.render(buf.area, buf)
    check:
      t.scrollOffset == 0
      buf.toStrings() == expected.toStrings()

  test "highlightNext before the first render keeps the row visible":
    var expected = newTable(@[column("A")], (0 .. 19).mapIt(tableRow(@[$it])))
    var expectedBuf = newBuffer(10, 8)
    expected.render(expectedBuf.area, expectedBuf)
    expected.highlightNext()
    expected.render(expectedBuf.area, expectedBuf)

    var t = newTable(@[column("A")], (0 .. 19).mapIt(tableRow(@[$it])))
    t.highlightNext()
    var buf = newBuffer(10, 8)
    t.render(buf.area, buf)
    check:
      t.highlightedIndex == 1
      t.scrollOffset == 0
      buf.toStrings() == expectedBuf.toStrings()

  test "highlightNext and highlightPrevious bring an off-screen row back":
    var t = newTable(@[column("A")], (0 .. 19).mapIt(tableRow(@[$it])))
    var buf = newBuffer(10, 8)
    t.render(buf.area, buf)
    require t.visibleRowCount == 4

    t.scrollDown(10)
    t.highlightNext()
    check:
      t.highlightedIndex == 1
      t.scrollOffset == 1

    t.highlightLast()
    t.scrollUp(10)
    t.highlightPrevious()
    check:
      t.highlightedIndex == 18
      t.scrollOffset == 15

    t.highlightLast()
    t.scrollUp(10)
    t.highlightNext()
    check:
      t.highlightedIndex == 19
      t.scrollOffset == 16

    t.highlightFirst()
    t.scrollDown(10)
    t.highlightPrevious()
    check:
      t.highlightedIndex == 0
      t.scrollOffset == 0

  test "highlightNext after scrollDown before the first render keeps the row visible":
    var t = newTable(@[column("A")], (0 .. 19).mapIt(tableRow(@[$it])))
    t.scrollDown(10)
    t.highlightNext()
    var buf = newBuffer(10, 8)
    t.render(buf.area, buf)
    check:
      t.highlightedIndex == 1
      t.scrollOffset == 1

  test "pageDown without a highlighted row":
    var empty = newTable(@[column("A")])
    var tall = newBuffer(10, 8)
    empty.render(tall.area, tall)
    require empty.visibleRowCount == 4
    empty.pageDown()
    check:
      empty.highlightedIndex == -1
      empty.scrollOffset == 0

    var unselectable = tableRow(@["x"])
    unselectable.selectable = false
    var t = newTable(@[column("A")])
    t.addRow(unselectable)
    var buf = newBuffer(10, 5)
    t.render(buf.area, buf)
    require t.visibleRowCount == 1
    t.pageDown()
    check t.highlightedIndex == -1

  test "d and u move one row when one row is visible":
    var rows: seq[TableRow]
    for i in 0 ..< 10:
      rows.add tableRow(@[$i])
    var t = newTable(@[column("A")], rows)
    t.setFocus(true)
    var buf = newBuffer(10, 5)
    t.render(buf.area, buf)
    require t.visibleRowCount == 1

    check t.handleKeyEvent(KeyEvent(code: Char, char: "d")) == erConsume
    check:
      t.scrollOffset == 1
      t.highlightedIndex == 1

    check t.handleKeyEvent(KeyEvent(code: Char, char: "u")) == erConsume
    check:
      t.scrollOffset == 0
      t.highlightedIndex == 0

  test "pageDown keeps the highlight visible with unselectable rows":
    var rows = (0 ..< 100).mapIt(tableRow(@[$it]))
    for i in 5 .. 30:
      rows[i].selectable = false
    var t = newTable(@[column("A")], rows)
    var calls: seq[int]
    t.onHighlight = proc(index: int) =
      calls.add(index)
    var buf = newBuffer(10, 14)
    t.render(buf.area, buf)
    require t.visibleRowCount == 10

    t.pageDown()
    check:
      t.scrollOffset == 22
      t.highlightedIndex == 31
      t.highlightedIndex >= t.scrollOffset
      t.highlightedIndex < t.scrollOffset + t.visibleRowCount
      calls == @[31]

  test "pageDown from a highlight above the view keeps it visible":
    var t = newTable(@[column("A")], (0 ..< 100).mapIt(tableRow(@[$it])))
    var calls: seq[int]
    t.onHighlight = proc(index: int) =
      calls.add(index)
    var buf = newBuffer(10, 14)
    t.render(buf.area, buf)
    t.scrollDown(50)
    require t.scrollOffset == 50
    require t.highlightedIndex == 0

    t.pageDown()
    check:
      t.scrollOffset == 55
      t.highlightedIndex == 55
      t.highlightedIndex >= t.scrollOffset
      t.highlightedIndex < t.scrollOffset + t.visibleRowCount
      calls == @[55]

  test "pageUp keeps the highlight visible with unselectable rows":
    var rows = (0 ..< 100).mapIt(tableRow(@[$it]))
    for i in 26 .. 40:
      rows[i].selectable = false
    var t = newTable(@[column("A")], rows)
    var calls: seq[int]
    t.onHighlight = proc(index: int) =
      calls.add(index)
    var buf = newBuffer(10, 14)
    t.render(buf.area, buf)
    t.scrollOffset = 40
    t.highlightedIndex = 45

    t.pageUp()
    check:
      t.scrollOffset == 35
      t.highlightedIndex == 44
      t.highlightedIndex >= t.scrollOffset
      t.highlightedIndex < t.scrollOffset + t.visibleRowCount
      calls == @[44]

  test "pageUp from a highlight below the view keeps it visible":
    var t = newTable(@[column("A")], (0 ..< 100).mapIt(tableRow(@[$it])))
    var calls: seq[int]
    t.onHighlight = proc(index: int) =
      calls.add(index)
    var buf = newBuffer(10, 14)
    t.render(buf.area, buf)
    t.scrollOffset = 10
    t.highlightedIndex = 80

    t.pageUp()
    check:
      t.scrollOffset == 5
      t.highlightedIndex == 14
      t.highlightedIndex >= t.scrollOffset
      t.highlightedIndex < t.scrollOffset + t.visibleRowCount
      calls == @[14]

  test "page moves keep the highlight visible with one visible row":
    var rows = (0 ..< 10).mapIt(tableRow(@[$it]))
    rows[1].selectable = false
    var t = newTable(@[column("A")], rows)
    var buf = newBuffer(10, 5)
    t.render(buf.area, buf)
    require t.visibleRowCount == 1

    t.pageDown()
    check:
      t.scrollOffset == 2
      t.highlightedIndex == 2
    t.pageDown()
    check:
      t.scrollOffset == 3
      t.highlightedIndex == 3
    t.pageUp()
    check:
      t.scrollOffset == 2
      t.highlightedIndex == 2

    var unselectableFirstRows = (0 ..< 10).mapIt(tableRow(@[$it]))
    unselectableFirstRows[0].selectable = false
    var first = newTable(@[column("A")], unselectableFirstRows)
    var firstBuf = newBuffer(10, 5)
    first.render(firstBuf.area, firstBuf)
    require first.visibleRowCount == 1
    first.scrollOffset = 1
    first.highlightedIndex = 1

    first.pageUp()
    check:
      first.scrollOffset == 1
      first.highlightedIndex == 1

  test "page moves leave a table shorter than the page in view":
    var t = newTable(@[column("A")], (0 ..< 3).mapIt(tableRow(@[$it])))
    var buf = newBuffer(10, 14)
    t.render(buf.area, buf)
    require t.visibleRowCount == 10

    t.pageDown()
    check:
      t.scrollOffset == 0
      t.highlightedIndex == 2
    t.pageUp()
    check:
      t.scrollOffset == 0
      t.highlightedIndex == 0

  test "fullPageDown keeps the highlight visible with an unselectable page":
    var rows = (0 ..< 100).mapIt(tableRow(@[$it]))
    for i in 10 .. 19:
      rows[i].selectable = false
    var t = newTable(@[column("A")], rows)
    var calls: seq[int]
    t.onHighlight = proc(index: int) =
      calls.add(index)
    var buf = newBuffer(10, 14)
    t.render(buf.area, buf)
    require t.visibleRowCount == 10

    t.fullPageDown()
    check:
      t.scrollOffset == 11
      t.highlightedIndex == 20
      t.highlightedIndex >= t.scrollOffset
      t.highlightedIndex < t.scrollOffset + t.visibleRowCount
      calls == @[20]

  test "fullPageUp keeps the highlight visible with an unselectable page":
    var rows = (0 ..< 100).mapIt(tableRow(@[$it]))
    for i in 10 .. 19:
      rows[i].selectable = false
    var t = newTable(@[column("A")], rows)
    var calls: seq[int]
    t.onHighlight = proc(index: int) =
      calls.add(index)
    var buf = newBuffer(10, 14)
    t.render(buf.area, buf)
    t.scrollOffset = 20
    t.highlightedIndex = 20

    t.fullPageUp()
    check:
      t.scrollOffset == 9
      t.highlightedIndex == 9
      t.highlightedIndex >= t.scrollOffset
      t.highlightedIndex < t.scrollOffset + t.visibleRowCount
      calls == @[9]

  test "fullPageUp reveals a highlight above the page":
    var t = newTable(@[column("A")], (0 ..< 100).mapIt(tableRow(@[$it])))
    var calls: seq[int]
    t.onHighlight = proc(index: int) =
      calls.add(index)
    var buf = newBuffer(10, 14)
    t.render(buf.area, buf)
    require t.visibleRowCount == 10
    t.scrollOffset = 20
    t.highlightedIndex = 5

    t.fullPageUp()
    check:
      t.scrollOffset == 5
      t.highlightedIndex == 5
      t.highlightedIndex >= t.scrollOffset
      t.highlightedIndex < t.scrollOffset + t.visibleRowCount
      calls.len == 0

  test "pageDown at the bottom keeps the last row highlighted":
    var t = newTable(@[column("A")], (0 ..< 100).mapIt(tableRow(@[$it])))
    var calls: seq[int]
    t.onHighlight = proc(index: int) =
      calls.add(index)
    var buf = newBuffer(10, 14)
    t.render(buf.area, buf)
    t.scrollOffset = 90
    t.highlightedIndex = 95

    t.pageDown()
    check:
      t.scrollOffset == 90
      t.highlightedIndex == 99
      calls == @[99]

  test "pageDown returns to a highlight below the view":
    var t = newTable(@[column("A")], (0 ..< 100).mapIt(tableRow(@[$it])))
    var buf = newBuffer(10, 14)
    t.render(buf.area, buf)
    t.highlightLast()
    t.scrollUp(80)
    require t.scrollOffset == 10
    require t.highlightedIndex == 99
    var calls: seq[int]
    t.onHighlight = proc(index: int) =
      calls.add(index)

    t.pageDown()
    check:
      t.scrollOffset == 90
      t.highlightedIndex == 99
      t.highlightedIndex >= t.scrollOffset
      t.highlightedIndex < t.scrollOffset + t.visibleRowCount
      calls.len == 0

  test "pageUp returns to a highlight above the view":
    var t = newTable(@[column("A")], (0 ..< 100).mapIt(tableRow(@[$it])))
    var buf = newBuffer(10, 14)
    t.render(buf.area, buf)
    t.scrollDown(50)
    require t.scrollOffset == 50
    require t.highlightedIndex == 0
    var calls: seq[int]
    t.onHighlight = proc(index: int) =
      calls.add(index)

    t.pageUp()
    check:
      t.scrollOffset == 0
      t.highlightedIndex == 0
      t.highlightedIndex >= t.scrollOffset
      t.highlightedIndex < t.scrollOffset + t.visibleRowCount
      calls.len == 0

  test "fullPageDown at the bottom does not move the highlight up":
    var t = newTable(@[column("A")], (0 ..< 100).mapIt(tableRow(@[$it])))
    var buf = newBuffer(10, 14)
    t.render(buf.area, buf)
    t.scrollOffset = 90
    t.highlightedIndex = 95
    var calls: seq[int]
    t.onHighlight = proc(index: int) =
      calls.add(index)

    t.fullPageDown()
    check:
      t.scrollOffset == 90
      t.highlightedIndex == 95
      calls.len == 0

  test "page moves on an empty table clear the scroll offset":
    var t = newTable(@[column("A")], (0 ..< 12).mapIt(tableRow(@[$it])))
    var buf = newBuffer(10, 14)
    t.render(buf.area, buf)
    require t.visibleRowCount == 10
    t.scrollDown(2)
    require t.scrollOffset == 2
    while t.rows.len > 0:
      t.removeRow(0)

    t.pageDown()
    check t.scrollOffset == 0
    t.scrollOffset = 2
    t.pageUp()
    check t.scrollOffset == 0
    t.scrollOffset = 2
    t.fullPageDown()
    check t.scrollOffset == 0
    t.scrollOffset = 2
    t.fullPageUp()
    check t.scrollOffset == 0

  test "pageDown keeps a visible highlight without firing onHighlight":
    var rows = (0 ..< 100).mapIt(tableRow(@[$it]))
    for i in 6 .. 20:
      rows[i].selectable = false
    var t = newTable(@[column("A")], rows)
    var calls: seq[int]
    t.onHighlight = proc(index: int) =
      calls.add(index)
    var buf = newBuffer(10, 14)
    t.render(buf.area, buf)
    require t.visibleRowCount == 10
    t.highlightedIndex = 5

    t.pageDown()
    check:
      t.scrollOffset == 5
      t.highlightedIndex == 5
      calls.len == 0

  test "pageUp keeps a visible highlight without firing onHighlight":
    var rows = (0 ..< 100).mapIt(tableRow(@[$it]))
    for i in 5 .. 15:
      rows[i].selectable = false
    var t = newTable(@[column("A")], rows)
    var calls: seq[int]
    t.onHighlight = proc(index: int) =
      calls.add(index)
    var buf = newBuffer(10, 14)
    t.render(buf.area, buf)
    require t.visibleRowCount == 10
    t.scrollOffset = 20
    t.highlightedIndex = 20

    t.pageUp()
    check:
      t.scrollOffset == 15
      t.highlightedIndex == 20
      calls.len == 0

  test "page moves do not fire onHighlight when the highlight stays put":
    var t = newTable(@[column("A")], (0 ..< 100).mapIt(tableRow(@[$it])))
    var calls: seq[int]
    t.onHighlight = proc(index: int) =
      calls.add(index)
    var buf = newBuffer(10, 14)
    t.render(buf.area, buf)
    t.scrollOffset = 90
    t.highlightedIndex = 99

    t.pageDown()
    t.fullPageDown()
    check:
      t.highlightedIndex == 99
      calls.len == 0

    t.scrollOffset = 0
    t.highlightedIndex = 0
    t.pageUp()
    t.fullPageUp()
    check:
      t.highlightedIndex == 0
      calls.len == 0

    var one = newTable(@[column("A")], (0 ..< 1).mapIt(tableRow(@[$it])))
    var oneBuf = newBuffer(10, 14)
    one.render(oneBuf.area, oneBuf)
    var oneCalls: seq[int]
    one.onHighlight = proc(index: int) =
      oneCalls.add(index)
    one.pageDown()
    check:
      one.highlightedIndex == 0
      oneCalls.len == 0

  test "pageUp does not chase a highlight below the view":
    var rows = (0 ..< 100).mapIt(tableRow(@[$it]))
    for i in 0 ..< 100:
      rows[i].selectable = i == 80
    var t = newTable(@[column("A")], rows)
    var calls: seq[int]
    t.onHighlight = proc(index: int) =
      calls.add(index)
    var buf = newBuffer(10, 14)
    t.render(buf.area, buf)
    require t.visibleRowCount == 10
    t.scrollOffset = 10
    t.highlightedIndex = 80

    t.pageUp()
    check:
      t.scrollOffset == 5
      t.highlightedIndex == 80
      calls.len == 0

  test "pageDown does not chase a highlight above the view":
    var rows = (0 ..< 60).mapIt(tableRow(@[$it]))
    for i in 0 ..< 60:
      rows[i].selectable = i == 20
    var t = newTable(@[column("A")], rows)
    var calls: seq[int]
    t.onHighlight = proc(index: int) =
      calls.add(index)
    var buf = newBuffer(10, 14)
    t.render(buf.area, buf)
    require t.visibleRowCount == 10
    t.scrollOffset = 40
    t.highlightedIndex = 20

    t.pageDown()
    check:
      t.scrollOffset == 45
      t.highlightedIndex == 20
      calls.len == 0

  test "page moves stop at the nearest selectable row before an unselectable end":
    var rows = (0 ..< 100).mapIt(tableRow(@[$it]))
    rows[0].selectable = false
    rows[99].selectable = false
    var t = newTable(@[column("A")], rows)
    var buf = newBuffer(10, 14)
    t.render(buf.area, buf)
    require t.visibleRowCount == 10

    t.scrollOffset = 90
    t.highlightedIndex = 96
    t.pageDown()
    check:
      t.scrollOffset == 90
      t.highlightedIndex == 98

    t.scrollOffset = 0
    t.highlightedIndex = 3
    t.pageUp()
    check:
      t.scrollOffset == 0
      t.highlightedIndex == 1

    var head = (0 ..< 100).mapIt(tableRow(@[$it]))
    for i in 13 ..< 100:
      head[i].selectable = false
    var short = newTable(@[column("A")], head)
    short.render(buf.area, buf)
    short.highlightedIndex = 10
    short.pageDown()
    check:
      short.scrollOffset == 5
      short.highlightedIndex == 12

    var tail = (0 ..< 100).mapIt(tableRow(@[$it]))
    for i in 0 ..< 87:
      tail[i].selectable = false
    var tailTable = newTable(@[column("A")], tail)
    var calls: seq[int]
    tailTable.onHighlight = proc(index: int) =
      calls.add(index)
    tailTable.render(buf.area, buf)
    tailTable.scrollOffset = 90
    tailTable.highlightedIndex = 89
    tailTable.pageUp()
    check:
      tailTable.scrollOffset == 85
      tailTable.highlightedIndex == 87
      calls == @[87]

  test "page moves recover a highlighted index past the last row":
    var t = newTable(@[column("A")], (0 ..< 10).mapIt(tableRow(@[$it])))
    var buf = newBuffer(10, 14)
    t.render(buf.area, buf)
    require t.visibleRowCount == 10

    # Callers that write the public `rows` field can leave the highlight past
    # the end; page moves must not keep it hidden.
    t.rows.setLen(5)
    t.highlightedIndex = 10
    t.pageDown()
    check:
      t.highlightedIndex == 4
      t.highlightedIndex >= t.scrollOffset
      t.highlightedIndex < t.scrollOffset + t.visibleRowCount

    t.highlightedIndex = 10
    t.fullPageDown()
    check:
      t.highlightedIndex == 4
      t.highlightedIndex >= t.scrollOffset
      t.highlightedIndex < t.scrollOffset + t.visibleRowCount

  test "Border alignment correctness":
    # Test that borders align properly with content
    let columns = @[column("A", 5), column("B", 8), column("C", 6)]
    let rows = @[tableRow(@["12345", "12345678", "123456"])]
    var tableWidget = newTable(columns, rows)

    # Test column width calculation accounts for borders properly
    let totalAvailableWidth = 30
    let widths = tableWidget.calculateColumnWidths(totalAvailableWidth)

    # With bkSimple: 2 borders + 2 separators = 4 chars overhead
    let expectedContentWidth = totalAvailableWidth - 4
    let actualContentWidth = widths.foldl(a + b, 0)

    check:
      widths.len == 3
      actualContentWidth <= expectedContentWidth
      # Fixed columns should maintain their width
      widths[0] == 5
      widths[1] == 8
      widths[2] == 6

  test "Five column rendering verification":
    # Test that all 5 columns render correctly (addresses the missing 5th column bug)
    let columns = @[
      column("Name", 10),
      column("Age", 5),
      column("City", 8),
      column("Job", 10),
      column("Salary", 8),
    ]
    let rows = @[tableRow(@["Alice", "28", "NYC", "Engineer", "$75000"])]
    var tableWidget = newTable(columns, rows)

    check:
      tableWidget.columns.len == 5
      tableWidget.columns[4].title == "Salary"
      tableWidget.rows[0].cells.len == 5
      tableWidget.rows[0].cells[4] == "$75000"

    # Test width calculation with 5 columns
    let widths = tableWidget.calculateColumnWidths(60)
    check:
      widths.len == 5
      # All columns should get some width
      widths.allIt(it > 0)

  test "Styling separation for borders vs content":
    # Test that border styles don't interfere with content styles
    let columns = @[column("Test", 10)]
    let customRowStyle = style(color(Red), color(Blue))
    let rows = @[newTableRow(@["content"], some(customRowStyle), true)]
    var tableWidget = newTable(columns, rows)

    tableWidget.borderStyle = bkSimple
    tableWidget.borderColor = style(color(Green))
    tableWidget.selectedRowStyle = style(color(White), color(Black))

    check:
      rows[0].style.isSome
      rows[0].style.get().fg == color(Red)
      rows[0].style.get().bg == color(Blue)
      tableWidget.borderColor.fg == color(Green)
      tableWidget.selectedRowStyle.fg == color(White)

  test "Width calculation edge cases":
    # Test edge cases in column width calculation
    var tableWidget = newTable(@[column("A"), column("B"), column("C")])

    # Test with very small available width: columns shrink but the table still
    # fits inside the area (10 is just wide enough for 3 single-char columns).
    let smallWidths = tableWidget.calculateColumnWidths(10)
    check:
      smallWidths.len == 3
      smallWidths.allIt(it >= 1) # All columns still get at least 1 character
      calculateTotalLineWidth(smallWidths, tableWidget.columnSpacing, true) <= 10

    # Test with no room for content (just borders). Columns that cannot fit
    # collapse to zero rather than overflowing the area.
    let tinyWidths = tableWidget.calculateColumnWidths(4)
    check:
      tinyWidths.len == 3
      tinyWidths.allIt(it >= 0)
      calculateTotalLineWidth(tinyWidths, tableWidget.columnSpacing, true) <= 4

    # Test with mixed fixed and auto columns
    let mixedColumns = @[column("Fixed", 15), column("Auto1"), column("Auto2")]
    tableWidget = newTable(mixedColumns)
    let mixedWidths = tableWidget.calculateColumnWidths(50)
    check:
      mixedWidths[0] == 15 # Fixed width maintained
      mixedWidths[1] > 0 # Auto columns get remaining space
      mixedWidths[2] > 0
      # Like the other cases, the line must stay within the available width so a
      # regression in the fixed/flex scaling math cannot slip past unnoticed.
      calculateTotalLineWidth(mixedWidths, tableWidget.columnSpacing, true) <= 50

    # Fixed columns collapse like flex columns when the area is too narrow,
    # rather than being clamped to an artificial minimum that the final guard
    # would only have to trim away.
    let fixedColumns = @[column("A", 10), column("B", 10), column("C", 10)]
    tableWidget = newTable(fixedColumns)
    for areaWidth in [4, 6, 8, 10, 12]:
      let widths = tableWidget.calculateColumnWidths(areaWidth)
      let lineWidth = calculateTotalLineWidth(widths, tableWidget.columnSpacing, true)
      check:
        widths.allIt(it >= 0)
        lineWidth <= areaWidth

  test "Wide content does not overflow the area width":
    # Regression: flexible columns used to grow to fit the widest cell with no
    # upper bound, so content far wider than the area produced a table line that
    # ran well past the widget bounds. Column widths must now stay within the
    # available width regardless of how long the cell content is.
    let columns = @[column("Name"), column("Description")]
    let rows = @[
      tableRow(
        @[
          "Alice",
          "A very very long description that far exceeds the available area width",
        ]
      ),
      tableRow(@["Bob", "Another extremely long piece of content for this row entry"]),
    ]
    var tableWidget = newTable(columns, rows)

    # Includes areas narrower than (columns * 3), where columns must collapse
    # rather than overflow.
    for areaWidth in [3, 5, 8, 12, 20, 40, 60]:
      let widths = tableWidget.calculateColumnWidths(areaWidth)
      let hasBorders = tableWidget.borderStyle != bkNone
      let lineWidth =
        calculateTotalLineWidth(widths, tableWidget.columnSpacing, hasBorders)
      check:
        widths.allIt(it >= 0)
        lineWidth <= areaWidth

  test "Wide content does not draw past the widget area on render":
    # Render tables with very wide cells into sub-regions of a larger buffer,
    # including pathologically narrow areas, short areas, and a non-zero origin,
    # and confirm nothing is ever written outside the table's area rectangle.
    let columns = @[column("Name"), column("Description")]
    let rows = @[
      tableRow(@["Alice", "A description that is far wider than the table area"]),
      tableRow(@["Bob", "Yet another overly long cell value used for this row"]),
    ]

    # Short heights (1..3) exercise the vertical clip: with borders the header
    # separator and bottom border can land below a tiny area, so clipping must
    # apply on the y axis as well as on x.
    for areaWidth in [3, 5, 8, 12, 24]:
      for areaHeight in [1, 2, 3, 5]:
        var tableWidget = newTable(columns, rows)
        var buf = newBuffer(60, 8)
        let area = rect(2, 1, areaWidth, areaHeight) # offset origin + narrow width
        tableWidget.render(area, buf)

        # Every cell outside the area rectangle must remain untouched (a space).
        for y in 0 ..< buf.area.height:
          for x in 0 ..< buf.area.width:
            if x < area.x or x >= area.x + area.width or y < area.y or
                y >= area.y + area.height:
              check buf[x, y].symbol == " "

  test "drawClipped measures a VS16 emoji by cluster width and never spills past the right edge":
    # Regression: ⚠️ (U+26A0 + VS16) renders in 2 columns. The old per-code-point
    # clip counted it as 1 (narrow base 1 + zero-width selector), so the cluster —
    # and the glyph after it — could be written one column past the area's right
    # edge into a neighbouring widget. Clipping by grapheme cluster, matching how
    # setString lays the cluster out, keeps everything strictly inside the area.
    var buf = newBuffer(10, 1)
    let area = rect(0, 0, 3, 1) # columns [0, 3)
    let warn = "⚠" & $Rune(0xFE0F)
    drawClipped(buf, 0, 0, area, "A" & warn & "B", defaultStyle())

    check buf[0, 0].symbol == "A"
    check buf[1, 0].symbol == warn # wide cluster lead at columns 1..2
    check buf[2, 0].symbol == "" # its shadow, still inside the area
    check buf[3, 0].symbol == " " # 'B' dropped — nothing spilled past area.right

  test "Render does not crash when all columns collapse with empty rows":
    # Regression: when the area is too narrow for any column, every column
    # collapses to width 0. With borders and more visible row slots than data
    # rows, the empty-row path built `repeat(expectedWidth - 2)` with
    # expectedWidth == 1, raising a RangeDefect. It must now render cleanly.
    let tableWidget =
      newTable(@[column("A"), column("B"), column("C")], @[tableRow(@["x", "y", "z"])])
    let area = rect(0, 0, 3, 10) # width 3 collapses all columns; height 10 => empty rows
    check tableWidget.calculateColumnWidths(area.width).allIt(it == 0)

    var buf = newBuffer(40, 12)
    tableWidget.render(area, buf) # must not raise

    # Nothing escapes the (degenerate) area.
    for y in 0 ..< buf.area.height:
      for x in 0 ..< buf.area.width:
        if x < area.x or x >= area.right or y < area.y or y >= area.bottom:
          check buf[x, y].symbol == " "

  test "Trailing collapsed columns do not draw a dangling separator":
    # A wide fixed column forces the trailing columns to collapse to zero at a
    # narrow width. The rendered line must be exactly calculateTotalLineWidth
    # wide: no separator drawn past the last visible column (which would also
    # push the scrollbar off the real right border).
    let columns = @[column("Wide", 12), column("B"), column("C")]
    let rows = @[tableRow(@["wwwwwwwwwwww", "b", "c"])]
    let tableWidget = newTable(columns, rows)
    let area = rect(0, 0, 16, 6)
    let widths = tableWidget.calculateColumnWidths(area.width)
    check (widths[1] == 0 and widths[2] == 0) # trailing columns collapsed
    let expected = calculateTotalLineWidth(widths, tableWidget.columnSpacing, true)

    var buf = newBuffer(20, 6)
    tableWidget.render(area, buf)

    # Width actually drawn on the top border row = rightmost non-blank column + 1.
    var drawnRight = -1
    for x in 0 ..< buf.area.width:
      if buf[x, area.y].symbol != "" and buf[x, area.y].symbol != " ":
        drawnRight = x
    check drawnRight + 1 == expected

  test "Separator rendering condition":
    # Test the separator rendering logic (fixes the missing 5th column issue)
    let columns = @[column("A"), column("B"), column("C"), column("D"), column("E")]
    var tableWidget = newTable(columns)

    # The key fix was changing separator condition from complex logic to: i < columns.len - 1
    for i in 0 ..< tableWidget.columns.len:
      let shouldHaveSeparator = i < tableWidget.columns.len - 1

      if i == 0:
        check shouldHaveSeparator == true # First column should have separator
      elif i == tableWidget.columns.len - 1:
        check shouldHaveSeparator == false # Last column should NOT have separator
      else:
        check shouldHaveSeparator == true # Middle columns should have separator

    # Specifically test that 5th column (index 4) doesn't get a separator
    check (4 < tableWidget.columns.len - 1) == false

  test "Tab in a cell draws as one cell":
    let tableWidget = newTable(
      columns = @[column("x", 5)],
      rows = @[tableRow(@["a\tb"])],
      border = bkNone,
      showHeader = false,
      showScrollbar = false,
    )
    var buf = newBuffer(10, 1)
    buf.fill(buf.area, cell("#"))
    tableWidget.render(rect(0, 0, 5, 1), buf)
    check buf[0, 0].symbol == "a"
    check buf[1, 0].symbol == " "
    check buf[2, 0].symbol == "b"
    for x in 5 ..< 10:
      check buf[x, 0].symbol == "#"

  test "The highlight starts on the first selectable row":
    var rows = (0 ..< 3).mapIt(tableRow(@[$it]))
    rows[0].selectable = false
    check newTable(@[column("A")], rows).highlightedIndex == 1

    rows[1].selectable = false
    rows[2].selectable = false
    check newTable(@[column("A")], rows).highlightedIndex == -1

  test "Removing the highlighted row moves to the nearest selectable row":
    var rows = (0 ..< 5).mapIt(tableRow(@[$it]))
    rows[2].selectable = false
    rows[4].selectable = false
    var t = newTable(@[column("A")], rows)
    t.highlightedIndex = 1
    t.removeRow(1)
    check t.highlightedIndex == 2
    check t.rows[t.highlightedIndex].cells == @["3"]

    t.removeRow(2)
    check t.highlightedIndex == 0
    check t.rows[t.highlightedIndex].cells == @["0"]

    t.removeRow(0)
    check t.highlightedIndex == -1

  test "Removing the highlighted row scrolls to the row that takes it":
    var rows = (0 ..< 30).mapIt(tableRow(@[$it]))
    for i in 2 .. 20:
      rows[i].selectable = false
    var t = newTable(@[column("A")], rows)
    var buf = newBuffer(10, 8)
    t.render(buf.area, buf)
    require t.visibleRowCount == 4
    t.highlightedIndex = 1
    t.removeRow(1)
    check:
      t.highlightedIndex == 20
      t.scrollOffset == 17

  test "Removing a row above the page keeps the same rows on screen":
    var t = newTable(@[column("A")], (0 ..< 40).mapIt(tableRow(@[$it])))
    var buf = newBuffer(10, 8)
    t.render(buf.area, buf)
    t.highlightedIndex = 15
    t.scrollOffset = 12
    for _ in 0 ..< 10:
      t.removeRow(0)
    check:
      t.highlightedIndex == 5
      t.scrollOffset == 2
    t.removeRow(3)
    check t.scrollOffset == 2

suite "Table Scrollbar Tests":
  test "Scrollbar visibility conditions":
    # Test when scrollbar should and shouldn't appear
    var table1 = newTable(
      columns = @[column("Data", 30)],
      rows = @[tableRow(@["Row 1"]), tableRow(@["Row 2"])],
      showScrollbar = true,
    )
    table1.visibleRowCount = 10

    var table2 = newTable(
      columns = @[column("Data", 30)],
      rows = (0 .. 50).mapIt(tableRow(@[$it])),
      showScrollbar = true,
    )
    table2.visibleRowCount = 10

    # Check scrollbar needed calculation
    let needs1 = table1.showScrollbar and table1.rows.len > table1.visibleRowCount
    let needs2 = table2.showScrollbar and table2.rows.len > table2.visibleRowCount

    check:
      needs1 == false # 2 rows, 10 visible -> no scrollbar
      needs2 == true # 51 rows, 10 visible -> scrollbar needed

  test "Scrollbar thumb size calculation":
    # Test that thumb size is proportional to visible content
    var table = newTable(
      columns = @[column("Test")],
      rows = (0 .. 99).mapIt(tableRow(@[$it])), # 100 rows
      showScrollbar = true,
    )

    # Test with 25% visible
    table.visibleRowCount = 25
    let thumbSize1 =
      max(1, (table.visibleRowCount * table.visibleRowCount) div table.rows.len)
    check thumbSize1 == 6 # 25 * 25 / 100 = 6.25 -> 6

    # Test with 50% visible
    table.visibleRowCount = 50
    let thumbSize2 =
      max(1, (table.visibleRowCount * table.visibleRowCount) div table.rows.len)
    check thumbSize2 == 25 # 50 * 50 / 100 = 25

    # Test with 10% visible
    table.visibleRowCount = 10
    let thumbSize3 =
      max(1, (table.visibleRowCount * table.visibleRowCount) div table.rows.len)
    check thumbSize3 == 1 # 10 * 10 / 100 = 1

  test "Scrollbar position calculation":
    # Test that scrollbar thumb moves correctly with scroll offset
    var table = newTable(
      columns = @[column("Test")],
      rows = (0 .. 49).mapIt(tableRow(@[$it])), # 50 rows
      showScrollbar = true,
    )
    table.visibleRowCount = 10

    # Test at top
    table.scrollOffset = 0
    let scrollbarHeight = table.visibleRowCount
    let thumbSize = max(1, (table.visibleRowCount * scrollbarHeight) div table.rows.len)
    let pos1 =
      if table.rows.len > table.visibleRowCount:
        (table.scrollOffset * (scrollbarHeight - thumbSize)) div
          (table.rows.len - table.visibleRowCount)
      else:
        0
    check pos1 == 0

    # Test at middle
    table.scrollOffset = 20
    let pos2 =
      if table.rows.len > table.visibleRowCount:
        (table.scrollOffset * (scrollbarHeight - thumbSize)) div
          (table.rows.len - table.visibleRowCount)
      else:
        0
    check pos2 == 4 # (20 * (10 - 2)) / 40 = 4

    # Test at bottom
    table.scrollOffset = 40
    let pos3 =
      if table.rows.len > table.visibleRowCount:
        (table.scrollOffset * (scrollbarHeight - thumbSize)) div
          (table.rows.len - table.visibleRowCount)
      else:
        0
    check pos3 == 8 # (40 * (10 - 2)) / 40 = 8

  test "Scroll offset bounds":
    # Test that scroll offset stays within valid bounds
    var table = newTable(
      columns = @[column("Test")],
      rows = (0 .. 29).mapIt(tableRow(@[$it])), # 30 rows
      showScrollbar = true,
    )
    table.visibleRowCount = 10

    # Test scrolling down
    table.scrollDown(5)
    check table.scrollOffset == 5

    table.scrollDown(100) # Try to scroll past bottom
    let maxScroll = max(0, table.rows.len - table.visibleRowCount)
    check table.scrollOffset == maxScroll
    check table.scrollOffset == 20 # 30 - 10 = 20

    # Test scrolling up
    table.scrollUp(10)
    check table.scrollOffset == 10

    table.scrollUp(100) # Try to scroll past top
    check table.scrollOffset == 0

  test "Page navigation with scrollbar":
    # Test page up/down movements
    var table = newTable(
      columns = @[column("Test")],
      rows = (0 .. 99).mapIt(tableRow(@[$it])), # 100 rows
      showScrollbar = true,
    )
    table.visibleRowCount = 20
    table.highlightedIndex = 0

    # Half page down
    table.pageDown()
    check table.scrollOffset == 10 # Half of visible rows

    # Half page up
    table.pageUp()
    check table.scrollOffset == 0

    # Full page down
    table.fullPageDown()
    check table.scrollOffset == 20 # Full visible count

    # Full page up
    table.fullPageUp()
    check table.scrollOffset == 0

    # Test from middle position
    table.scrollOffset = 50
    table.fullPageDown()
    check table.scrollOffset == 70

    table.fullPageUp()
    check table.scrollOffset == 50

  test "Scrollbar position inside borders":
    # The bar owns the column just inside the right border; the last content
    # column keeps its character.
    var table = newTable(
      columns = @[column("Test", 30)],
      rows = (0 .. 50).mapIt(tableRow(@[strutils.repeat("x", 30)])),
      border = bkSimple,
      showHeader = false,
      showScrollbar = true,
    )
    var buf = newBuffer(40, 10)
    table.render(rect(0, 0, 40, 10), buf)

    let barX = 31 # left border + 30 content columns
    let rightBorderX = barX + 1
    for i in 0 ..< table.visibleRowCount:
      check buf[1, 1 + i].symbol == "x"
      check buf[barX - 1, 1 + i].symbol == "x"
      check buf[barX, 1 + i].symbol in ["█", "│"]
      check buf[rightBorderX, 1 + i].symbol == "|"
    check buf[barX, 0].symbol == "-"
    check buf[rightBorderX, 0].symbol == "+"

    # Without borders the bar sits at the table's right edge.
    table.borderStyle = bkNone
    buf = newBuffer(40, 10)
    table.render(rect(0, 0, 40, 10), buf)
    for i in 0 ..< table.visibleRowCount:
      check buf[29, i].symbol == "x"
      check buf[30, i].symbol in ["█", "│"]

  test "Scrollbar draws on its reserved column, not over cell content":
    # Regression: the bar was drawn on the rightmost content column after the
    # cells, replacing the last character of every visible row.
    let tableWidget = newTable(
      columns = @[column("ABCDE", 5)],
      rows = (0 ..< 10).mapIt(tableRow(@["ABCDE"])),
      border = bkSingle,
      showHeader = false,
      showScrollbar = true,
    )
    var buf = newBuffer(8, 7)
    tableWidget.render(rect(0, 0, 8, 7), buf)

    check tableWidget.visibleRowCount == 5
    # Top and bottom borders span the reserved bar column.
    for x in 0 ..< 8:
      check buf[x, 0].symbol != " "
      check buf[x, 6].symbol != " "
    # The cell keeps its last character; bar and right border follow it.
    for y in 1 .. 5:
      check buf[1, y].symbol == "A"
      check buf[5, y].symbol == "E"
      check buf[6, y].symbol in ["█", "│"]
      check buf[7, y].symbol == "│"

  test "Scrollbar stays inside the border when trailing columns collapse":
    # The bar must follow the last *visible* column: a collapsed trailing
    # column leaves no separator, so the reserved column and the right border
    # still have to line up with calculateTotalLineWidth.
    let columns = @[column("Wide", 12), column("B"), column("C")]
    let rows = (0 ..< 10).mapIt(tableRow(@["wwwwwwwwwwww", "b", "c"]))
    let tableWidget = newTable(
      columns, rows, border = bkSingle, showHeader = false, showScrollbar = true
    )
    let area = rect(0, 0, 16, 7)
    var buf = newBuffer(area.width, area.height)
    tableWidget.render(area, buf)

    # One column is reserved for the bar, so the wide fixed column scales down
    # and both trailing columns collapse.
    let widths = tableWidget.calculateColumnWidths(area.width - 1)
    check (widths[1] == 0 and widths[2] == 0)
    let lineWidth = calculateTotalLineWidth(widths, tableWidget.columnSpacing, true)

    for i in 0 ..< tableWidget.visibleRowCount:
      check buf[lineWidth - 2, 1 + i].symbol == "." # last visible cell kept
      check buf[lineWidth - 1, 1 + i].symbol in ["█", "│"]
      check buf[lineWidth, 1 + i].symbol == "│"
    check buf[lineWidth - 1, 0].symbol == "─"
    check buf[lineWidth, 0].symbol == "┐"

  test "Scrollbar reserves a column without borders":
    let tableWidget = newTable(
      columns = @[column("ABCDE", 5)],
      rows = (0 ..< 10).mapIt(tableRow(@["ABCDE"])),
      border = bkNone,
      showHeader = false,
      showScrollbar = true,
    )
    var buf = newBuffer(8, 6)
    tableWidget.render(rect(0, 0, 8, 6), buf)

    for y in 0 .. 5:
      check buf[4, y].symbol == "E"
      check buf[5, y].symbol in ["█", "│"]

  test "Scrollbar reservation applies to the header row":
    let tableWidget = newTable(
      columns = @[column("ABCDE", 5)],
      rows = (0 ..< 10).mapIt(tableRow(@["ABCDE"])),
      border = bkSingle,
      showHeader = true,
      showScrollbar = true,
    )
    var buf = newBuffer(8, 8)
    tableWidget.render(rect(0, 0, 8, 8), buf)

    # The header keeps its full title; the reserved column stays blank.
    check buf[5, 1].symbol == "E"
    check buf[6, 1].symbol == " "
    check buf[7, 1].symbol == "│"
    # Separator and bottom border also span the reserved column.
    check buf[6, 2].symbol == "─"
    check buf[7, 2].symbol == "┤"
    check buf[6, 7].symbol == "─"
    check buf[7, 7].symbol == "┘"

  test "Scrollbar with different border styles":
    # The bar gets its own column inside the right border for every style.
    for borderKind in [bkNone, bkSingle, bkSimple, bkRounded, bkDouble]:
      let table = newTable(
        columns = @[column("ABCDE", 5)],
        rows = (0 .. 30).mapIt(tableRow(@["ABCDE"])),
        border = borderKind,
        showHeader = false,
        showScrollbar = true,
      )
      var buf = newBuffer(12, 8)
      table.render(rect(0, 0, 12, 8), buf)

      let hasBorders = borderKind != bkNone
      let barX = if hasBorders: 6 else: 5
      let firstRow = if hasBorders: 1 else: 0
      for i in 0 ..< table.visibleRowCount:
        check buf[barX - 1, firstRow + i].symbol == "E"
        check buf[barX, firstRow + i].symbol in ["█", "│"]
      if hasBorders:
        let chars = getBorderChars(borderKind)
        check buf[barX, 0].symbol == chars.horizontal
        check buf[barX + 1, 0].symbol == chars.topRight
        check buf[barX + 1, firstRow + table.visibleRowCount].symbol == chars.bottomRight

  test "Scrollbar interaction with highlight":
    # Test that highlight and scroll work together correctly
    var table = newTable(
      columns = @[column("Test")],
      rows = (0 .. 49).mapIt(tableRow(@[$it])),
      showScrollbar = true,
    )
    table.visibleRowCount = 10
    table.highlightedIndex = 0

    # Navigate down past visible area
    for i in 0 .. 15:
      table.highlightNext()

    check:
      table.highlightedIndex == 16
      table.scrollOffset > 0 # Should have scrolled
      table.scrollOffset <= table.highlightedIndex - table.visibleRowCount + 1

    # Navigate to last
    table.highlightLast()
    check:
      table.highlightedIndex == 49
      table.scrollOffset == 40 # Should scroll to show last item

    # Navigate to first
    table.highlightFirst()
    check:
      table.highlightedIndex == 0
      table.scrollOffset == 0

  test "setFocus/isFocused round-trip":
    var tableWidget = table(@["A"], @[@["1"], @["2"], @["3"]])
    check not tableWidget.isFocused()
    check not tableWidget.keyboardFocused

    tableWidget.setFocus(true)
    check tableWidget.isFocused()
    check tableWidget.keyboardFocused

    tableWidget.setFocus(false)
    check not tableWidget.isFocused()
    check not tableWidget.keyboardFocused

  test "handleKeyEvent ignores keys when not focused":
    var tableWidget = table(@["A"], @[@["1"], @["2"], @["3"]])
    check tableWidget.highlightedIndex == 0

    # Not focused: navigation keys are not consumed and the highlight is unmoved.
    let downEvent = KeyEvent(code: ArrowDown, char: "", modifiers: {})
    check tableWidget.handleKeyEvent(downEvent) == erContinue
    check tableWidget.highlightedIndex == 0

    # Vim 'j' is also ignored while unfocused.
    let jEvent = KeyEvent(code: Char, char: "j", modifiers: {})
    check tableWidget.handleKeyEvent(jEvent) == erContinue
    check tableWidget.highlightedIndex == 0

  test "handleKeyEvent consumes keys when focused":
    var tableWidget = table(@["A"], @[@["1"], @["2"], @["3"]])
    tableWidget.setFocus(true)
    check tableWidget.highlightedIndex == 0

    let downEvent = KeyEvent(code: ArrowDown, char: "", modifiers: {})
    check tableWidget.handleKeyEvent(downEvent) == erConsume
    check tableWidget.highlightedIndex == 1

    let upEvent = KeyEvent(code: ArrowUp, char: "", modifiers: {})
    check tableWidget.handleKeyEvent(upEvent) == erConsume
    check tableWidget.highlightedIndex == 0

    # Vim 'j' moves down once focused.
    let jEvent = KeyEvent(code: Char, char: "j", modifiers: {})
    check tableWidget.handleKeyEvent(jEvent) == erConsume
    check tableWidget.highlightedIndex == 1

  test "setFocus is refused when the table cannot focus":
    # No rows -> canFocus() is false, so acquiring focus is refused.
    var tableWidget = table(@["A"])
    check not tableWidget.canFocus()
    tableWidget.setFocus(true)
    check not tableWidget.isFocused()
    check not tableWidget.keyboardFocused

  test "setFocus fires onFocus/onBlur on transition":
    var focusCount = 0
    var blurCount = 0
    var tableWidget = table(@["A"], @[@["1"], @["2"], @["3"]])
    tableWidget.onFocus = proc() =
      focusCount.inc()
    tableWidget.onBlur = proc() =
      blurCount.inc()

    tableWidget.setFocus(true)
    check focusCount == 1
    check blurCount == 0

    # Re-focusing an already-focused table does not re-fire onFocus.
    tableWidget.setFocus(true)
    check focusCount == 1

    tableWidget.setFocus(false)
    check focusCount == 1
    check blurCount == 1

    # Re-blurring does not re-fire onBlur.
    tableWidget.setFocus(false)
    check blurCount == 1

  test "clearRows drops keyboard focus and fires onBlur":
    var blurCount = 0
    var tableWidget = table(@["A"], @[@["1"], @["2"]])
    tableWidget.onBlur = proc() =
      blurCount.inc()
    tableWidget.setFocus(true)
    check tableWidget.isFocused()

    # Clearing every row makes the table non-focusable, so it must relinquish
    # focus instead of reporting focus / swallowing keys with nothing to navigate.
    tableWidget.clearRows()
    check not tableWidget.canFocus()
    check not tableWidget.isFocused()
    check not tableWidget.keyboardFocused
    check blurCount == 1

  test "removeRow of the last selectable row drops keyboard focus":
    var blurCount = 0
    var tableWidget = table(@["A"], @[@["1"]])
    tableWidget.onBlur = proc() =
      blurCount.inc()
    tableWidget.setFocus(true)
    check tableWidget.isFocused()

    tableWidget.removeRow(0)
    check not tableWidget.canFocus()
    check not tableWidget.isFocused()
    check blurCount == 1

  test "setData keeps focus while rows stay selectable, drops it when empty":
    var blurCount = 0
    var tableWidget = table(@["A"], @[@["1"], @["2"]])
    tableWidget.onBlur = proc() =
      blurCount.inc()
    tableWidget.setFocus(true)

    # Replacing with fresh selectable rows keeps the table focusable -> focus held.
    tableWidget.setData(@[@["x"], @["y"], @["z"]])
    check tableWidget.isFocused()
    check blurCount == 0

    # Replacing with no rows relinquishes focus exactly once.
    tableWidget.setData(newSeq[seq[string]]())
    check not tableWidget.isFocused()
    check blurCount == 1
