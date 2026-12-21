## Tests for terminfo module

import std/[base64, strutils, unittest]
import ../celina/core/terminfo
import terminfo_helpers

const
  LegacyTicEntryHex =
    "1a01220000000e000000000063656c696e616c65676163797c6c65676163792074657374207465726d696e616c00ffffffffffffffffffffffffffffffffffffffffffffffffffff0800"
  ExtendedTicEntryHex =
    "1e02260000000e000000000063656c696e61657874656e6465647c657874656e6465642074657374207465726d696e616c00ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff00000001"

proc fromHex(data: string): string =
  for i in countup(0, data.len - 1, 2):
    result.add chr(parseHexInt(data[i .. i + 1]))

proc isDefined(actual: TerminfoColors, colors: int): bool =
  actual.status == tcsDefined and actual.colors == colors

suite "parseTerminfoColors":
  test "16-bit and 32-bit numbers":
    check isDefined(parseTerminfoColors(entry(8)), 8)
    check isDefined(parseTerminfoColors(entry(256)), 256)
    check isDefined(parseTerminfoColors(entry(256, numberSize = 4)), 256)
    check isDefined(parseTerminfoColors(entry(0x1000000, numberSize = 4)), 0x1000000)

  test "numbers are aligned to an even byte":
    check isDefined(parseTerminfoColors(entry(256, bools = 2)), 256)
    check isDefined(parseTerminfoColors(entry(256, bools = 3)), 256)

  test "absent, cancelled and left out colors are undefined":
    check parseTerminfoColors(entry(-1)).status == tcsUndefined
    check parseTerminfoColors(entry(-2, numberSize = 4)).status == tcsUndefined
    check parseTerminfoColors(entry(0, numbers = 13)).status == tcsUndefined

  test "defined zero colors is distinct from undefined":
    check isDefined(parseTerminfoColors(entry(0)), 0)

  test "string table is accepted and truncation is refused":
    let data = entry(256, strings = ["\x1b[?25h", "abc"])
    check isDefined(parseTerminfoColors(data), 256)
    for size in 0 ..< data.len:
      check parseTerminfoColors(data[0 ..< size]).status == tcsMissing

  test "every truncation is refused":
    for numberSize in [2, 4]:
      for data in [entry(256, numberSize), entry(0, numberSize, numbers = 13)]:
        for size in 0 ..< data.len:
          check parseTerminfoColors(data[0 ..< size]).status == tcsMissing

  test "header-only data is refused":
    for magic in [0x011A, 0x021E]:
      check parseTerminfoColors(le(magic, 2) & repeat('\0', 10)).status == tcsMissing

  test "other data is refused":
    check parseTerminfoColors("not a terminfo entry").status == tcsMissing
    check parseTerminfoColors(repeat('\xFF', 100)).status == tcsMissing

  test "entries produced by tic are parsed":
    check isDefined(parseTerminfoColors(fromHex(LegacyTicEntryHex)), 8)
    check isDefined(parseTerminfoColors(fromHex(ExtendedTicEntryHex)), 0x1000000)

suite "terminfoSources":
  test "search order":
    let sources =
      terminfoSources(terminfo = "/own", home = "/home/me", terminfoDirs = "/a::/b")
    check sources ==
      @[
        "/own", "/home/me/.terminfo", "/a", "/etc/terminfo", "/lib/terminfo",
        "/usr/lib/terminfo", "/usr/share/terminfo", "/usr/local/share/terminfo", "/b",
      ]
    check "" notin sources

  test "leading empty item comes before later dirs":
    let sources = terminfoSources(terminfoDirs = ":/custom")
    check sources ==
      @[
        "/etc/terminfo", "/lib/terminfo", "/usr/lib/terminfo", "/usr/share/terminfo",
        "/usr/local/share/terminfo", "/custom",
      ]

  test "formatting characters in paths are removed":
    let sources = terminfoSources(
      terminfo = "/own\t\n", home = "/home/me\n", terminfoDirs = "/a\n:\tb\\\n"
    )
    check sources ==
      @[
        "/own", "/home/me/.terminfo", "/a", "b", "/etc/terminfo", "/lib/terminfo",
        "/usr/lib/terminfo", "/usr/share/terminfo", "/usr/local/share/terminfo",
      ]

  test "quick dumps stay intact as sources":
    let hexDump = "hex:" & hexOf(entry(256))
    let b64Dump = "b64:" & base64.encode(entry(256))
    let sources = terminfoSources(terminfoDirs = hexDump & ":" & b64Dump)
    check sources[0] == hexDump
    check sources[1] == b64Dump
    check terminfoSources(terminfo = hexDump)[0] == hexDump

  test "hex and b64 prefixes are not split at their colon":
    let first = "hex:" & hexOf(entry(8))
    let second = "hex:" & hexOf(entry(256))
    let sources = terminfoSources(terminfoDirs = first & ":" & second)
    check sources[0] == first
    check sources[1] == second
