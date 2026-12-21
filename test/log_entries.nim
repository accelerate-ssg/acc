## Tests for the logger: what importing it does, where entries go, and the
## files it can write.

import std/[json, os, streams, strutils, terminal, unittest]

# Read before anything below has had a chance to set the logger up.
import accelerate/logger as logging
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
