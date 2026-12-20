## How `acc build` finds out what changed:
##
##   git     the difference between a ref and the working tree, including
##           untracked files — the production build server's view, and
##           `acc build --using=git` locally
##   mtime   files newer than the previous build, whose time is in its cache
##
## The dev server has no strategy: its file watcher reports changes.

import std/[os, osproc, streams, strutils, times]

import ../accelerate/config
import ../accelerate/change_set

proc git(root: string, args: varargs[string]): tuple[output, errors: string, code: int] =
  ## execCmdEx reads its output line by line, and on Windows that stops at
  ## each NUL in git's -z output, which arrives as newlines instead.
  ## Warnings are kept out of the output, where they would read as paths.
  ## The per-file line-ending ones are switched off, being the only kind that
  ## comes in numbers and could fill the error pipe before it is read.
  let process = startProcess("git",
                             args = @["-C", root, "-c", "core.safecrlf=false"] & @args,
                             options = {poUsePath})
  defer: process.close()
  result.output = process.outputStream.readAll()
  result.errors = process.errorStream.readAll()
  result.code = process.waitForExit()

proc gitChangeSet*(directories: Directories, since: string = "HEAD"): ChangeSet =
  ## Everything git reports as different between `since` and the working
  ## tree, plus untracked files. Runs in the project root; a repository
  ## is required.
  let root = directories.root

  let (diffOut, diffErrors, diffCode) =
    git(root, "diff", "--relative", "--name-status", "-z", "-M", since)
  if diffCode != 0:
    raise newException(ValueError,
      "git diff against '" & since & "' failed in " & root & ": " & diffErrors.strip)

  var tokens = diffOut.split('\0')
  var i = 0
  while i < tokens.len:
    let status = tokens[i]
    if status.len == 0:
      inc i
      continue
    case status[0]
    of 'R', 'C':
      # Two paths follow: the old and the new name.
      if i + 2 < tokens.len:
        if status[0] == 'R':
          result.removed.add(root / tokens[i + 1])
        result.changed.add(root / tokens[i + 2])
      i += 3
    of 'D':
      if i + 1 < tokens.len:
        result.removed.add(root / tokens[i + 1])
      i += 2
    else:
      # A, M, T and friends: one path follows.
      if i + 1 < tokens.len:
        result.changed.add(root / tokens[i + 1])
      i += 2

  let (untrackedOut, _, untrackedCode) =
    git(root, "ls-files", "--others", "--exclude-standard", "-z")
  if untrackedCode == 0:
    for path in untrackedOut.split('\0'):
      if path.len > 0:
        result.changed.add(root / path)

proc mtimeChangeSet*(directories: Directories, since: Time,
                     loaded_content: seq[string] = @[]): ChangeSet =
  ## Files under src and content modified after `since`, and the content
  ## files the previous build loaded that no longer exist. A timestamp scan
  ## only finds files that do, so the removals come from `loaded_content`;
  ## removed templates are found by the route-set diff instead.
  for dir in [directories.src, directories.content]:
    if dir != "" and dir.dirExists:
      for path in walkDirRec(dir):
        if path.getLastModificationTime > since:
          result.changed.add(path)
  for path in loaded_content:
    if not path.fileExists:
      result.removed.add(path)

