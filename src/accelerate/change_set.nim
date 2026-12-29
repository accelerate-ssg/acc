## Change sets: what a build should consider changed. Finding that out is the
## business of whoever asks for the build.
##
## classify() turns a change set into a build decision, so that every build
## treats the same changes alike.

import std/[os, json, strutils, sequtils]

import ./config
import ./build_id
import ./types/render_state/file_list
import ./portable_path
import ./action/internal_functions/step_helpers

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

const partial_endings = [("@liquid", @[".html", ".liquid"]),
                         ("@mustache", @[".mustache"])]
  ## What each template engine reads as a partial from anywhere in the source
  ## directory, whether or not the step names a partial directory. These are
  ## source endings, not output ones: `about.html.liquid` ends in `.liquid`
  ## whatever the engine names its output.

proc loads_as_partial*(cfg: Config, relative: string): bool =
  ## Whether a template step can include this source file as a partial and
  ## no step that reads the source directory renders or copies it: such a file
  ## is a partial as much as one in a declared partial directory. A step
  ## without a glob reads every file, so none is a partial then.
  var loaded = false
  for workflow in cfg.workflows:
    for step in workflow.steps:
      if (step.module == "@copy" or partial_endings.anyIt(it[0] == step.module)) and
         relative.matches(step.glob()):
        return false
      for (module, endings) in partial_endings:
        if step.module == module and endings.anyIt(relative.endsWith(it)):
          loaded = true
  loaded

proc partial_keys*(cfg: Config, relative: string): seq[string] =
  ## The names a source file goes by as a Liquid partial, one per directory a
  ## @liquid step looks for partials in, as the keys pages record their use
  ## under. Every one is a name some page may have asked for, also when the
  ## file is new, so a page that included it while it was missing is among
  ## those that render again.
  if not (relative.endsWith(".html") or relative.endsWith(".liquid")): return
  let file = normalizedPath(cfg.directories.src / relative)
  for workflow in cfg.workflows:
    for step in workflow.steps:
      if step.module != "@liquid": continue
      var dirs = @[cfg.directories.src]
      if not step.extraConfig.isNil and step.extraConfig.hasKey("partial_directories"):
        for dir in step.extraConfig["partial_directories"]:
          dirs.add(cfg.directories.root / dir.getStr)
      for dir in dirs:
        let dir = normalizedPath(dir)
        if file.isRelativeTo(dir):
          let key = "@liquid:" & file.relative_to(dir)
          if key notin result: result.add(key)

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
      # Pages record the Liquid partials they use; Mustache's are not tracked.
      if (cfg.is_partial(relative) or cfg.loads_as_partial(relative)) and
         relative.endsWith(".mustache"):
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
      let relative = path.relative_to(src)
      if (cfg.is_partial(relative) or cfg.loads_as_partial(relative)) and
         relative.endsWith(".mustache"):
        return BuildDecision(full: true,
          reason: "partial removed: " & relative)
      result.removed_sources.add(relative)
    elif content != "" and path.isRelativeTo(content):
      result.removed_content.add(path)
    else:
      return BuildDecision(full: true,
        reason: "removed: " & path.extractFilename)
