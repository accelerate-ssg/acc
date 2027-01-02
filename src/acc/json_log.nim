## `--log-format json`: the log as one JSON object per line on stdout, for a
## build server to collect.
##
## Each line is built whole, then written with one `write` on the file
## descriptor under a lock, so two threads never share a line and nothing
## waits in a buffer: a process that dies loses no line it had written. The
## first line is the command's `start`, the last its `end`, which every way
## out that can be caught writes once (`leave`, `crashed`, a signal). A
## segmentation fault, `abort` or SIGKILL leaves the stream without one.
##
## Nothing else reaches stdout meanwhile: the lines go to a copy of the
## descriptor, and stdout itself is pointed at stderr, so what anything prints
## there turns up on stderr instead. A command step's output is not among it:
## the command runs the site without `owns_process`, which logs it.

import std/[json, locks, monotimes, os, strutils, times, unicode]
when defined(posix):
  import std/posix except Time

import ../accelerate/logger

const
  level_names: array[LogLevel, string] = [
    lvlAll: "debug", lvlDebug: "debug", lvlInfo: "info", lvlNotice: "notice",
    lvlWarn: "warn", lvlError: "error", lvlFatal: "fatal", lvlNone: "fatal"]
  # The labels an entry has when its call gave none, as a handler gets them.
  plain_labels: array[LogLevel, string] = [
    lvlAll: "", lvlDebug: "[DEBUG]", lvlInfo: "[i]", lvlNotice: "[INFO]",
    lvlWarn: "[WARN]", lvlError: "[ERROR]", lvlFatal: "[FATAL]", lvlNone: ""]

# ---------------------------------------------------------------------------
# A line

proc add_string(line: var string, text: string) =
  ## `text` as a JSON string. Control characters are escaped, and a byte that
  ## is not part of valid UTF-8 becomes U+FFFD, so the line parses whatever
  ## the text was.
  line.add '"'
  var i = 0
  while i < text.len:
    let c = text[i]
    case c
    of '"': line.add "\\\""; inc i
    of '\\': line.add "\\\\"; inc i
    of '\n': line.add "\\n"; inc i
    of '\r': line.add "\\r"; inc i
    of '\t': line.add "\\t"; inc i
    of '\0'..'\x08', '\x0B', '\x0C', '\x0E'..'\x1F', '\x7F':
      line.add "\\u00"
      line.add toHex(ord(c), 2).toLowerAscii
      inc i
    of '\x20'..'\x21', '\x23'..'\x5B', '\x5D'..'\x7E':
      line.add c; inc i
    else:
      # A multi-byte character, taken whole when it is valid.
      let rune_len = case ord(c)
                     of 0xC2..0xDF: 2
                     of 0xE0..0xEF: 3
                     of 0xF0..0xF4: 4
                     else: 0
      if rune_len > 1 and i + rune_len <= text.len and
          validateUtf8(text[i ..< i + rune_len]) == -1:
        line.add text[i ..< i + rune_len]
        i += rune_len
      else:
        line.add "\\ufffd"
        inc i
  line.add '"'

proc add_value(line: var string, value: JsonNode) =
  if value == nil:
    line.add "null"
    return
  case value.kind
  of JNull: line.add "null"
  of JBool: line.add (if value.bval: "true" else: "false")
  of JInt: line.add $value.num
  of JFloat:
    # JSON has no NaN or infinity.
    if value.fnum != value.fnum or value.fnum in [Inf, NegInf]: line.add "null"
    else: line.add $value.fnum
  of JString: line.add_string(value.str)
  of JArray:
    line.add '['
    for i, item in value.elems:
      if i > 0: line.add ','
      line.add_value(item)
    line.add ']'
  of JObject:
    line.add '{'
    var first = true
    for key, item in value:
      if not first: line.add ','
      first = false
      line.add_string(key)
      line.add ':'
      line.add_value(item)
    line.add '}'

proc add_key(line: var string, key: string) =
  if line.len > 1: line.add ','
  line.add_string(key)
  line.add ':'

proc rfc3339(time: Time): string =
  time.utc.format("yyyy-MM-dd'T'HH:mm:ss'.'fff'Z'")

proc head(level: LogLevel, time: Time, thread: int, workflow: seq[string],
          step: string): string =
  ## A line up to the entry's message: the keys every line has.
  result = "{"
  result.add_key "time"
  result.add_string time.rfc3339
  result.add_key "level"
  result.add_string level_names[level]
  result.add_key "thread"
  result.add $thread
  result.add_key "workflow"
  result.add '['
  for i, name in workflow:
    if i > 0: result.add ','
    result.add_string name
  result.add ']'
  if step != "":
    result.add_key "step"
    result.add_string step

proc entry_line*(entry: LogEntry): string =
  ## One entry as a line of JSON, with its newline.
  result = head(entry.level, entry.timestamp, entry.thread, entry.workflow,
                entry.step)
  if entry.has_text:
    result.add_key "message"
    result.add_string entry.message.strip(leading = true, trailing = false,
                                          chars = {' '})
  let label = entry.label.strip()
  if label != "" and label != plain_labels[entry.level]:
    result.add_key "label"
    result.add_string label
  if entry.origin != "":
    result.add_key "origin"
    result.add_string entry.origin
  for (key, value) in entry.values:
    result.add_key key
    result.add_value value
  result.add "}\n"

proc record_line(fields: openArray[(string, JsonNode)]): string =
  ## One of the command's own records, outside any workflow.
  result = head(lvlNotice, getTime(), getThreadId(), @[], "")
  for (key, value) in fields:
    result.add_key key
    result.add_value value
  result.add "}\n"

# ---------------------------------------------------------------------------
# Writing

var
  active = false
  ended = false           # the end is written: nothing follows it
  output_fd: cint = 1     # where the lines go
  write_lock: Lock
  started_at: MonoTime

proc write_all(line: string) {.raises: [].} =
  when defined(posix):
    var done = 0
    while done < line.len:
      let n = posix.write(output_fd, unsafeAddr line[done], line.len - done)
      if n < 0:
        if errno == EINTR: continue
        return
      done += n
  else:
    try:
      stdout.write line
      stdout.flushFile()
    except IOError: discard

proc write_line*(line: string) {.raises: [].} =
  ## Write a whole line, or nothing once the end is written.
  {.cast(gcsafe).}:
    withLock write_lock:
      if not ended: write_all(line)

proc json_handler(entry: LogEntry) {.raises: [].} =
  let line = try: entry_line(entry) except CatchableError: return
  write_line(line)

proc write_end(status: string, code: int, error: string, locked = true)
    {.raises: [].} =
  {.cast(gcsafe).}:
    if not active: return
    var fields = @{"event": %"end", "status": %status, "exit_code": %code,
                   "duration_ms": %((getMonoTime() - started_at).inMilliseconds)}
    if error != "": fields.add ("error", %error)
    let line = try: record_line(fields) except CatchableError: return
    if locked: acquire(write_lock)
    try:
      if not ended:
        write_all(line)
        ended = true
    finally:
      if locked: release(write_lock)

proc json_log_active*(): bool = active

proc leave*(code: int, error = "") {.noreturn.} =
  ## End the command with `code`: the end record first when lines are
  ## written, `ok` for 0 and `failed` for anything else.
  write_end(if code == 0: "ok" else: "failed", code, error)
  quit(code)

proc crashed*(error: string, code = 1) =
  ## An exception or defect reached the top: the end record, with the exit
  ## code the process has once it is raised on.
  write_end("crashed", code, error)

# ---------------------------------------------------------------------------
# Signals

when defined(posix):
  var
    signal_pipe: array[2, cint]
    signal_thread: Thread[void]

  proc on_signal(signal: cint) {.noconv.} =
    # All a handler may do: write one word to a pipe. The thread that reads
    # it writes the end, which takes the lock and formats.
    var value = signal
    discard posix.write(signal_pipe[1], addr value, sizeof(value))

  proc watch_signals() {.thread.} =
    var signal: cint
    while true:
      let n = posix.read(signal_pipe[0], addr signal, sizeof(signal))
      if n == sizeof(signal): break
      if n < 0 and errno == EINTR: continue
      if n <= 0: return
    # A line being written is finished first. A thread that never lets go of
    # the lock does not keep the process alive: after a second, the end is
    # written regardless.
    {.cast(gcsafe).}:
      var held = false
      for _ in 0 ..< 100:
        if tryAcquire(write_lock):
          held = true
          break
        sleep(10)
      let name = if signal == SIGINT: "SIGINT" else: "SIGTERM"
      write_end("interrupted", 128 + signal.int, "stopped by " & name,
                locked = false)
      if held: release(write_lock)
    exitnow(128 + signal)

  proc catch_signals() =
    if pipe(signal_pipe) != 0: return
    for fd in signal_pipe:
      discard fcntl(fd, F_SETFD, FD_CLOEXEC)
    createThread(signal_thread, watch_signals)
    var action: Sigaction
    action.sa_handler = on_signal
    discard sigemptyset(action.sa_mask)
    # Restarted, so that the build's own system calls do not fail meanwhile.
    action.sa_flags = SA_RESTART
    for signal in [SIGINT, SIGTERM]:
      discard sigaction(signal, action, nil)

proc start_json_log*(level: LogLevel, fields: openArray[(string, JsonNode)]) =
  ## Write the log as JSON lines from here on, beginning with the command's
  ## start record: `event: "start"`, `pid` and `fields`.
  initLock(write_lock)
  started_at = getMonoTime()
  when defined(posix):
    # The lines keep stdout for themselves; whatever else writes to it goes
    # to stderr. The copy is closed in a child, so a command that outlives
    # acc does not hold the collector's pipe open.
    flushFile(stdout)
    let copy = fcntl(1, F_DUPFD_CLOEXEC, 3)
    if copy >= 0:
      output_fd = copy
      discard dup2(2, 1)
    catch_signals()
  active = true
  var line_fields = @{"event": %"start"}
  for field in fields: line_fields.add field
  line_fields.add ("pid", %getCurrentProcessId())
  write_line(record_line(line_fields))
  set_log_handler(json_handler, level)

when isMainModule:
  import std/unittest

  proc parsed(line: string): JsonNode = parseJson(line)

  suite "A JSON log line":
    let time = fromUnix(1_700_000_000) + initDuration(milliseconds = 42)

    test "has the entry's keys in order, then its values":
      let entry = LogEntry(level: lvlNotice, timestamp: time, thread: 7,
                           label: "[INFO]", message: "  Workflow: posts",
                           workflow: @["build", "posts"], has_text: true,
                           values: @[("name", %"posts"), ("depth", %1)])
      check entry_line(entry) ==
        """{"time":"2023-11-14T22:13:20.042Z","level":"notice","thread":7,""" &
        """"workflow":["build","posts"],"message":"Workflow: posts",""" &
        """"name":"posts","depth":1}""" & "\n"

    test "has a step, a label and an origin only when there is one":
      let entry = LogEntry(level: lvlDebug, timestamp: time, thread: 1,
                           label: "[DEBUG]", message: "x", step: "@yaml",
                           origin: "/src/a.nim(1,2)", has_text: true)
      let line = entry_line(entry).parsed
      check line["step"] == %"@yaml"
      check line["origin"] == %"/src/a.nim(1,2)"
      check not line.hasKey("label")
      let own = LogEntry(level: lvlInfo, timestamp: time, label: "[fswatch]",
                         message: "started", has_text: true).entry_line.parsed
      check own["label"] == %"[fswatch]"
      check not own.hasKey("step")
      check own["workflow"] == %[]

    test "has no message without text":
      let line = LogEntry(level: lvlNotice, timestamp: time, has_text: false,
                          label: "[INFO]",
                          values: @[("event", %"build_start")]).entry_line
      check not line.parsed.hasKey("message")
      check line.parsed["event"] == %"build_start"

    test "is one valid line whatever the message holds":
      let message = "a \"quote\", a\nnewline, \t\r\x01\x1f\x7f, ünïcödé ✓, " &
                    "invalid \xff\xfe and \xc3 cut"
      let line = LogEntry(level: lvlError, timestamp: time, message: message,
                          has_text: true, label: "[ERROR]",
                          values: @[("error", %message)]).entry_line
      check line.count('\n') == 1
      check line.endsWith("\n")
      check validateUtf8(line) == -1
      let back = line.parsed
      check back["message"].str.startsWith("a \"quote\", a\nnewline, \t\r\x01")
      check "ünïcödé ✓" in back["message"].str
      check "\uFFFD\uFFFD" in back["error"].str

    test "writes no NaN":
      let line = LogEntry(timestamp: time, level: lvlInfo,
                          values: @[("x", newJFloat(NaN))]).entry_line
      check line.parsed["x"].kind == JNull

  when defined(posix):
    suite "Writing lines":
      test "two threads never interleave within a line":
        var fds: array[2, cint]
        check pipe(fds) == 0
        initLock(write_lock)
        output_fd = fds[1]
        const count = 200
        proc writer(mark: char) {.thread.} =
          let line = "{\"m\":\"" & mark.repeat(20_000) & "\"}\n"
          for _ in 0 ..< count: write_line(line)
        var threads: array[2, Thread[char]]
        var collected = ""
        createThread(threads[0], writer, 'a')
        createThread(threads[1], writer, 'b')
        # Read while they write, or the pipe fills and they block.
        var buffer = newString(65536)
        var lines = 0
        while lines < 2 * count:
          let n = posix.read(fds[0], addr buffer[0], buffer.len)
          check n > 0
          collected.add buffer[0 ..< n]
          lines = collected.count('\n')
        joinThreads(threads)
        for line in collected.splitLines:
          if line == "": continue
          let value = parseJson(line)["m"].str
          check value.len == 20_000
          check value == value[0].repeat(20_000)
