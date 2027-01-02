## Shell commands, for a `command:` step and a script's `exec`.

import std/[os, osproc, streams, strtabs]

import ./logger

type
  CommandSetup* = object
    ## What a site's commands are started with.
    env*: StringTableRef
      ## In place of the process's environment, which is left as it is:
      ## changing it, even for a moment, is seen by every thread.
    directory*: string
      ## Where they run, and what the paths of `readFile` and `writeFile` are
      ## relative to. The process's own directory when it is empty.
    own_streams*: bool
      ## They use the process's streams, as under the `acc` command, where
      ## they may ask for a password or draw a progress bar. Otherwise they
      ## have nothing to read and what they write goes to the log.

proc resolve*(setup: CommandSetup, path: string): string =
  if setup.directory == "" or path.isAbsolute: path
  else: setup.directory / path

proc elsewhere(setup: CommandSetup): bool =
  if setup.directory == "": return false
  try: setup.directory != getCurrentDir()
  except OSError: true  # the process's own directory is gone

proc placed(setup: CommandSetup, command: string): tuple[command, directory: string] =
  ## startProcess changes the directory of the whole process for a moment on
  ## some systems, and other threads would see that. So the shell does it.
  ## Windows starts programs without a shell, and in any directory.
  if not setup.elsewhere: (command, "")
  else:
    when defined(windows): (command, setup.directory)
    else: ("cd " & quoteShell(setup.directory) & " || exit 1\n" & command, "")

proc run_command*(command: string, setup = CommandSetup()): int =
  ## Run a command and answer its exit code.
  let (line, directory) = setup.placed(command)
  if setup.own_streams:
    if setup.env == nil and directory == "":
      return execCmd(line)
    let process = startProcess(line, workingDir = directory, env = setup.env,
                               options = {poEvalCommand, poParentStreams})
    defer: process.close()
    return process.waitForExit()

  let process = startProcess(line, workingDir = directory, env = setup.env,
                             options = {poEvalCommand, poStdErrToStdOut})
  defer: process.close()
  process.inputStream.close()
  var text = ""
  while process.outputStream.readLine(text):
    info line = text, {stream: "combined"}
  process.waitForExit()

proc command_output*(command: string, setup = CommandSetup()):
    tuple[output: string, exitCode: int] =
  let (line, directory) = setup.placed(command)
  execCmdEx(line, env = setup.env, workingDir = directory)
