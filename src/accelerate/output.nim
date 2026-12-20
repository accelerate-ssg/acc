## Writes the site's output files, the one place that knows the output mode.
##
##   overwrite   writes the target itself. Fast, and the default under
##               `acc dev`, where nothing else shares the files.
##   rename      writes a new file beside the target and renames it over.
##               The target is never half written, and one that is read-only
##               or hardlinked elsewhere is replaced rather than written
##               through, so the other links keep their content.

import std/os

import ./config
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

proc copy_output*(state: State, source, path: string) =
  case state.config.outputMode
  of OutputOverwrite:
    copy_or_clone(source, path)
  of OutputRename:
    through_temporary(path, temporary):
      copy_or_clone(source, temporary)
