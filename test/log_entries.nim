## Tests for the logger: what importing it does, where entries go, and the
## files it can write.

import std/[json, os, streams, strutils, tempfiles, terminal, unittest]

# Read before anything below has had a chance to set the logger up.
import accelerate/logger as logging
import accelerate as library
let
  level_on_import = get_log_level()
  true_color_on_import = isTrueColorSupported()

suite "Importing the logger":
  test "does nothing to the process and logs nothing":
    check level_on_import == lvlNone
    check not true_color_on_import
    check logger.isNil

  test "a call below the level does not evaluate its arguments":
    var evaluated = 0
    proc costly(): string =
      inc evaluated
      "x"
    set_log_level(lvlNone)
    fatal costly()
    set_log_level(lvlWarn)
    debug costly()
    info costly()
    notice costly()
    check evaluated == 0

  test "nor its keyed values":
    var evaluated = 0
    proc costly(): int =
      inc evaluated
      1
    set_log_level(lvlWarn)
    notice "x ", count = costly(), {more: costly()}
    debug "y", {ms: costly()}
    check evaluated == 0
    set_log_level(lvlNone)

suite "A log handler":
  setup:
    var seen: seq[LogEntry]
    let handler: LogHandler = proc (entry: LogEntry) = seen.add entry

  teardown:
    set_log_handler(nil)

  test "gets the entries at its level and above":
    set_log_handler(handler, lvlNotice)
    info "too low"
    notice "Rendered ", 2, " page(s)"
    warn "[ROUTER]", "skipped"
    error "broken"
    check seen.len == 3
    check seen[0].level == lvlNotice
    check seen[0].message == "Rendered 2 page(s)"
    check seen[0].label == "[INFO]"
    check seen[0].context == "acc"
    check seen[0].origin == ""
    check seen[1].label == "[ROUTER]"
    check seen[1].message == "skipped"
    check seen[2].level == lvlError

  test "gets debug entries with the place they come from":
    set_log_handler(handler, lvlDebug)
    debug "here"
    check seen.len == 1
    check "log_entries.nim(" in seen[0].origin

  test "nothing is kept for a file that nobody asked for":
    set_log_handler(handler)
    notice "seen once"
    check logger.isNil

  test "replacing it silences the old one, and nil all of them":
    var other = 0
    set_log_handler(handler)
    set_log_handler(proc (entry: LogEntry) = inc other)
    notice "one"
    set_log_handler(nil)
    fatal "two"
    check seen.len == 0
    check other == 1
    check get_log_level() == lvlNone

suite "Keyed values":
  setup:
    var seen: seq[LogEntry]
    let handler: LogHandler = proc (entry: LogEntry) = seen.add entry
    set_log_handler(handler, lvlDebug)

  teardown:
    set_log_handler(nil)

  test "`key = value` is in the text and kept under its key":
    let gone = @["a"]
    var count = 14
    notice "Rendered ", pages = count, " page(s), removed ", removed = gone.len
    check seen[0].message == "Rendered 14 page(s), removed 1"
    check seen[0].values.len == 2
    check seen[0].values[0].key == "pages"
    check seen[0].values[0].value == %14
    check seen[0].values[1].key == "removed"
    check seen[0].values[1].value == %1

  test "a table constructor keeps values out of the text":
    let ms = 12
    debug "Step completed in ", ms, "ms", {duration_ms: ms, status: "ok"}
    check seen[0].message == "Step completed in 12ms"
    check seen[0].values == @[(key: "duration_ms", value: %12),
                              (key: "status", value: %"ok")]

  test "values keep their type, and anything else is its `$`":
    type Kind = enum kindA
    info "v", {s: "x", i: 3, u: 4'u8, f: 1.5, b: true, l: @["p", "q"],
               k: kindA, c: 'z', t: (1, 2)}
    let values = seen[0].values
    check values[0].value.kind == JString
    check values[1].value.kind == JInt
    check values[2].value == %4
    check values[3].value.kind == JFloat
    check values[3].value.getFloat == 1.5
    check values[4].value.kind == JBool
    check values[5].value == %*["p", "q"]
    check values[6].value == %"kindA"
    check values[7].value == %"z"
    check values[8].value == %"(1, 2)"
    check seen[0].message == "v"

  test "every argument is evaluated once, in order":
    var order: seq[string]
    proc note(name: string): string =
      order.add name
      name
    notice note("a"), x = note("b"), {y: note("c")}, note("d")
    check order == @["a", "b", "c", "d"]
    check seen[0].message == "abd"

  test "a label in brackets stays a label":
    warn "[ROUTER]", "skipped ", pages = 2
    check seen[0].label == "[ROUTER]"
    check seen[0].message == "skipped 2"

  test "a plain call has no values":
    notice "plain ", 1
    check seen[0].values.len == 0

suite "Where an entry comes from":
  setup:
    var seen: seq[LogEntry]
    let handler: LogHandler = proc (entry: LogEntry) {.gcsafe.} =
      {.cast(gcsafe).}: seen.add entry
    set_log_handler(handler, lvlDebug)

  teardown:
    set_log_handler(nil)

  test "it carries the id of the thread that logged":
    proc log_elsewhere() {.thread.} =
      notice "from a worker"
    var worker: Thread[void]
    notice "from here"
    createThread(worker, log_elsewhere)
    joinThread(worker)
    check seen.len == 2
    check seen[0].thread == getThreadId()
    check seen[1].thread != seen[0].thread

  test "and the workflows and the step it was logged in":
    enter_workflow("build")
    enter_workflow("load")
    let outer = enter_step("@yaml")
    notice "inside"
    leave_step(outer)
    notice "between steps"
    leave_workflow()
    leave_workflow()
    notice "outside"
    check seen[0].workflow == @["build", "load"]
    check seen[0].step == "@yaml"
    check seen[1].workflow == @["build", "load"]
    check seen[1].step == ""
    check seen[2].workflow.len == 0

  test "a worker thread is in no step":
    let outer = enter_step("@liquid")
    proc log_elsewhere() {.thread.} =
      notice "from a worker"
    var worker: Thread[void]
    createThread(worker, log_elsewhere)
    joinThread(worker)
    leave_step(outer)
    check seen[0].step == ""

suite "An entry of a build":
  test "names the workflows and the step, also after one has failed":
    let root = createTempDir("acc_log_entries", "")
    defer: removeDir(root)
    createDir(root / "content")
    writeFile(root / "content/site.yaml", "name: site\n")
    writeFile(root / "acc.yaml", """
manifest_version: v1
directories:
  content: content
  destination: public
workflows:
  - name: build
    workflows: [load]
  - name: load
    steps:
      - {module: '@yaml', glob: '**/*.yaml'}
      - {command: 'exit 3'}
""")
    var seen: seq[LogEntry]
    let handler: LogHandler = proc (entry: LogEntry) = seen.add entry
    let site = open_site(root, SiteOptions(on_log: handler, log_level: lvlInfo))
    defer: site.close()
    let built = site.build()
    check built.failed
    var running_yaml = false
    for entry in seen:
      if entry.message == "Running module: yaml":
        running_yaml = true
        check entry.workflow == @["build", "load"]
        check entry.step == "@yaml"
        check entry.values == @[(key: "module", value: %"yaml")]
      if entry.message.startsWith("Running command: "):
        check entry.values[0].key == "command"
    check running_yaml
    # Popped on the way out of the failed step and workflows.
    set_log_handler(handler)
    notice "after"
    set_log_handler(nil)
    check seen[^1].message == "after"
    check seen[^1].step == ""
    check seen[^1].workflow.len == 0

proc removeTimestamps(node: JsonNode) =
  if node.kind == JObject:
    if node.hasKey("timestamp"):
      node["timestamp"] = newJString("TIMESTAMP")
    for _, value in node:
      removeTimestamps(value)
  elif node.kind == JArray:
    for item in node:
      removeTimestamps(item)

suite "Logger":
  setup:
    logger = initLogger(@[])  # No outputs for quiet tests

  test "Structured log with sections":
    log_section "First section":
      log(lvlInfo, "First log entry")
      log(lvlInfo, "Second log entry")
      log_section "Nested section":
        log(lvlInfo, "First nested log entry")
    log_section "Second section":
      log(lvlInfo, "First log entry")
    log(lvlInfo, "Root log entry")

    let actual = getFullLog()
    removeTimestamps(actual)
    let expected = parseJson("""
      {
        "name": "root",
        "entries": [
          {
            "level": "lvlInfo",
            "message": "Root log entry",
            "timestamp": "TIMESTAMP",
            "metadata": {}
          }
        ],
        "subsections": [
          {
            "name": "First section",
            "entries": [
              {
                "level": "lvlInfo",
                "message": "First log entry",
                "timestamp": "TIMESTAMP",
                "metadata": {}
              },
              {
                "level": "lvlInfo",
                "message": "Second log entry",
                "timestamp": "TIMESTAMP",
                "metadata": {}
              }
            ],
            "subsections": [
              {
                "name": "Nested section",
                "entries": [
                  {
                    "level": "lvlInfo",
                    "message": "First nested log entry",
                    "timestamp": "TIMESTAMP",
                    "metadata": {}
                  }
                ],
                "subsections": [],
                "isOpen": false
              }
            ],
            "isOpen": false
          },
          {
            "name": "Second section",
            "entries": [
              {
                "level": "lvlInfo",
                "message": "First log entry",
                "timestamp": "TIMESTAMP",
                "metadata": {}
              }
            ],
            "subsections": [],
            "isOpen": false
          }
        ],
        "isOpen": true
      }
    """)
    assert actual == expected

  test "JSON file output":
    let tmpFile = getTempDir() / "test_logger.json"
    let jsonStream = newFileStream(tmpFile, fmWrite)
    logger = initLogger(@[
      OutputTarget(format: ofJson, stream: jsonStream, enabled: true)
    ])

    log(lvlInfo, "Test message")
    flushLog()

    # Close the stream so we can read the file
    jsonStream.close()
    # Closed above, so drop them from the global logger: an exit-time
    # flush into a closed stream is a segfault.
    logger = initLogger(newSeq[OutputTarget]())
    let content = readFile(tmpFile)
    let parsed = parseJson(content)
    assert parsed["name"].getStr == "root"
    assert parsed["entries"].len == 1
    assert parsed["entries"][0]["message"].getStr == "Test message"
    removeFile(tmpFile)

  test "HTML output":
    let tmpFile = getTempDir() / "test_logger.html"
    let htmlStream = newFileStream(tmpFile, fmWrite)
    logger = initLogger(@[
      OutputTarget(format: ofHtml, stream: htmlStream, enabled: true)
    ])

    log_section "Build":
      log(lvlInfo, "Compiling")
      log(lvlWarn, "Deprecated API")
    log(lvlError, "Failed")
    flushLog()

    htmlStream.close()
    # Closed above, so drop it from the global logger: an exit-time
    # flush into a closed stream is a segfault.
    logger = initLogger(newSeq[OutputTarget]())
    let content = readFile(tmpFile)
    assert content.contains("<!DOCTYPE html>")
    assert content.contains("Accelerate Build Report")
    assert content.contains("Compiling")
    assert content.contains("Deprecated API")
    assert content.contains("Failed")
    assert content.contains("level-warn")
    assert content.contains("level-error")
    removeFile(tmpFile)

  test "A shrinking render replaces the file, leaving no tail":
    # The whole log is rendered each flush and clearClosedSections
    # prunes closed sections, so a later flush can be shorter than an
    # earlier one. Rewinding alone would leave the longer write's tail.
    let tmpFile = getTempDir() / "test_logger_shrink.json"
    logger = initLogger(@[
      OutputTarget(format: ofJson, path: tmpFile, enabled: true)
    ])

    startSection("a long section name that makes the first render big")
    for n in 0 .. 40:
      log(lvlInfo, "padding entry " & $n)
    endSection()
    flushLog()
    let first = readFile(tmpFile).len

    # The closed section is pruned, so this render is much smaller.
    flushLog()
    let second = readFile(tmpFile)
    assert second.len < first
    discard parseJson(second)

    closeLogger()
    logger = initLogger(newSeq[OutputTarget]())
    removeFile(tmpFile)

  test "Flushing twice leaves one parsable document":
    let tmpFile = getTempDir() / "test_logger_twice.json"
    let jsonStream = newFileStream(tmpFile, fmWrite)
    logger = initLogger(@[
      OutputTarget(format: ofJson, stream: jsonStream, enabled: true)
    ])

    log(lvlInfo, "first")
    flushLog()
    log(lvlInfo, "second")
    flushLog()

    jsonStream.close()
    # Closed above, so drop it from the global logger: an exit-time
    # flush into a closed stream is a segfault.
    logger = initLogger(newSeq[OutputTarget]())
    # Appending would make this two JSON objects back to back, and
    # parseJson would reject the file.
    let parsed = parseJson(readFile(tmpFile))
    assert parsed["name"].getStr == "root"
    removeFile(tmpFile)

  test "Multiple outputs simultaneously":
    let jsonFile = getTempDir() / "test_multi.json"
    let htmlFile = getTempDir() / "test_multi.html"
    let jsonStream = newFileStream(jsonFile, fmWrite)
    let htmlStream = newFileStream(htmlFile, fmWrite)
    logger = initLogger(@[
      OutputTarget(format: ofJson, stream: jsonStream, enabled: true),
      OutputTarget(format: ofHtml, stream: htmlStream, enabled: true)
    ])

    log(lvlInfo, "Multi-output test")
    flushLog()

    jsonStream.close()
    htmlStream.close()
    # Closed above, so drop them from the global logger: an exit-time
    # flush into a closed stream is a segfault.
    logger = initLogger(newSeq[OutputTarget]())

    let jsonContent = parseJson(readFile(jsonFile))
    assert jsonContent["entries"][0]["message"].getStr == "Multi-output test"

    let htmlContent = readFile(htmlFile)
    assert htmlContent.contains("Multi-output test")

    removeFile(jsonFile)
    removeFile(htmlFile)
