## Internal terminfo lookup for terminal color detection
##
## Reads `max_colors` from compiled terminfo entries. Supported sources are
## directory trees and `hex:`/`b64:` quick dumps in `TERMINFO` and
## `TERMINFO_DIRS`, plus the standard system directories. Hashed terminfo
## databases, termcap, and extended capabilities other than `max_colors` are
## not read.
##
## This module is internal to `color_support`; its lower-level entry points are
## exported for tests and are not re-exported from `celina`.

import std/[base64, options, posix, strutils]

type
  TerminfoColorStatus* = enum
    ## Whether a terminfo entry provides a color count.
    tcsMissing ## The data is not a usable terminfo entry.
    tcsUndefined ## The entry is valid but has no `max_colors` value.
    tcsDefined ## The entry defines `max_colors`.

  TerminfoColors* = object ## Color information read from a terminfo entry.
    status*: TerminfoColorStatus
    colors*: int ## Valid when `status == tcsDefined`.

const
  TerminfoMagic16 = 0x011A # Numbers are 16-bit
  TerminfoMagic32 = 0x021E # Numbers are 32-bit (ncurses 6.1+)
  TerminfoHeaderSize = 12
  MaxTerminfoSize = 65536
  MaxColorsIndex = 13 # Position of `max_colors` among the numbers

  SystemTerminfoDirs = [
    "/etc/terminfo", "/lib/terminfo", "/usr/lib/terminfo", "/usr/share/terminfo",
    "/usr/local/share/terminfo",
  ]

proc missingTerminfo(): TerminfoColors =
  TerminfoColors(status: tcsMissing)

proc undefinedTerminfo(): TerminfoColors =
  TerminfoColors(status: tcsUndefined)

proc definedTerminfo(colors: int): TerminfoColors =
  TerminfoColors(status: tcsDefined, colors: max(colors, 0))

proc readLe16(data: string, pos: int): int =
  data[pos].ord or (data[pos + 1].ord shl 8)

proc parseTerminfoColors*(data: string): TerminfoColors =
  ## Read `max_colors` from a compiled terminfo entry.
  ##
  ## `tcsMissing` means the data is not a usable entry, `tcsUndefined` that the
  ## entry is valid but does not specify `max_colors`, and `tcsDefined` that it
  ## specifies a count (which may be 0).
  if data.len < TerminfoHeaderSize:
    return missingTerminfo()

  let numberSize =
    case data.readLe16(0)
    of TerminfoMagic16:
      2
    of TerminfoMagic32:
      4
    else:
      return missingTerminfo()

  let
    namesSize = data.readLe16(2)
    boolCount = data.readLe16(4)
    numberCount = data.readLe16(6)
    stringCount = data.readLe16(8)
    stringTableSize = data.readLe16(10)

  if namesSize == 0 or TerminfoHeaderSize + namesSize > data.len or
      data[TerminfoHeaderSize + namesSize - 1] != '\0':
    return missingTerminfo()

  # Numbers start on an even byte
  var numbersPos = TerminfoHeaderSize + namesSize + boolCount
  numbersPos += numbersPos mod 2

  let
    stringsPos = numbersPos + numberCount * numberSize
    endPos = stringsPos + stringCount * 2 + stringTableSize
  if endPos > data.len:
    return missingTerminfo()

  # Trailing capabilities that are absent may be left out of the entry
  if numberCount <= MaxColorsIndex:
    return undefinedTerminfo()

  let pos = numbersPos + MaxColorsIndex * numberSize
  let colors =
    if numberSize == 2:
      cast[int16](data.readLe16(pos).uint16).int
    else:
      cast[int32](data.readLe16(pos).uint32 or (data.readLe16(pos + 2).uint32 shl 16)).int

  if colors < 0:
    return undefinedTerminfo()
  definedTerminfo(colors)

proc terminfoMatchesTerm(data, term: string): bool =
  if term.len == 0 or data.len < TerminfoHeaderSize:
    return false

  let magic = data.readLe16(0)
  if magic != TerminfoMagic16 and magic != TerminfoMagic32:
    return false

  let namesSize = data.readLe16(2)
  if namesSize == 0 or TerminfoHeaderSize + namesSize > data.len:
    return false
  if data[TerminfoHeaderSize + namesSize - 1] != '\0':
    return false

  let raw = data[TerminfoHeaderSize ..< TerminfoHeaderSize + namesSize]
  term in raw.split('\0')[0].split('|')

proc trimPathFormatting(s: string): string =
  ## Remove the formatting characters ncurses ignores in database paths.
  var i = 0
  while i < s.len:
    if s[i] == '\\' and i + 1 < s.len and s[i + 1] == '\n':
      i += 2
    elif s[i] == '\n' or s[i] == '\t':
      inc i
    else:
      result.add s[i]
      inc i

proc isQuickDump(source: string): bool =
  source.startsWith("hex:") or source.startsWith("b64:")

proc splitTerminfoDirs(s: string): seq[string] =
  var start = 0
  for i in 0 ..< s.len:
    if s[i] == ':' and
        not (
          i - start == 3 and
          (s[start ..< start + 4] == "hex:" or s[start ..< start + 4] == "b64:")
        ):
      result.add s[start ..< i]
      start = i + 1
  result.add s[start ..< s.len]

proc addSource(sources: var seq[string], source: string) =
  if source.len > 0 and source notin sources:
    sources.add source

proc terminfoSources*(terminfo = "", terminfoDirs = "", home = ""): seq[string] =
  ## Ordered terminfo sources to search, including quick dumps.
  addSource(result, trimPathFormatting(terminfo))

  let trimmedHome = trimPathFormatting(home)
  if trimmedHome.len > 0:
    # Not joined with `os./`: it drops `x/..` even where `x` is a symlink, which
    # gives another directory than the one the system would open
    addSource(result, trimmedHome & "/.terminfo")

  if terminfoDirs.len > 0:
    for entry in splitTerminfoDirs(terminfoDirs):
      let dir = trimPathFormatting(entry)
      if dir.len == 0:
        # An empty item stands for the default locations
        for systemDir in SystemTerminfoDirs:
          addSource(result, systemDir)
      else:
        addSource(result, dir)

  for dir in SystemTerminfoDirs:
    addSource(result, dir)

proc stripWhitespace(s: string): string =
  for c in s:
    if c notin {' ', '\t', '\r', '\n'}:
      result.add c

proc hexValue(c: char): int =
  case c
  of '0' .. '9':
    c.ord - '0'.ord
  of 'a' .. 'f':
    c.ord - 'a'.ord + 10
  of 'A' .. 'F':
    c.ord - 'A'.ord + 10
  else:
    -1

proc decodeHex(s: string): Option[string] =
  let cleaned = stripWhitespace(s)
  if cleaned.len mod 2 != 0 or cleaned.len div 2 > MaxTerminfoSize:
    return none(string)
  var bytes = newString(cleaned.len div 2)
  for i in 0 ..< bytes.len:
    let hi = hexValue(cleaned[2 * i])
    let lo = hexValue(cleaned[2 * i + 1])
    if hi < 0 or lo < 0:
      return none(string)
    bytes[i] = chr((hi shl 4) or lo)
  some(bytes)

proc decodeBase64(s: string): Option[string] =
  let cleaned = stripWhitespace(s)
  if cleaned.len > MaxTerminfoSize * 4 div 3 + 4:
    return none(string)
  try:
    return some(base64.decode(cleaned))
  except ValueError:
    return none(string)

proc decodeQuickDump(source: string): Option[string] =
  if source.len <= 4:
    return none(string)
  if source.startsWith("hex:"):
    decodeHex(source[4 ..< source.len])
  elif source.startsWith("b64:"):
    decodeBase64(source[4 ..< source.len])
  else:
    none(string)

proc readQuickDumpColors(source, term: string): TerminfoColors =
  let data = decodeQuickDump(source)
  if data.isNone:
    return missingTerminfo()
  let raw = data.get
  if raw.len > MaxTerminfoSize:
    return missingTerminfo()
  if not terminfoMatchesTerm(raw, term):
    return missingTerminfo()
  parseTerminfoColors(raw)

proc openTerminfoFile(path: string): cint =
  while true:
    let fd = posix.open(cstring(path), O_RDONLY or O_NONBLOCK or O_CLOEXEC)
    if fd >= 0 or errno != EINTR:
      return fd

proc readTerminfoFile(path: string): Option[string] =
  let fd = openTerminfoFile(path)
  if fd < 0:
    return none(string)
  try:
    var info: Stat
    var statResult: cint
    while true:
      statResult = posix.fstat(fd, info)
      if statResult == 0 or errno != EINTR:
        break
    if statResult != 0 or not S_ISREG(info.st_mode) or info.st_size < 0 or
        int64(info.st_size) > int64(MaxTerminfoSize):
      return none(string)

    var data = ""
    var chunk = newString(4096)
    while data.len <= MaxTerminfoSize:
      let n = posix.read(fd, addr chunk[0], chunk.len)
      if n < 0:
        if errno == EINTR:
          continue
        return none(string)
      if n == 0:
        break
      data.add chunk[0 ..< n]

    if data.len > MaxTerminfoSize:
      return none(string)
    some(data)
  finally:
    discard posix.close(fd)

proc readTerminfoEntry(term, dir: string): TerminfoColors =
  # Filed under the first letter, or its hex code where file names are
  # case-insensitive (macOS). The file name is the key: an entry copied or linked
  # under another name does not list that name itself.
  for sub in [$term[0], toHex(term[0].ord, 2).toLowerAscii]:
    # Joined as is, so that the system resolves any `..` after a symlink
    let data = readTerminfoFile(dir & "/" & sub & "/" & term)
    if data.isNone:
      continue
    let colors = parseTerminfoColors(data.get)
    if colors.status != tcsMissing:
      return colors
  missingTerminfo()

proc resolveTerminfoColors*(term: string, sources: openArray[string]): TerminfoColors =
  ## Read terminfo colors for `term`, which is matched exactly.
  if term.len == 0 or term[0] == '.' or '/' in term or '\0' in term:
    return missingTerminfo()

  for source in sources:
    if source.len == 0:
      continue
    let colors =
      if isQuickDump(source):
        readQuickDumpColors(source, term)
      else:
        readTerminfoEntry(term, source)
    if colors.status != tcsMissing:
      return colors
  missingTerminfo()
