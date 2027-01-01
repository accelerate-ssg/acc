## The entries a build logs: start and end records that balance, with the
## workflow and step on each, and values that keep their type. And entries
## without text, which a handler gets and the terminal does not.

import std/[json, os, strutils, tempfiles, unittest]
when not defined(windows): import std/posix

import accelerate/logger as logging
import accelerate as library

proc value(entry: LogEntry, key: string): JsonNode =
  for (k, v) in entry.values:
    if k == key: return v

proc event(entry: LogEntry): string =
  let v = entry.value("event")
  if v != nil and v.kind == JString: v.getStr else: ""

proc events(seen: seq[LogEntry], name: string): seq[LogEntry] =
  for entry in seen:
    if entry.event == name: result.add entry

proc write_site(root, workflows: string) =
  createDir(root / "content")
  createDir(root / "src")
  writeFile(root / "content/site.yaml", "name: site\n")
  writeFile(root / "src/index.liquid", "<p>{{ site.name }}</p>\n")
  writeFile(root / "acc.yaml", """
manifest_version: v1
directories:
  src: src
  content: content
  destination: public
  work: .acc/work
workflows:
""" & workflows)

proc build_site(workflows: string): tuple[built: BuildResult, seen: seq[LogEntry]] =
  let root = createTempDir("acc_log_events", "")
  defer: removeDir(root)
  write_site(root, workflows)
  var seen: seq[LogEntry]
  let handler: LogHandler = proc (entry: LogEntry) = seen.add entry
  let site = open_site(root, SiteOptions(on_log: handler, log_level: lvlInfo))
  defer: site.close()
  result.built = site.build()
  result.seen = seen

proc check_balanced(seen: seq[LogEntry]) =
  ## Every start has its end, in the same workflows and step, nested.
  var open: seq[LogEntry]
  for entry in seen:
    let event = entry.event
    if event.endsWith("_start"):
      open.add entry
    elif event.endsWith("_end"):
      check open.len > 0
      if open.len == 0: return
      let start = open.pop
      check start.event == event[0 ..< ^4] & "_start"
      check start.workflow == entry.workflow
      check start.step == entry.step
      check entry.value("duration_ms").kind == JInt
  check open.len == 0

const good = """
  - name: build
    workflows: [load, render, skipped, tolerant]
  - name: load
    steps:
      - {module: '@yaml', glob: '**/*.yaml'}
  - name: render
    steps:
      - {module: '@liquid', glob: '**/*.liquid'}
  - name: skipped
    if: "$ACC_LOG_EVENTS_NEVER == yes"
    steps:
      - {command: 'exit 0'}
  - name: tolerant
    steps:
      - {command: 'exit 2', on_failure: continue}
      - {module: '@nothing', on_failure: continue}
"""

suite "A build's start and end records":
  let (built, seen) = build_site(good)

  test "balance, with the workflow and step on each":
    check not built.failed
    check_balanced(seen)
    # Only the engines, registered as the site is opened, come first.
    check seen.events("build_start").len == 1
    for entry in seen:
      if entry.event != "":
        check entry.event == "build_start"
        break
    check seen[^1].event == "build_end"
    check seen.events("workflow_start").len == 5
    check seen.events("step_start").len == 4

  test "a step names its kind and what it runs":
    let starts = seen.events("step_start")
    check starts[0].value("kind") == %"module"
    check starts[0].value("module") == %"yaml"
    check starts[0].step == "@yaml"
    check starts[0].workflow == @["build", "load"]
    check starts[0].message == "Running module: yaml"
    check starts[2].value("kind") == %"command"
    check starts[2].value("command") == %"exit 2"

  test "a workflow starts on its own line":
    let start = seen.events("workflow_start")[1]
    check start.message == "  Workflow: load"
    check start.value("workflow") == %"load"
    check start.value("depth") == %1

  test "a workflow whose condition is not met is skipped, with a reason":
    var found = false
    for entry in seen.events("workflow_end"):
      if entry.workflow == @["build", "skipped"]:
        found = true
        check entry.value("status") == %"skipped"
        check entry.value("reason") == %"condition not met"
    check found

  test "a failure that on_failure: continue lets pass is continued":
    let ends = seen.events("step_end")
    check ends[2].value("status") == %"continued"
    check "exit code 2" in ends[2].value("error").getStr
    check ends[3].value("status") == %"continued"
    check "Unknown module" in ends[3].value("error").getStr
    check ends[0].value("status") == %"ok"
    check ends[0].value("error") == nil

  test "the build ends ok, with numbers as numbers":
    let last = seen[^1]
    check last.value("status") == %"ok"
    check last.value("pages") == %1
    check last.value("removed") == %0
    check last.value("full") == %true
    check seen.events("build_scope")[0].value("scope") == %"full"

  test "each module says what it did":
    var modules: seq[string]
    for entry in seen.events("step_result"):
      modules.add entry.value("module").getStr
      if modules[^1] == "yaml": check entry.value("files") == %1
      if modules[^1] == "liquid": check entry.value("pages") == %1
    check modules == @["yaml", "liquid"]
    check seen.events("pages_written")[0].value("pages") == %1

  test "the entries without text are marked as such":
    for entry in seen:
      if entry.message == "":
        check not entry.has_text
    check not seen.events("build_start")[0].has_text
    check seen.events("step_start")[0].has_text

suite "A failing build":
  let (built, seen) = build_site("""
  - name: build
    workflows: [load]
  - name: load
    steps:
      - {module: '@yaml', glob: '**/*.yaml'}
      - {command: 'exit 3'}
      - {command: 'exit 0'}
""")

  test "ends its step, its workflows and itself as failed":
    check built.failed
    check_balanced(seen)
    let ends = seen.events("step_end")
    check ends.len == 2
    check ends[1].value("status") == %"failed"
    check "exit code 3" in ends[1].value("error").getStr
    for entry in seen.events("workflow_end"):
      check entry.value("status") == %"failed"
    let last = seen[^1]
    check last.event == "build_end"
    check last.value("status") == %"failed"
    check last.value("failures").len == 1
    check last.value("failures")[0]["step"] == %"exit 3"
    check "exit code 3" in last.value("failures")[0]["error"].getStr

  test "a page that fails is an error of its own":
    let root = createTempDir("acc_log_events", "")
    defer: removeDir(root)
    write_site(root, """
  - name: build
    steps:
      - {module: '@liquid', glob: '**/*.liquid'}
""")
    writeFile(root / "src/broken.liquid", "{{ 'no/such/file' | git_object_id }}\n")
    var seen: seq[LogEntry]
    let handler: LogHandler = proc (entry: LogEntry) = seen.add entry
    let site = open_site(root, SiteOptions(on_log: handler, log_level: lvlInfo))
    defer: site.close()
    check site.build().failed
    var found = false
    for entry in seen:
      if entry.level == lvlError and entry.value("page") == %"broken.html":
        found = true
        check entry.value("template") == %"broken.liquid"
        check entry.value("error").getStr != ""
    check found
    check seen[^1].value("failures")[0]["page"] == %"broken.html"

when not defined(windows):
  proc terminal_output(body: proc ()): string =
    ## What `body` writes to stdout, with the logger on the terminal.
    let path = genTempPath("acc_log_events", ".txt")
    flushFile(stdout)
    let saved = dup(STDOUT_FILENO)
    let file = open(path, fmWrite)
    discard dup2(getFileHandle(file), STDOUT_FILENO)
    try:
      body()
      flushFile(stdout)
    finally:
      discard dup2(saved, STDOUT_FILENO)
      discard close(saved)
      file.close()
    result = readFile(path)
    removeFile(path)

  suite "An entry without text":
    test "is not on the terminal and reaches the handler":
      var seen: seq[LogEntry]
      let handler: LogHandler = proc (entry: LogEntry) = seen.add entry
      init_logger()
      set_log_handler(handler, lvlInfo)
      let printed = terminal_output(proc () =
        notice {event: "quiet", pages: 2}
        info "", ""
        info "loud")
      set_log_handler(nil)
      set_log_level(lvlNone)
      check "loud" in printed
      check "quiet" notin printed
      # The empty line of a command's output is still a line.
      check printed.count("\n") == 2
      check seen.len == 3
      check not seen[0].has_text
      check seen[0].value("pages") == %2
      check seen[1].has_text
      check seen[1].message == ""
