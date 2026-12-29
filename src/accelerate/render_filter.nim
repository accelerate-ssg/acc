## Decides which pages an engine renders in a selective build.
##
## Selective builds route everything and render little: the route
## calculation is cheap and is what reveals pages that appeared or
## disappeared, while rendering is what costs. The filter is computed at
## an engine step — after this build's loaders have recorded what the
## changed content files actually rewrote, so the invalidation query
## describes this reload's diff, not the previous one.
##
## Sources of pages to render:
##
##   changed templates      every page they expand to
##   changed content        the consumers invalidated by the files'
##                          loaders: "@page" consumers by output path,
##                          the pages of "@script" consumers, and whole
##                          engines whose "@step" consumer is
##                          stale (an engine that still reads the whole
##                          context cannot be narrowed)
##   content paths          static pages that found no mapping at their
##                          path, or an index none at its directory, and
##                          now have one (`change_content_paths`); a page
##                          that found one reads the path like any value
##   route-set diff        pages that did not exist in the previous
##                          build; pages that ceased to exist have their
##                          output unlinked
##
## With no previous build to narrow against, everything renders.

import std/[sets, os, strutils, tables, algorithm, sequtils]
import ./portable_path

import ./logger
import ./config
import ./state as state_module
import arena_context_store
import ./action/internal_functions/step_helpers
import ./plugins/git_filter
import ./change_set

proc add_stale(state: State, stale: HashSet[uint32]) =
  ## Render the pages of these consumers.
  for id in stale:
    let label = state.context.consumer_label(id)
    if label.startsWith("@page "):
      state.render_filter.pages.incl(label[6 .. ^1])
    elif label.startsWith("@step "):
      state.render_filter.modules_all.incl(label[6 .. ^1])
    else:
      # A script that read what changed while working on a page. The page is
      # rendered again and so processed again, from a clean start.
      let (script, output) = parse_script_label(label)
      if output != "":
        debug "Stale: ", output, ", for what ", script, " read"
        state.render_filter.pages.incl(output)
    # "@router" staleness is covered by the route-set diff; "@load" and
    # "@file" consumers are writers, not pages.

proc add_written_by*(state: State, label: string) =
  ## Render the pages that read what this consumer has written.
  if not state.context.known_consumer(label): return
  let stale = state.context.arena.invalidatedBy(state.context.consumer(label))
  if stale.len > 0: state.context_changed = true
  if not state.render_filter.all: state.add_stale(stale)

proc settle_context*(state: State) =
  ## A build that loads only changed content has loaded it, converted its
  ## Markdown and run the scripts. Compare the result with what the last build
  ## had there, and render the pages that read what differs.
  if not state.context.sets_aside: return
  const label = "@context"
  discard state.context.track(label)
  try: state.context.put_back()
  finally: state.context.untrack()
  state.add_written_by(label)

proc compute_stale*(state: State) =
  ## The invalidation half, once per build.
  if state.render_filter_ready:
    return
  state.render_filter_ready = true
  state.render_filter.pages.incl(state.unfinished.pages)
  state.render_filter.modules_all.incl(state.unfinished.modules)

  if state.changed_content.len > 0 and not state.has_previous_build:
    notice "No previous build to narrow against; rendering everything."
    state.render_filter.all = true
    return

  # The consumers that wrote what changed: the loaders of the changed content,
  # and those of the files whose shas pages read through git_object_id. Those
  # files are resolved again first, so that a changed sha is written by the
  # file's consumer. Then one query for all of them, which answers what one
  # per consumer would.
  var writers = initHashSet[uint32]()
  for path in state.changed_content:
    let label = "@load " & path
    if state.context.known_consumer(label):
      writers.incl(state.context.consumer(label))

  var files: seq[string] = @[]
  for path in state.changed_sources & state.removed_sources:
    files.add(normalizedPath(state.config.directories.src / path))
  for path in state.changed_content:
    files.add(normalizedPath(path))
  state.context.refresh_git_files(files)
  for path in files:
    let label = file_label(path)
    if state.context.known_consumer(label):
      writers.incl(state.context.consumer(label))

  var stale = initHashSet[uint32]()
  if writers.len > 0:
    stale.incl(state.context.arena.invalidatedBy(writers))

  # Pages that asked for a partial a changed, new or removed file can stand for.
  var keys: seq[string]
  for path in state.changed_sources & state.removed_sources:
    keys.add(state.config.partial_keys(path))
  stale.incl(state.context.change_partials(keys))

  # Static pages that found no content at their path, or an index none in its
  # directory, where there is some now.
  stale.incl(state.context.change_content_paths())

  state.add_stale(stale)

proc ensure_render_filter*(state: State, step: Step) =
  ## Prepare the filter for an engine step: the build-wide stale set,
  ## this step's pages from changed templates, and the route-set diff
  ## against the previous build restricted to this step's templates.
  state.compute_stale()

  let step_glob = step.glob()
  var matching: Table[string, bool]
  proc of_this_step(source: string): bool =
    # One answer per file, since a template can have many pages.
    if source notin matching: matching[source] = source.matches(step_glob)
    matching[source]

  # Changed templates render all their pages.
  if state.changed_sources.len > 0:
    for item in state.render_state:
      if item.source_path in state.changed_sources:
        state.render_filter.pages.incl(item.output_path)

  # Route-set diff: compare this step's pages with the previous build's.
  # Runs for full builds too, so a deleted template's pages get unlinked.
  if state.context.previous_outputs.len > 0:
    var now = initHashSet[string]()
    for item in state.render_state:
      if item.source_path.of_this_step:
        now.incl(item.output_path)

    var before = initHashSet[string]()
    for (source, output) in state.context.previous_outputs:
      if source.of_this_step:
        before.incl(output)

    var added, removed: seq[string]
    for output in now:
      if output notin before:
        added.add(output)
    for output in before:
      # Another step may have taken over the path, in this build already.
      if output notin now and output notin state.produced_outputs:
        removed.add(output)
    added.sort()
    removed.sort()

    if added.len > 0:
      notice "New page(s): ", added.join(", ")
      for output in added:
        state.render_filter.pages.incl(output)

    for output in removed:
      let path = state.output_path(output)
      if path.fileExists:
        removeFile(path)
        notice "Removed page: ", output
      state.removed_outputs.add(output)

  if not state.render_filter.all and
     (state.changed_content.len > 0 or state.context_changed):
    var pages = toSeq(state.render_filter.pages)
    pages.sort()
    if step.module in state.render_filter.modules_all:
      notice "Rendering every ", step.module, " page: its step reads the whole context."
    else:
      notice "Rendering ", $pages.len, " page(s) for this change"
      debug "Pages: ", pages.join(", ")
