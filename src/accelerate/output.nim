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

import std/[os, sets, strutils, tables]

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
  let temporary = path & temporary_suffix
  try:
    # One left by an interrupted build may be read-only.
    remove_file(temporary)
    write
    replace(temporary, path)
  except CatchableError:
    discard try_remove_file(temporary)
    raise

proc write_output*(state: State, path, content: string) =
  case state.config.outputMode
  of OutputOverwrite:
    write_file(path, content)
  of OutputRename:
    through_temporary(path, temporary):
      write_file(temporary, content)
      # write_file does not report what fails when the file is closed, which
      # is where a short page meets a full disk.
      if get_file_size(temporary) != content.len:
        raise newException(IOError, "could not write all of " & temporary)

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
  state.pages = initOrderedTable[string, string]()
  for output, html in pages.mpairs:
    let path = state.output_path(output)
    try:
      if not path.parentDir.dirExists: createDir(path.parentDir)
      state.write_output(path, html)
      state.written_outputs.incl(output)
    except CatchableError as e:
      error "Failed writing ", output, ": ", e.msg
      failed.add(output)
      state.failures.add(BuildFailure(page: output, message: e.msg))
  if failed.len > 0:
    raise newException(IOError, $failed.len & " page(s) could not be written: " &
      failed.join(", "))

proc copy_output*(state: State, source, path: string) =
  case state.config.outputMode
  of OutputOverwrite:
    copy_or_clone(source, path)
  of OutputRename:
    through_temporary(path, temporary):
      copy_or_clone(source, temporary)
