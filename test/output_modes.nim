## Tests for writing output files: overwriting in place, and writing beside
## the target and renaming over it.

import std/[unittest, os, sequtils, sets, strutils, times]

import accelerate/config
import accelerate/state as state_module
import accelerate/output
import accelerate/action/internal_functions/copy

proc site_state(root: string, mode: OutputMode): State =
  result = State(config: Config(outputMode: mode), context: newContextStore())
  result.config.directories.root = root
  result.config.directories.src = root / "src"
  result.config.directories.destination = root / "public"
  result.config.directories.config = root / ".acc"

proc write_page(state: State, path, content: string) =
  ## Writes one page the way a build does: added, then written with the rest.
  state.add_page(path.relativePath(state.config.directories.destination), content)
  state.write_pages()

proc copy_file(state: State, source, path: string) =
  ## Copies one file the way @copy does, failing as a single copy would.
  var jobs = @[copy_job(source, path)]
  state.copy_outputs(jobs)
  if jobs[0].error.len > 0: raise newException(IOError, jobs[0].error)

proc leftovers(directory: string): seq[string] =
  walkDirRec(directory).toSeq.filterIt(it.endsWith(temporary_suffix))

proc share(path, other: string) =
  ## `other` becomes a hardlink to `path`, and the file read-only.
  createHardlink(path, other)
  setFilePermissions(path, {fpUserRead, fpGroupRead, fpOthersRead})

suite "Output modes":
  setup:
    let
      root = getTempDir() / "acc_output_modes_test"
      public = root / "public"
      page = public / "index.html"
      source = root / "src" / "site.css"
      asset = public / "site.css"
      released = root / "released"
    removeDir(root)
    createDir(root / "src")
    createDir(public)
    writeFile(source, "new css")

  teardown:
    removeDir(root)

  for mode in OutputMode:
    let name = $mode

    test name & " writes new files and replaces old ones":
      let state = site_state(root, mode)
      for content in ["first, which is longer", "second", ""]:
        state.write_page(page, content)
        check readFile(page) == content
      writeFile(asset, "old and longer css")
      state.copy_file(source, asset)
      check readFile(asset) == "new css"
      check leftovers(public).len == 0

    test name & " reports a failure and leaves no temporary file":
      let state = site_state(root, mode)
      # A directory in the way fails the rename, with the new file in place.
      createDir(page)
      createDir(asset)
      expect CatchableError: state.write_page(page, "page")
      expect CatchableError: state.copy_file(source, asset)
      expect CatchableError:
        state.copy_file(root / "src" / "gone.css", public / "gone.css")
      # Its directory cannot be made with a file in the way.
      writeFile(public / "missing", "")
      expect CatchableError:
        state.write_page(public / "missing" / "index.html", "page")
      check leftovers(public).len == 0
      check not fileExists(public / "gone.css")

    test name & " lets @copy skip what has not changed":
      let state = site_state(root, mode)
      let step = Step(module: "@copy")
      # Every run as in a build of its own.
      proc copied(): seq[string] =
        state.written_outputs.clear()
        state.produced_outputs.clear()
        copy.run(step, state)
        state.written_outputs.toSeq
      check copied() == @["site.css"]
      check copied().len == 0

      writeFile(source, "css v2!")
      setLastModificationTime(source, getTime() + initDuration(seconds = 5))
      check copied() == @["site.css"]
      check readFile(asset) == "css v2!"

  test "overwrite writes through to a hardlink":
    writeFile(page, "old")
    createHardlink(page, released)
    site_state(root, OutputOverwrite).write_page(page, "new")
    check readFile(released) == "new"

  test "rename replaces a read-only page and leaves the other link alone":
    writeFile(page, "old")
    share(page, released)
    site_state(root, OutputRename).write_page(page, "new")
    check readFile(page) == "new"
    check readFile(released) == "old"
    check leftovers(public).len == 0

  test "rename replaces a read-only asset and leaves the other link alone":
    writeFile(asset, "old")
    share(asset, released)
    site_state(root, OutputRename).copy_file(source, asset)
    check readFile(asset) == "new css"
    check readFile(released) == "old"
    check leftovers(public).len == 0

  test "a failed rename keeps the old output":
    writeFile(asset, "old")
    expect CatchableError:
      site_state(root, OutputRename).copy_file(root / "src" / "gone.css", asset)
    check readFile(asset) == "old"

  test "rename gets past a read-only file an interrupted build left":
    writeFile(page & temporary_suffix, "half")
    setFilePermissions(page & temporary_suffix, {fpUserRead})
    writeFile(asset & temporary_suffix, "half")
    setFilePermissions(asset & temporary_suffix, {fpUserRead})
    let state = site_state(root, OutputRename)
    state.write_page(page, "page")
    state.copy_file(source, asset)
    check readFile(page) == "page"
    check readFile(asset) == "new css"
    check leftovers(public).len == 0
