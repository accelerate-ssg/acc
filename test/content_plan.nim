## The planner of content_plan.nim over sources that are not files: a loader
## of this test's own, whose sources are named, keyed and loaded from strings.
## A later source at a key replaces what an earlier one bound below it, as a
## later file does. What it chooses and binds is what two file loader steps would, so any loader
## that gives sources, says which changed and loads one can use it.

import std/[importutils, json, os, sets, tables, tempfiles, unittest]

import accelerate
import accelerate/state as state_module
import accelerate/config
import accelerate/action/internal_functions/[content_plan, yaml_loader]
import arena_context_store

privateAccess(Site)

type Stub = ref object
  ## What the stub loader holds: each source's text, the ones it reports as
  ## changed, and which it was asked about.
  texts: Table[string, string]
  changed: HashSet[string]
  asked: seq[string]
  cannot_tell: bool

proc source(stub: Stub, id: string, key: seq[string]): ContentSource =
  ContentSource(
    id: id, name: id, key: key,
    changed: proc (): bool =
      stub.asked.add(id)
      stub.cannot_tell or id in stub.changed,
    load: proc (visitor: var LoadVisitor, testing: bool):
               tuple[arena: Arena, root: NodeId] =
      loadContent(id & ".json", stub.texts[id]))

proc shares(stub: Stub, steps: seq[seq[(string, seq[string])]]): seq[LoaderShare] =
  for n, sources in steps:
    var share = LoaderShare(workflow: "stub", step: Step(module: "stub " & $n))
    for (id, key) in sources: share.sources.add(stub.source(id, key))
    result.add(share)

suite "the planner over sources that are not files":
  setup:
    let root = createTempDir("acc_content_plan", "").expandFilename
    createDir(root / "src")
    writeFile(root / "acc.yaml", "manifest_version: v1\n" &
      "directories: {src: src, content: content, destination: public, work: work}\n" &
      "workflows:\n  - name: build\n    steps: []\n")
    let
      steps = @[@[("db:a/b", @["a", "b"]), ("db:c", @["c"])],
                @[("api:a", @["a"]), ("api:d", @["d"])]]
      stub = Stub(texts: {"db:a/b": """{"y": 1}""", "db:c": """{"z": 1}""",
                          "api:a": """{"x": 1, "b": {"q": 0}}""", "api:d": """{"w": 1}"""}.toTable)
    proc load(state: State, selective: bool, gone: seq[seq[string]] = @[]): seq[string] =
      ## Plan and load as a build does: choose once, then each share in turn.
      ## The sources chosen, by id.
      state.loaded_keys = @[]
      state.loads_changes_only = selective
      state.load_plan = stub.shares(steps)
      discard state.choose_sources(state.load_plan, gone)
      for share in state.load_plan:
        state.load_share(share)
        for i in share.load: result.add(share.sources[i].id)
    proc cold(): JsonNode =
      let fresh = open_site(root)
      discard fresh.state.load(false)
      fresh.context

  teardown:
    removeDir(root)

  test "a changed source of one step, and the other step's source below its key":
    let site = open_site(root)
    check site.state.load(false).len == 4
    check site.context == %*{"a": {"x": 1, "b": {"q": 0}}, "c": {"z": 1}, "d": {"w": 1}}

    stub.texts["api:a"] = """{"x": 2, "b": {"q": 0}}"""
    stub.changed = ["api:a"].toHashSet
    stub.asked = @[]
    check site.state.load(true) == @["db:a/b", "api:a"]
    check site.context == cold()
    check site.context["a"] == %*{"x": 2, "b": {"q": 0}}

    stub.texts["db:a/b"] = """{"y": 3}"""
    stub.changed = ["db:a/b"].toHashSet
    check site.state.load(true) == @["db:a/b", "api:a"]
    check site.context == cold()

  test "a loader that cannot tell what changed loads everything, and is right":
    let site = open_site(root)
    discard site.state.load(false)
    stub.texts["db:c"] = """{"z": 2}"""
    stub.cannot_tell = true
    check site.state.load(true).len == 4
    check site.context == cold()

  test "a new source is loaded without asking, and a gone key reloads its neighbours":
    let site = open_site(root)
    discard site.state.load(false)
    stub.changed.clear()
    stub.asked = @[]
    stub.texts["api:e"] = """{"v": 1}"""
    var more = steps
    more[1].add(("api:e", @["e"]))
    site.state.loaded_keys = @[]
    site.state.loads_changes_only = true
    site.state.load_plan = stub.shares(more)
    discard site.state.choose_sources(site.state.load_plan, @[])
    var chosen: seq[string]
    for share in site.state.load_plan:
      site.state.load_share(share)
      for i in share.load: chosen.add(share.sources[i].id)
    check chosen == @["api:e"]
    check "api:e" notin stub.asked
    check site.context["e"] == %*{"v": 1}

    # What was at `a.b` is gone: the source at `a` shares the key.
    check site.state.load(true, gone = @[@["a", "b"]]) == @["db:a/b", "api:a"]
