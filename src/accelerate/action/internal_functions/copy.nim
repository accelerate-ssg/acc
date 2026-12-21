import std/[os, times, sets, sequtils, tables]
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

  for absolute_path in walk_dir_rec( source_directory ):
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
        continue

      if not destination_path.parent_dir.dir_exists():
        destination_path.parent_dir.create_dir()

      state.copy_output(absolute_path, destination_path)
      # A copied asset is an output like a rendered page, so it belongs in
      # the build manifest. Recorded after the skip above, which means the
      # manifest stays a delta: an asset that did not need copying is not
      # one a deploy needs to transfer.
      state.written_outputs.incl(relative_path)
      state.produced_outputs.incl(relative_path)
      state.pages.del(relative_path)

  # The same route-set diff render_filter does for pages, which copied assets
  # never got: this loop only ever visits files that still exist, and a build
  # does not clean the destination first, so a deleted asset stayed on disk
  # and stayed deployed — the serving image is built from the whole
  # directory — while being absent from removed_outputs.
  for (source, output) in state.context.previous_outputs:
    # What this build has produced is not stale, whichever step did it.
    if not source.matches(glob) or output in present or
       output in state.produced_outputs:
      continue
    let stale = state.output_path(output)
    if stale.fileExists:
      removeFile(stale)
      notice "Removed asset: ", output
    state.removed_outputs.add(output)
