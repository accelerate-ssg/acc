## Writes the site's output files, the one place that knows the output mode.
##
##   overwrite   writes the target itself. Fast, and the default under
##               `acc dev`, where nothing else shares the files.
##   rename      writes a new file beside the target and renames it over.
##               The target is never half written, and one that is read-only
##               or hardlinked elsewhere is replaced rather than written
##               through, so the other links keep their content.

##
## Pages are not written as they are rendered. The engines hand them over with
## `add_page`, `@postprocess` changes them in `state.pages`, and `write_pages`
## writes them all when the workflows are done, or before something that may
## look for them on disk.

import std/[cpuinfo, monotimes, os, sequtils, sets, strutils, tables, times, typedthreads]

import ./config
import ./logger
import ./state

const temporary_suffix* = ".tmp"

when defined(macosx):
  proc clonefile(src, dst: cstring, flags: uint32): cint
    {.importc, header: "<sys/clonefile.h>".}

proc copy_or_clone(source, destination: string) =
  ## On APFS this is a copy-on-write clone: a metadata operation that moves
  ## no data, so even a from-scratch copy of a large asset tree costs almost
  ## nothing. Falls back to a regular copy when cloning is unsupported (other
  ## filesystems, other platforms).
  when defined(macosx):
    if destination.file_exists:
      remove_file(destination)  # clonefile refuses to overwrite
    if clonefile(source.cstring, destination.cstring, 0) == 0:
      return
  copy_file(source, destination)

proc replace(temporary, path: string) =
  when defined(windows):
    # Windows does not rename over a read-only file. The attribute belongs to
    # the file and not the link, so other links lose it too; their content is
    # untouched.
    if path.file_exists:
      let permissions = path.get_file_permissions
      if fpUserWrite notin permissions:
        path.set_file_permissions(permissions + {fpUserWrite})
  move_file(temporary, path)

template through_temporary(path, temporary, write: untyped) =
  ## Runs `write`, which fills the file `temporary`, and renames that file to
  ## `path`. Whatever fails, the temporary file is gone and the error raised.
  ##
  ## With nothing at `path` yet, as in every first build, no reader can see it
  ## half written and there is no link to keep, so `write` fills `path` itself
  ## and a failed write removes what it left.
  if not path.file_exists and not path.symlink_exists:
    let temporary = path
    try:
      write
      # One an interrupted build left would otherwise stay there.
      discard try_remove_file(path & temporary_suffix)
    except CatchableError:
      discard try_remove_file(path)
      raise
  else:
    let temporary = path & temporary_suffix
    try:
      # One left by an interrupted build may be read-only.
      remove_file(temporary)
      write
      replace(temporary, path)
    except CatchableError:
      discard try_remove_file(temporary)
      raise

proc write_checked(path, content: string) =
  write_file(path, content)
  # write_file does not report what fails when the file is closed, which
  # is where a short page meets a full disk.
  if get_file_size(path) != content.len:
    raise newException(IOError, "could not write all of " & path)

proc write_with(mode: OutputMode, path, content: string) =
  case mode
  of OutputOverwrite:
    write_file(path, content)
  of OutputRename:
    through_temporary(path, temporary):
      write_checked(temporary, content)

proc copy_with(mode: OutputMode, source, path: string) =
  case mode
  of OutputOverwrite:
    copy_or_clone(source, path)
  of OutputRename:
    through_temporary(path, temporary):
      copy_or_clone(source, temporary)

# Writing and copying many files ------------------------------------------
#
# A build's files are independent of each other, and each one is mostly
# waiting on the filesystem, so they go out on several threads. The threads
# see only these jobs: plain strings, read where the build left them, and an
# error message each writes for its own job.

type
  OutputJob* = object
    path*: string         ## where the file goes
    source*: string       ## the file to copy there, or "" to write `content`
    content: ptr string
    error*: string        ## what failed, or "" when the file is there

  Worker = object
    jobs: ptr UncheckedArray[OutputJob]
    first, last: int
    mode: OutputMode

const
  jobs_per_thread = 16    ## fewer than this many files a thread is not worth it
  most_threads = 8

proc run_job(mode: OutputMode, job: var OutputJob) =
  if job.error.len > 0: return   # its directory could not be made
  try:
    {.cast(gcsafe).}:
      if job.source.len > 0: copy_with(mode, job.source, job.path)
      else: write_with(mode, job.path, job.content[])
  except CatchableError as e:
    job.error = e.msg

proc work(worker: Worker) {.thread.} =
  for i in worker.first ..< worker.last:
    run_job(worker.mode, worker.jobs[i])

proc run_jobs(mode: OutputMode, jobs: var seq[OutputJob]) =
  ## Every job, each ending with its file in place or its `error` set.
  var directories: Table[string, string]   # directory -> why it cannot be made
  for job in jobs.mitems:
    let directory = job.path.parent_dir
    if directory notin directories:
      directories[directory] = ""
      try:
        if not directory.dir_exists: create_dir(directory)
      except CatchableError as e:
        directories[directory] = e.msg
    if directories[directory].len > 0: job.error = directories[directory]
  let count = min(min(count_processors(), most_threads), jobs.len div jobs_per_thread)
  if count <= 1:
    for job in jobs.mitems: run_job(mode, job)
    return
  var threads = newSeq[Thread[Worker]](count)
  let base = cast[ptr UncheckedArray[OutputJob]](jobs[0].addr)
  for i in 0 ..< count:
    let
      first = jobs.len * i div count
      last = jobs.len * (i + 1) div count
    create_thread(threads[i], work, Worker(jobs: base, first: first, last: last, mode: mode))
  join_threads(threads)

proc copy_outputs*(state: State, jobs: var seq[OutputJob]) =
  ## Copy each job's `source` to its `path`, creating directories as needed.
  ## A copy that fails leaves the job's `error` set; the others still happen.
  let start = getMonoTime()
  run_jobs(state.config.outputMode, jobs)
  if jobs.len > 0:
    notice {event: "files_copied", files: jobs.len,
            failed: jobs.countIt(it.error.len > 0),
            mode: $state.config.outputMode,
            duration_ms: (getMonoTime() - start).inMilliseconds.int}

proc copy_job*(source, path: string): OutputJob =
  OutputJob(source: source, path: path)

proc add_page*(state: State, output: string, html: sink string) =
  ## A finished page, for `write_pages` to write. It takes the place of one
  ## that another step rendered to the same path.
  ##
  ## A string that was added to has room for more, up to as much again. All the
  ## pages of a build are held at once, so each is kept without that.
  if html.capacity > html.len + html.len div 8:
    var exact = newStringOfCap(html.len)
    exact.add(html)
    state.pages[output] = exact
  else:
    state.pages[output] = html
  state.produced_outputs.incl(output)

proc write_pages*(state: State) =
  ## Write the pages that are waiting. One that cannot be written does not keep
  ## the others from it, but the build fails with the names of those that could
  ## not. Nothing is waiting afterwards, whatever happened.
  var
    pages = move(state.pages)
    failed: seq[string]
    outputs: seq[string]
    jobs: seq[OutputJob]
  state.pages = initOrderedTable[string, string]()
  for output, html in pages.mpairs:
    outputs.add(output)
    jobs.add(OutputJob(path: state.output_path(output), content: html.addr))
  let start = getMonoTime()
  run_jobs(state.config.outputMode, jobs)
  if jobs.len > 0:
    notice {event: "pages_written", pages: jobs.len,
            failed: jobs.countIt(it.error.len > 0),
            mode: $state.config.outputMode,
            duration_ms: (getMonoTime() - start).inMilliseconds.int}
  for i, job in jobs:
    if job.error.len == 0:
      state.written_outputs.incl(outputs[i])
    else:
      error "Failed writing ", page = outputs[i], ": ", error = job.error
      failed.add(outputs[i])
      state.failures.add(BuildFailure(page: outputs[i], message: job.error))
  if failed.len > 0:
    raise newException(IOError, $failed.len & " page(s) could not be written: " &
      failed.join(", "))
