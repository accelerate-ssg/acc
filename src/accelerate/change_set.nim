## Change sets: what a build should consider changed. Finding that out is the
## business of whoever asks for the build.
##
## classify() turns a change set into a build decision, so that every build
## treats the same changes alike.

import std/os

import ./config
import ./build_id
import ./types/render_state/file_list
import ./portable_path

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
