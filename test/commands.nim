## Commands and scripts of a site whose directory is not the process's: where
## they run, what they are given, and where their output goes.

import std/[json, os, strtabs, strutils, tempfiles, unittest]

import accelerate/logger as logging
import accelerate/run_command
import accelerate/script/engine

# Windows starts a command without a shell, and these are its shell's.
const shell = when defined(windows): "cmd /c " else: ""

suite "Commands":
  setup:
    let
      dir = createTempDir("acc commands 'å", "").expandFilename
      before = getCurrentDir()
      setup = CommandSetup(directory: dir)
    var log: seq[string]
    set_log_handler(proc (entry: LogEntry) = log.add(entry.message))

  teardown:
    set_log_handler(nil)
    check getCurrentDir() == before
    removeDir(dir)

  test "run in the site's directory, with their output in the log":
    writeFile(dir / "here.txt", "first\nsecond\n")
    let list = when defined(windows): "cmd /c type here.txt" else: "cat here.txt; echo oops >&2"
    check run_command(list, setup) == 0
    check log[0 .. 1] == @["first", "second"]
    when not defined(windows): check log[2 .. ^1] == @["oops"]

  test "answer their exit code":
    check run_command(shell & "exit 3", setup) == 3
    check run_command(shell & "exit 3", CommandSetup(directory: dir, own_streams: true)) == 3
    check command_output(shell & "exit 3", setup).exitCode == 3

  when not defined(windows):
    test "have nothing to read":
      check run_command("cat", setup) == 0

    test "see the environment they are given and no other":
      let env = {"PATH": getEnv("PATH"), "ACC_COMMAND": "x y"}.newStringTable
      check command_output("echo $ACC_COMMAND$HOME; pwd",
        CommandSetup(directory: dir, env: env)).output == "x y\n" & dir & "\n"

    test "do not run when the directory is gone":
      let gone = CommandSetup(directory: dir / "gone")
      check run_command("touch " & quoteShell(dir / "ran"), gone) != 0
      check not fileExists(dir / "ran")

  test "a script's paths and commands start there too":
    let engine = new_engine()
    defer: engine.close()
    check engine.run_script("s.js", """
      writeFile("deep/f.txt", "hej");
      readFile("deep/f.txt") + readFile("""" & (dir / "deep/f.txt").replace("\\", "\\\\") &
      "\")", nil, setup) == %"hejhej"
    check readFile(dir / "deep" / "f.txt") == "hej"
    when not defined(windows):
      check engine.run_script("s.js", "exec('cat deep/f.txt') + execOutput('pwd').output",
                              nil, setup) == %("0" & dir & "\n")
      check log == @["hej"]
