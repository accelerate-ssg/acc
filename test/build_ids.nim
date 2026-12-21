## Tests for the build id that ties the context cache to the output directory
## it describes, and for what the next build does about a failed one. Each
## `start` stands for a new process.

import std/[unittest, os, osproc, options, sequtils, strutils]

import accelerate
import accelerate/config
import accelerate/state
import accelerate/build_id
import accelerate/change_set
import acc/changes
import acc/clean
import accelerate/plugins/[registry, shared_types]

var
  root: string
  site: Site
  fail_build = false
  ids_during_build: seq[bool]

# Stands in for a template engine: it sees what an interrupted build would
# leave behind, and fails on request.
registerEngine("probe", TemplateEnginePlugin(name: "probe", run:
  proc(step: Step, state: State) =
    ids_during_build.add(site.config.work_id_file.fileExists or
                         site.config.output_id_file.fileExists)
    if fail_build:
      raise newException(ValueError, "asked to fail")))

proc start(destination = "public", work = "work", use_cache = true, trust_output = false) =
  var config = Config(directories: Directories(root: root, src: root / "src"))
  if destination != "": config.directories.destination = root / destination
  if work != "": config.directories.work = root / work
  config.workflows = @[Workflow(name: "build", steps: @[Step(module: "@probe")])]
  site = open_site(config, SiteOptions(use_cache: use_cache, trust_output: trust_output))

proc finish() =
  let built = site.build()
  check not built.failed
  check built.full
  check built.full_reason == ""

proc fail() =
  fail_build = true
  check site.build().message == "asked to fail"
  fail_build = false

proc build_change(): BuildResult =
  site.build(["src/index.liquid"])

proc continues(): bool = site.previous_build.isSome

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
    check continues()
    finish()
    check readFile(root / "public.build-id") != first

  test "ids that differ reject the cache":
    finish()
    writeFile(root / "public.build-id", "another build")
    start()
    check "another build" in site.config.build_id_problem
    check not continues()
    check "another build" in site.cache_problem

  test "a missing id rejects the cache":
    for file in ["public.build-id", "work/build-id"]:
      start()
      finish()
      removeFile(root / file)
      start()
      check not continues()

  test "no cache at all is not the same as a rejected one":
    check not continues()
    check site.cache_problem == ""

  test "the ids are gone while a build runs, and stay gone if it fails":
    finish()
    start()
    check continues()
    fail()
    check ids_during_build == @[false, false]
    start()
    check not continues()

  test "a build without the cache in between rejects the older cache":
    finish()
    start(use_cache = false)
    check not continues()
    finish()
    start()
    check not continues()

  test "acc run in between rejects the cache, an unknown workflow does not":
    finish()
    start()
    check site.run_workflow("no-such-workflow").failed
    check site.config.build_id_problem == ""
    check not site.run_workflow("build").failed
    check ids_during_build == @[false, false]
    # The site that ran it knows as much.
    check build_change().full
    check not site.run_workflow("build").failed
    start()
    check not continues()

  test "a build that finds nothing to do keeps the id":
    finish()
    let id = readFile(root / "public.build-id")
    start()
    check continues()
    let built = site.build([])
    check not built.failed and not built.full
    check ids_during_build.len == 1
    check readFile(root / "public.build-id") == id

  test "without an earlier build a change list builds everything":
    let built = build_change()
    check built.full
    check built.full_reason == "no previous build to continue from"
    check not build_change().full
    start()
    check not build_change().full
    removeFile(root / "public.build-id")
    start()
    check build_change().full
    # Not even when nothing is said to have changed.
    start(work = "other-work")
    check site.build([]).full

  test "unless the caller vouches for the output":
    start(use_cache = false, trust_output = true)
    check not build_change().full
    check not build_change().full
    start(trust_output = true)
    check not build_change().full
    start()
    check not continues()

  test "after a full build that failed the next one is full and renews the id":
    fail()
    check not fileExists(root / "public.build-id")
    let built = build_change()
    check built.full
    check built.full_reason == "the previous build failed"
    check site.config.build_id_problem == ""
    check not build_change().full

  test "a selective build that failed is made up for, and then the id is renewed":
    finish()
    fail_build = true
    check build_change().failed
    fail_build = false
    check site.config.build_id_problem != ""
    # The change that failed is still to be built, though none is passed.
    let builds = ids_during_build.len
    let built = site.build([])
    check not built.failed and not built.full
    check ids_during_build.len == builds + 1
    check site.config.build_id_problem == ""
    discard site.build([])
    check ids_during_build.len == builds + 1

  test "a site opened again after a failed build builds everything":
    finish()
    fail_build = true
    check build_change().failed
    fail_build = false
    site.close()
    start()
    check build_change().full

  test "a build to the same directories by another process is continued from":
    finish()
    let here = site
    start()
    discard build_change()
    site = here
    check not build_change().full
    # Or not, when that one failed.
    start()
    fail_build = true
    discard build_change()
    fail_build = false
    site = here
    check build_change().full

  test "a closed site cannot be used":
    site.close()
    site.close()
    expect SiteError: discard site.build()
    start()

  test "a copy of both directories and the id is as good as the original":
    finish()
    let id = readFile(root / "public.build-id")
    copyDir(root / "public", root / "branch")
    copyDir(root / "work", root / "branch-work")
    createHardlink(root / "public.build-id", root / "branch.build-id")
    start("branch", "branch-work")
    check continues()
    finish()
    check readFile(root / "branch.build-id") != id
    check readFile(root / "public.build-id") == id

  test "a trailing slash does not put the id in the output directory":
    start("public/")
    finish()
    check fileExists(root / "public.build-id")
    check not fileExists(root / "public" / ".build-id")

  test "without a destination or a work directory there is no id":
    start(destination = "")
    finish()
    check not fileExists(root / "work" / "build-id")
    start(destination = "")
    check continues()

    start(work = "")
    finish()
    check not fileExists(root / "public.build-id")

  test "acc clean removes it":
    finish()
    site.config.clean()
    check not fileExists(root / "public.build-id")
    check not dirExists(root / "public")
    check not dirExists(root / "work")

  test "a watcher seeing the id written is not a change":
    start("src/public")
    check site.config.is_build_id_event(root / "src" / "public.build-id")
    check site.config.is_build_id_event(root / "src")
    check not site.config.is_build_id_event(root / "src" / "index.liquid")
    check not site.config.is_build_id_event(root / "src" / "posts")

  test "git seeing the id file is not a change":
    writeFile(root / ".gitignore", "public/\nwork/\n")
    let config = site.config
    for command in ["init -q", "add .",
                    "-c user.email=t@t -c user.name=t commit -qm base"]:
      doAssert execCmd("git -C " & quoteShell(root) & " " & command) == 0
    finish()
    let changes = gitChangeSet(config.directories)
    check root / "public.build-id" in changes.changed
    let decision = classify(site.config, changes)
    check not decision.full
    check decision.sources.len == 0

    # Committed by mistake and then removed by a build.
    check not classify(site.config, ChangeSet(
      removed: @[root / "public.build-id"])).full
    # Only this one: any other file beside the site still counts.
    check classify(site.config, ChangeSet(
      changed: @[root / "other.build-id"])).full
