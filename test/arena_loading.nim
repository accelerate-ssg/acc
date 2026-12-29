## Tests for content loading into the arena-backed context: the YAML
## LoadProc, origin tagging, NodeId binding, and origin chaining when
## the markdown step rewrites loaded leaves.

import std/tables
import std/[unittest, json, os, sets]

import accelerate/state as state_module
import accelerate/config
import accelerate/types/context_store
import accelerate/action/internal_functions/yaml_loader
import arena_context_store

suite "Arena loading - yamlLoad":
  test "single-document YAML loads as its node":
    var ctx = newContextStore()
    let node = yamlLoad(ctx.arena, "title: Home\ncount: 3\n", "content/index.yaml")
    check ctx.arena.kind(node) == nkObject
    check ctx.arena.getStr(ctx.arena.objGet(node, "title")) == "Home"
    check ctx.arena.getInt(ctx.arena.objGet(node, "count")) == 3

  test "multi-document YAML loads as an array":
    var ctx = newContextStore()
    let node = yamlLoad(ctx.arena, "---\na: 1\n---\nb: 2\n", "content/multi.yaml")
    check ctx.arena.kind(node) == nkArray
    check ctx.arena.arrLen(node) == 2

  test "JSON content parses through the YAML loader":
    var ctx = newContextStore()
    let node = yamlLoad(ctx.arena, """{"name": "from json", "list": [1, 2]}""", "content/data.json")
    check ctx.arena.getStr(ctx.arena.objGet(node, "name")) == "from json"
    check ctx.arena.arrLen(ctx.arena.objGet(node, "list")) == 2

  test "loaded nodes carry the file's origin":
    var ctx = newContextStore()
    let node = yamlLoad(ctx.arena, "title: Home\nnested:\n  deep: x\n", "content/index.yaml")
    let tagged = ctx.arena.nodesFrom("content/index.yaml")
    check node in tagged
    check ctx.arena.objGet(node, "title") in tagged
    check ctx.arena.objGet(ctx.arena.objGet(node, "nested"), "deep") in tagged
    let origin = ctx.arena.getOrigin(ctx.arena.getNodeOrigin(node))
    check origin.format == sfYaml

  test "two files stay separately attributed":
    var ctx = newContextStore()
    let a = yamlLoad(ctx.arena, "x: 1\n", "content/a.yaml")
    let b = yamlLoad(ctx.arena, "y: 2\n", "content/b.yaml")
    check a in ctx.arena.nodesFrom("content/a.yaml")
    check a notin ctx.arena.nodesFrom("content/b.yaml")
    check b in ctx.arena.nodesFrom("content/b.yaml")

suite "Arena loading - bindPath":
  test "binds a loaded subtree at a key path":
    var ctx = newContextStore()
    let node = yamlLoad(ctx.arena, "title: Post\n", "content/posts/first.yaml")
    ctx.bindPath(["posts", "first"], node)
    check ctx.getPath(["posts", "first", "title"]) == %"Post"
    # The bound node is the loaded node itself, not a copy.
    check ctx.arena.objGet(ctx.arena.objGet(ctx.root, "posts"), "first") == node

  test "intermediates created by binding are untagged":
    var ctx = newContextStore()
    let node = yamlLoad(ctx.arena, "v: 1\n", "content/deep.yaml")
    ctx.bindPath(["a", "b", "leaf"], node)
    let a = ctx.arena.objGet(ctx.root, "a")
    check ctx.arena.getNodeOrigin(a) == InvalidOriginId
    check a notin ctx.arena.nodesFrom("content/deep.yaml")

  test "rebinding replaces the subtree like a reload does":
    var ctx = newContextStore()
    let first = yamlLoad(ctx.arena, "v: 1\n", "content/f.yaml")
    ctx.bindPath(["f"], first)
    let second = yamlLoad(ctx.arena, "v: 2\n", "content/f.yaml")
    ctx.bindPath(["f"], second)
    check ctx.getPath(["f", "v"]) == %2

suite "Arena loading - origin chaining":
  test "a computed rewrite chains back to the loaded origin":
    var ctx = newContextStore()
    # Load content, bind it, then rewrite a leaf the way @markdown does.
    let node = yamlLoad(ctx.arena, "body-markdown: '[//]: # comment'\n", "content/page.yaml")
    ctx.bindPath(["page"], node)

    let computed = ctx.arena.registerOrigin(sfComputed, "@markdown")
    ctx.arena.pushOrigin(computed)
    ctx.setAccPath(["page", "body-markdown"], %"<p>rendered</p>")
    ctx.arena.popOrigin()

    let leaf = ctx.arena.objGet(node, "body-markdown")
    check ctx.arena.getStr(leaf) == "<p>rendered</p>"
    let history = ctx.arena.originHistory(leaf)
    check history.len == 2
    check ctx.arena.getOrigin(history[0]).format == sfComputed
    check ctx.arena.getOrigin(history[1]).format == sfYaml
    check ctx.arena.getSourcePath(ctx.arena.getOrigin(history[1]).sourceId) == "content/page.yaml"
    check ctx.arena.originDepth(leaf) == 1

  test "a rewrite without a loaded predecessor has plain computed origin":
    var ctx = newContextStore()
    ctx.setPlainPath(["untagged"], %"plain")
    let computed = ctx.arena.registerOrigin(sfComputed, "@markdown")
    ctx.arena.pushOrigin(computed)
    ctx.setAccPath(["fresh"], %"<p>new</p>")
    ctx.arena.popOrigin()
    let leaf = ctx.arena.objGet(ctx.root, "fresh")
    check ctx.arena.originHistory(leaf).len == 1
    check ctx.arena.getOrigin(ctx.arena.getNodeOrigin(leaf)).format == sfComputed

suite "Arena loading - yaml_loader run":
  setup:
    let state = State(config: Config(), context: newContextStore())

  proc setupSite(state: State): Step =
    let content_dir = getTempDir() / "acc_yaml_loader_regression" / "content"
    removeDir(content_dir.parentDir)
    createDir(content_dir)
    writeFile(content_dir / "index.yaml", "title: Home\n")
    writeFile(content_dir / "about.yaml", "title: About\n")
    state.config.directories.content = content_dir
    state.context = newContextStore()
    Step(extraConfig: %*{
      "context_path_prefix": "pages",
      "glob": "**/*.{yml,yaml}",
    })

  test "content loads under the configured prefix":
    let step = state.setupSite()
    yaml_loader.run(step, state)
    check state.context.getPath(["pages", "index", "title"]) == %"Home"
    check state.context.getPath(["pages", "about", "title"]) == %"About"

  test "a second run does not stack the prefix":
    let step = state.setupSite()
    yaml_loader.run(step, state)
    yaml_loader.run(step, state)
    # The regression doubled the prefix: pages.pages.index. A rerun must
    # land in the same place as the first.
    check state.context.getPath(["pages", "index", "title"]) == %"Home"
    check state.context.getPath(["pages", "pages"]) == newJNull()

  test "runs without a prefix stay at the top level":
    let step = state.setupSite()
    step.extraConfig.delete("context_path_prefix")
    yaml_loader.run(step, state)
    yaml_loader.run(step, state)
    check state.context.getPath(["index", "title"]) == %"Home"

suite "Arena loading - reload precision":
  test "editing one value in a file invalidates only its readers":
    # A content dir with one multi-post file, loaded through run().
    let state = State(config: Config(), context: newContextStore())
    let content_dir = getTempDir() / "acc_reload_precision" / "content"
    removeDir(content_dir.parentDir)
    createDir(content_dir)
    writeFile(content_dir / "posts.yaml",
      "- slug: first\n  title: One\n- slug: second\n  title: Two\n")
    state.config.directories.content = content_dir
    let step = Step(extraConfig: %*{"glob": "**/*.{yml,yaml}"})

    yaml_loader.run(step, state)

    # Two page-like consumers, each reading its own post's title.
    let posts = state.context.lookupPath(["posts"])
    let pageFirst = state.context.track("@page first.html")
    discard state.context.arena.getStr(
      state.context.arena.objGet(state.context.arena.arrGet(posts, 0), "title"))
    state.context.untrack()
    let pageSecond = state.context.track("@page second.html")
    discard state.context.arena.getStr(
      state.context.arena.objGet(state.context.arena.arrGet(posts, 1), "title"))
    state.context.untrack()
    # And a router-like consumer reading both slugs.
    let router = state.context.track("@router")
    for i in 0 .. 1:
      discard state.context.arena.getStr(
        state.context.arena.objGet(state.context.arena.arrGet(posts, i), "slug"))
    state.context.untrack()

    # The file changes: only the first post's title.
    writeFile(content_dir / "posts.yaml",
      "- slug: first\n  title: Renamed\n- slug: second\n  title: Two\n")
    tables.clear(state.source_texts)  # as at the end of a build
    yaml_loader.run(step, state)

    let loader = state.context.consumer("@load " & content_dir / "posts.yaml")
    let stale = state.context.arena.invalidatedBy(loader)
    check pageFirst in stale
    check pageSecond notin stale
    check router notin stale
    check state.context.getPath(["posts"]) == %*[
      {"slug": "first", "title": "Renamed"},
      {"slug": "second", "title": "Two"},
    ]

  test "adding a post invalidates iterators but not sibling readers":
    let state = State(config: Config(), context: newContextStore())
    let content_dir = getTempDir() / "acc_reload_precision" / "content"
    # Continues from the previous test's files: append a third post.
    state.config.directories.content = content_dir
    writeFile(content_dir / "posts.yaml",
      "- slug: first\n  title: Renamed\n- slug: second\n  title: Two\n" &
      "- slug: third\n  title: Three\n")
    let step = Step(extraConfig: %*{"glob": "**/*.{yml,yaml}"})
    yaml_loader.run(step, state)

    let posts = state.context.lookupPath(["posts"])
    let pageFirst = state.context.track("@page first.html")
    discard state.context.arena.getStr(
      state.context.arena.objGet(state.context.arena.arrGet(posts, 0), "title"))
    state.context.untrack()
    let router = state.context.track("@router")
    for node in arrItems(state.context.arena, posts):
      discard state.context.arena.objGet(node, "slug")
    state.context.untrack()

    writeFile(content_dir / "posts.yaml",
      "- slug: first\n  title: Renamed\n- slug: second\n  title: Two\n" &
      "- slug: third\n  title: Three\n- slug: fourth\n  title: Four\n")
    tables.clear(state.source_texts)  # as at the end of a build
    yaml_loader.run(step, state)

    let loader = state.context.consumer("@load " & content_dir / "posts.yaml")
    let stale = state.context.arena.invalidatedBy(loader)
    check router in stale       # it iterated the array, which grew
    check pageFirst notin stale # its post did not change


suite "Content parsing routes by extension":

  proc loaded(path, data: string): string =
    ## The tree a content file loads as, as JSON text.
    let (arena, root) = loadContent(path, data)
    $arena.toJson(root)

  test ".json and .yaml give the same tree for the same data":
    let data = """{"a": 1, "b": {"c": [1, 2]}}"""
    check $contentToJson("x.json", data) == """{"a":1,"b":{"c":[1,2]}}"""
    check $contentToJson("x.yaml", data) == """{"a":1,"b":{"c":[1,2]}}"""
    check loaded("x.json", data) == """{"a":1,"b":{"c":[1,2]}}"""
    check loaded("x.yaml", data) == """{"a":1,"b":{"c":[1,2]}}"""

  test "an empty .json file loads as an empty array, not a parse error":
    # The YAML path rendered an empty stream as [], and std/json raises on
    # empty input; a content file that loaded before must keep loading.
    check contentToJson("x.json", "") == newJArray()
    check contentToJson("x.json", "   \n ") == newJArray()
    check loaded("x.json", "") == "[]"
    check loaded("x.json", "   \n ") == "[]"

  test ".json takes the std/json path, .yaml still accepts YAML":
    # Unquoted keys are YAML, not JSON: proof the extension decides.
    check contentToJson("x.yaml", "a: 1")["a"].getInt == 1
    check loaded("x.yaml", "a: 1") == """{"a":1}"""
    expect JsonParsingError:
      discard contentToJson("x.json", "a: 1")
    expect JsonParsingError:
      discard loadContent("x.json", "a: 1")
