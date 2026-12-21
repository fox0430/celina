## Compiled terminfo entries for tests

import std/strutils

proc le*(value, size: int): string =
  for i in 0 ..< size:
    result.add chr((value shr (8 * i)) and 0xFF)

proc hexOf*(data: string): string =
  for c in data:
    result.add toHex(c.ord, 2)

proc entry*(
    colors: int,
    numberSize = 2,
    names = "test|a terminal\0",
    bools = 3,
    numbers = 14,
    strings: openArray[string] = [],
): string =
  ## A compiled terminfo entry. Every number but `max_colors` is 7.
  var stringTableSize = 0
  for s in strings:
    stringTableSize += s.len + 1

  result = le(if numberSize == 2: 0x011A else: 0x021E, 2)
  result.add le(names.len, 2) & le(bools, 2) & le(numbers, 2) & le(strings.len, 2) &
    le(stringTableSize, 2)
  result.add names & repeat('\1', bools)
  if result.len mod 2 == 1:
    result.add '\0'
  for i in 0 ..< numbers:
    result.add le(if i == 13: colors else: 7, numberSize)
  var offset = 0
  for s in strings:
    result.add le(offset, 2)
    offset += s.len + 1
  for s in strings:
    result.add s
    result.add '\0'
