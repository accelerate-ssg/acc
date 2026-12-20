## Shell commands, for a `command:` step and a script's `exec`.

import std/[osproc, strtabs]

proc run_command*(command: string, env: StringTableRef = nil): int =
  ## Run a command on the process's own streams and answer its exit code.
  ## With `env` it gets that environment and not the process's, which is
  ## left as it is: changing it, even for a moment, is seen by every thread.
  if env == nil:
    return execCmd(command)
  let process = startProcess(command, env = env,
                             options = {poEvalCommand, poParentStreams})
  defer: process.close()
  process.waitForExit()
