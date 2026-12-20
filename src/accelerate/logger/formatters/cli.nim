const default_labels: array[LogLevel, string] = [
  lvlAll: "      ", lvlDebug: "[DEBUG]", lvlInfo: "    [i]",
  lvlNotice: " [INFO]", lvlWarn: " [WARN]", lvlError: "[ERROR]",
  lvlFatal: "[FATAL]", lvlNone: "      "]

proc levelColor(level: LogLevel): Color =
  case level
  of lvlDebug: GREEN
  of lvlInfo, lvlNotice: BLUE
  of lvlWarn: ORANGE
  of lvlError: RED
  of lvlFatal: DARK_RED
  of lvlAll, lvlNone: TEXT

proc renderCliEntry*(entry: LogEntry) =
  stdout.setBackgroundColor(BLACK)
  stdout.setForegroundColor(levelColor(entry.level))
  stdout.write entry.label
  stdout.setForegroundColor(GREY)
  stdout.write ": "
  stdout.setForegroundColor(TEXT)
  stdout.write entry.message
  stdout.setForegroundColor(GREY)
  stdout.write " in context \"" & entry.context & "\""
  if entry.origin != "":
    stdout.write " from " & entry.origin
  stdout.write "\n"
