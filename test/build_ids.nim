## Tests for the build id that ties the context cache to the output directory
## it describes. Each `start` stands for a new acc process.

import std/[unittest, os, osproc, options, strutils, times]

import config
import global_state
import build_id
import change_set
import action/[build, clean, run]
import plugins/[registry, shared_types]

var
  root: string
  fail_build = false
  ids_during_build: seq[bool]

# Stands in for a template engine: it sees what an interrupted build would
# leave behind, and fails on request.
registerEngine("probe", TemplateEnginePlugin(name: "probe", run:
  proc(step: Step, state: State) =
    ids_during_build.add(state.config.work_id_file.fileExists or
                         state.config.output_id_file.fileExists)
    if fail_build:
      raise newException(ValueError, "asked to fail")))

proc start(destination = "public", work = "work", use_cache = true) =
  state = State(config: Config(), context: newContextStore())
  state.config.useCache = use_cache
  state.config.directories.root = root
  state.config.directories.src = root / "src"
  if destination != "":
    state.config.directories.destination = root / destination
  if work != "":
    state.config.directories.work = root / work
  state.config.runWorkflow = "build"
  state.config.workflows = @[Workflow(name: "build",
                                      steps: @[Step(module: "@probe")])]

proc finish() =
  ## A full build and the end of it, as `acc build` does them.
  state.build()
  state.save_context_cache(getTime())

proc template_change(): ChangeSet =
  ChangeSet(changed: @[root / "src" / "index.liquid"])

suite "Build id":
  setup:
    root = getTempDir() / "acc_build_id_test"
    removeDir(root)
    createDir(root / "src")
    writeFile(root / "src" / "index.liquid", "page")
    fail_build = false
    ids_during_build = @[]
    start()

  teardown:
    removeDir(root)

  test "a finished build is continued from, with a new id each time":
    finish()
    let first = readFile(root / "public.build-id")
    check first.len == 32
    check first == readFile(root / "work" / "build-id")

    start()
    check state.load_context_cache().isSome
    check state.has_previous_build
    finish()
    check readFile(root / "public.build-id") != first

  test "ids that differ reject the cache":
    finish()
    writeFile(root / "public.build-id", "another build")
    start()
    check "another build" in state.config.build_id_problem
    check state.load_context_cache().isNone
    check not state.has_previous_build
    check state.has_context_cache

  test "a missing id rejects the cache":
    for file in ["public.build-id", "work/build-id"]:
      start()
      finish()
      removeFile(root / file)
      start()
      check state.load_context_cache().isNone

  test "no cache at all is not the same as a rejected one":
    check state.load_context_cache().isNone
    check not state.has_context_cache

  test "the ids are gone while a build runs, and stay gone if it fails":
    finish()
    start()
    check state.load_context_cache().isSome
    fail_build = true
    expect ValueError: finish()
    check ids_during_build == @[false, false]
    start()
    check state.load_context_cache().isNone

  test "a build without the cache in between rejects the older cache":
    finish()
    start(use_cache = false)
    check state.load_context_cache().isNone
    finish()
    start()
    check state.load_context_cache().isNone

  test "acc run in between rejects the cache, an unknown workflow does not":
    finish()
    start()
    state.config.runWorkflow = "no-such-workflow"
    state.run()
    check state.config.build_id_problem == ""
    state.config.runWorkflow = "build"
    state.run()
    check ids_during_build == @[false, false]
    start()
    check state.load_context_cache().isNone

  test "a build that finds nothing to do keeps the id":
    finish()
    let id = readFile(root / "public.build-id")
    start()
    check state.load_context_cache().isSome
    state.build(ChangeSet())
    state.save_context_cache(getTime())
    check readFile(root / "public.build-id") == id

  test "a selective build renews the id only over a complete output":
    # As in acc dev: the first build fails, the fix rebuilds one template.
    fail_build = true
    expect ValueError: finish()
    fail_build = false
    state.build(template_change())
    state.save_context_cache(getTime())
    check state.config.build_id_problem != ""

    finish()
    state.build(template_change())
    state.save_context_cache(getTime())
    check state.config.build_id_problem == ""

  test "a copy of both directories and the id is as good as the original":
    finish()
    let id = readFile(root / "public.build-id")
    copyDir(root / "public", root / "branch")
    copyDir(root / "work", root / "branch-work")
    createHardlink(root / "public.build-id", root / "branch.build-id")
    start("branch", "branch-work")
    check state.load_context_cache().isSome
    finish()
    check readFile(root / "branch.build-id") != id
    check readFile(root / "public.build-id") == id

  test "a trailing slash does not put the id in the output directory":
    start("public/")
    state.config.directories.destination = root / "public" & "/"
    finish()
    check fileExists(root / "public.build-id")
    check not fileExists(root / "public" / ".build-id")

  test "without a destination or a work directory there is no id":
    start(destination = "")
    finish()
    check not fileExists(root / "work" / "build-id")
    start(destination = "")
    check state.load_context_cache().isSome

    start(work = "")
    finish()
    check not fileExists(root / "public.build-id")

  test "acc clean removes it":
    finish()
    state.clean()
    check not fileExists(root / "public.build-id")
    check not dirExists(root / "public")
    check not dirExists(root / "work")

  test "a watcher seeing the id written is not a change":
    start("src/public")
    check state.config.is_build_id_event(root / "src" / "public.build-id")
    check state.config.is_build_id_event(root / "src")
    check not state.config.is_build_id_event(root / "src" / "index.liquid")
    check not state.config.is_build_id_event(root / "src" / "posts")

  test "git seeing the id file is not a change":
    writeFile(root / ".gitignore", "public/\nwork/\n")
    for command in ["init -q", "add .",
                    "-c user.email=t@t -c user.name=t commit -qm base"]:
      doAssert execCmd("git -C " & quoteShell(root) & " " & command) == 0
    finish()
    let changes = gitChangeSet(state.config)
    check root / "public.build-id" in changes.changed
    let decision = classify(state.config, changes)
    check not decision.full
    check decision.sources.len == 0

    # Committed by mistake and then removed by a build.
    check not classify(state.config, ChangeSet(
      removed: @[root / "public.build-id"])).full
    # Only this one: any other file beside the site still counts.
    check classify(state.config, ChangeSet(
      changed: @[root / "other.build-id"])).full
