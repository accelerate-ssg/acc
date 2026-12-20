## Change sets: what a build should consider changed, and where such
## knowledge comes from.
##
## The build stage itself is source-agnostic — it processes the files the
## caller names. The strategies here are the callers' ways of finding out:
##
##   full    everything under the source tree; no baseline needed
##   git     the difference between a ref and the working tree, including
##           untracked files — the production build server's view, and
##           `acc build --using=git` locally
##   mtime   files newer than a timestamp — meaningful once a build can
##           load persisted state carrying the previous build's stamp
##
## The dev server is not a strategy: its file watcher pushes events, from
## which it assembles ChangeSets directly.
##
## classify() turns a change set into a build decision, shared by every
## consumer so CLI builds and dev rebuilds treat changes identically.

import std/[os, osproc, streams, strutils, times]

import logger
import config
import build_id
import types/render_state/file_list
import portable_path

type
  ChangeSet* = object
    ## Paths are absolute. `full` means there is no usable baseline and
    ## everything should be processed.
    full*: bool
    changed*: seq[string]
    removed*: seq[string]

  BuildDecision* = object
    ## What a change set means for a build.
    full*: bool
      ## Render everything: a config or partial change — anything whose
      ## effect the dependency tracking cannot see.
    reason*: string
      ## Why everything, when full is set.
    sources*: seq[string]
      ## Changed templates, source-relative: all their pages render.
    content*: seq[string]
      ## Changed content files, absolute: their loaders' write records
      ## decide which pages render.
    removed_content*: seq[string]
      ## Removed content files, absolute: unloaded before the build so
      ## their readers invalidate like any other change.
    removed_sources*: seq[string]
      ## Removed templates, source-relative: their pages vanish from the
      ## route set, and route-set diffing unlinks the outputs.

proc fullChangeSet*(): ChangeSet =
  ChangeSet(full: true)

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

proc gitChangeSet*(cfg: Config, since: string = "HEAD"): ChangeSet =
  ## Everything git reports as different between `since` and the working
  ## tree, plus untracked files. Runs in the project root; a repository
  ## is required.
  let root = cfg.directories.root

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

proc mtimeChangeSet*(cfg: Config, since: Time,
                     loaded_content: seq[string] = @[]): ChangeSet =
  ## Files under src and content modified after `since`, and the content
  ## files the previous build loaded that no longer exist. A timestamp scan
  ## only finds files that do, so the removals come from `loaded_content`;
  ## removed templates are found by the route-set diff instead.
  for dir in [cfg.directories.src, cfg.directories.content]:
    if dir != "" and dir.dirExists:
      for path in walkDirRec(dir):
        if path.getLastModificationTime > since:
          result.changed.add(path)
  for path in loaded_content:
    if not path.fileExists:
      result.removed.add(path)

proc classify*(cfg: Config, change_set: ChangeSet): BuildDecision =
  ## Decide what a change set means. Template and content changes are
  ## selective — the render filter narrows them to pages. Only changes
  ## the dependency tracking cannot see (partials, config, anything else
  ## in the project) render everything. The build id is acc's own file
  ## and counts as no change at all.
  if change_set.full:
    return BuildDecision(full: true, reason: "full build requested")

  if change_set.changed.len == 0 and change_set.removed.len == 0:
    return BuildDecision(full: false)

  let
    src = cfg.directories.src
    content = cfg.directories.content

  for path in change_set.changed:
    if cfg.is_build_id(path): continue
    if src != "" and path.isRelativeTo(src):
      let relative = path.relative_to(src)
      if cfg.is_partial(relative):
        return BuildDecision(full: true,
          reason: "partial changed: " & relative)
      result.sources.add(relative)
    elif content != "" and path.isRelativeTo(content):
      result.content.add(path)
    else:
      # Config, scripts, or anything else in the project.
      return BuildDecision(full: true,
        reason: "project file changed: " & path.extractFilename)

  for path in change_set.removed:
    if cfg.is_build_id(path): continue
    if src != "" and path.isRelativeTo(src):
      result.removed_sources.add(path.relative_to(src))
    elif content != "" and path.isRelativeTo(content):
      result.removed_content.add(path)
    else:
      return BuildDecision(full: true,
        reason: "removed: " & path.extractFilename)
