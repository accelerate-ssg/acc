import std/[os, times, sets, sequtils, strutils, tables]
import ../../portable_path

import ../../logger

import ../../state as state_module
import ../../config
import ../../output
import ./step_helpers
import ../../types/render_state/file_list

proc run*(step: Step, state: State) =
  let
    glob = step.glob()
    source_directory = state.config.directories.src
    destination_directory = state.config.directories.destination
    blacklist = init_blacklist(source_directory, destination_directory,
                               state.config.directories.config)

  # The assets that should exist after this step, whether or not it had to
  # write them. This is the route set the next build diffs against, which is
  # a different question from written_outputs below: that is what this build
  # actually transferred.
  var present: HashSet[string]
  # The copies to make, made together once the files are known.
  var
    jobs: seq[OutputJob]
    copied: seq[string]

  proc consider(absolute_path: string) =
    let
        relative_path = absolute_path.relative_to( source_directory )
        destination_path = state.output_path(relative_path)

    if relative_path.matches(glob) and
       not blacklist.anyIt(relative_path.matches(it)):
      present.incl(relative_path)
      state.routed_outputs.add((relative_path, relative_path))
      # Skip files already copied and unchanged since: same size and the
      # copy is at least as new as the source. On an asset-heavy site
      # this turns a rebuild's copy step from megabytes into nothing. Not when
      # another step has rendered a page to the same path, since the last one
      # wins.
      if relative_path notin state.produced_outputs and
         destination_path.file_exists and
         get_file_size(destination_path) == get_file_size(absolute_path) and
         destination_path.get_last_modification_time >= absolute_path.get_last_modification_time:
        return

      jobs.add(copy_job(absolute_path, destination_path))
      copied.add(relative_path)

  if state.has_previous_build and not state.render_filter.all:
    # The build continues from the one whose output is there, and knows what
    # changed since: only those files can need copying. The others are where
    # that build put them, so walking the source directory and looking at
    # each copy would find nothing more.
    for (source, output) in state.context.previous_outputs:
      if source == output and source.matches(glob) and
         source notin state.changed_sources and
         source notin state.removed_sources:
        if output in state.produced_outputs:
          # A page of this build is there now; the copy is to win, as it would.
          consider(source_directory / source)
        else:
          present.incl(source)
          state.routed_outputs.add((source, output))
    for relative in state.changed_sources:
      consider(source_directory / relative)
  else:
    for absolute_path in walk_dir_rec( source_directory ):
      consider(absolute_path)

  state.copy_outputs(jobs)
  var failed: seq[string]
  for i, relative_path in copied:
    if jobs[i].error.len > 0:
      error "Failed copying ", file = relative_path, ": ", error = jobs[i].error
      failed.add(relative_path)
      continue
    # A copied asset is an output like a rendered page, so it belongs in
    # the build manifest. Recorded after the skip above, which means the
    # manifest stays a delta: an asset that did not need copying is not
    # one a deploy needs to transfer.
    state.written_outputs.incl(relative_path)
    state.produced_outputs.incl(relative_path)
    state.pages.del(relative_path)
  if failed.len > 0:
    raise newException(IOError, $failed.len & " asset(s) could not be copied: " &
      failed.join(", "))

  # The same route-set diff render_filter does for pages, which copied assets
  # never got: this loop only ever visits files that still exist, and a build
  # does not clean the destination first, so a deleted asset stayed on disk
  # and stayed deployed — the serving image is built from the whole
  # directory — while being absent from removed_outputs.
  var removed = 0
  for (source, output) in state.context.previous_outputs:
    # What this build has produced is not stale, whichever step did it.
    if not source.matches(glob) or output in present or
       output in state.produced_outputs:
      continue
    let stale = state.output_path(output)
    if stale.fileExists:
      removeFile(stale)
      notice "Removed asset: ", output = output
    state.removed_outputs.add(output)
    inc removed
  notice {event: "step_result", module: "copy", files: copied.len,
          removed: removed}
