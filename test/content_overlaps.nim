## Values that more than one content file set: what `content_overlaps` finds
## in a full build, in a process that continues from the cache, and after a
## build that loads only changed content, and what `acc dev` says about them.

import std/[algorithm, importutils, json, os, sequtils, strutils, tempfiles, times, unittest]

import arena_context_store
import accelerate
import accelerate/state as state_module
import accelerate/types/context_store
import accelerate/types/content_overlaps
import accelerate/action/internal_functions/yaml_loader
import acc/cli
import acc/dev_server/overlaps
import acc as command

privateAccess(Site)

const config_source = """
manifest_version: v1
directories: {src: src, content: content, destination: public, work: work, scripts: scripts}
workflows:
  - name: build
    steps:
      - {module: '@yaml', glob: '**/*.{yaml,json}'}
      - {module: '@markdown'}
$1      - {module: '@liquid', glob: '**/*.liquid'}
"""

type
  Found = tuple[path: string, files: seq[string], winner: string]
  Flow = enum full, from_cache, earlier_changed, later_changed

proc write(path, content: string) =
  createDir(path.parentDir)
  writeFile(path, content)

proc found(site: Site, parse_unseen = false): seq[Found] =
  let root = site.directories.root
  for overlap in site.content_overlaps(parse_unseen).overlaps:
    result.add((overlap.path, overlap.files.mapIt(it.site_relative(root)),
                overlap.winner.site_relative(root)))

proc ordered(found: seq[Found]): seq[Found] =
  found.sortedByIt(it.path & " " & it.files.join(" "))

proc unseen(site: Site): seq[string] =
  site.content_overlaps.unseen.mapIt(it.site_relative(site.directories.root)).sorted

proc make_site(files: openArray[(string, string)], steps = ""): string =
  result = createTempDir("acc_overlaps", "").expandFilename
  write(result / "acc.yaml", config_source % steps)
  write(result / "src/index.liquid", "page")
  for (name, text) in files:
    write(result / "content" / name, text)
    # The cache knows its time in whole seconds, and loads what may be newer.
    setLastModificationTime(result / "content" / name, getTime() - 10.seconds)

proc built(site: Site, changed: openArray[string] = [], removed: openArray[string] = []) =
  # A file written in the clock tick a build starts in is loaded again by the
  # next, as one that may be newer. On Windows a tick is up to 16 ms.
  sleep(20)
  let result = site.build(changed, removed)
  checkpoint result.message
  check not result.failed
  check not result.full

proc in_flow(files: openArray[(string, string)], flow: Flow): Site =
  ## A site with these content files after a build in this flow. The files
  ## changed are the first and the last in the order they load in.
  let root = make_site(files)
  result = open_site(root)
  check not result.build().failed
  if flow == full: return
  result.close()
  result = open_site(root)
  let names = files.mapIt(it[0]).sorted
  case flow
  of from_cache: result.built()
  of earlier_changed: result.built(["content/" & names[0]])
  of later_changed: result.built(["content/" & names[^1]])
  of full: discard

proc overlaps_in(files: openArray[(string, string)], flow: Flow): seq[Found] =
  let site = in_flow(files, flow)
  defer: removeDir(site.directories.root)
  site.found

const
  same_key = [("a.yaml", "title: from yaml\n"), ("a.json", "{\"title\": \"from json\"}")]
  same_key_found = @[(path: "a.title", files: @["content/a.json", "content/a.yaml"],
                      winner: "content/a.yaml")]
  nested_scalar = [("shop.yaml", "list:\n  title: outer\n"), ("shop/list.yaml", "title: inner\n")]
  scalar_to_mapping = [("shop.yaml", "list: plain\n"), ("shop/list.yaml", "title: inner\n")]
  other_keys = [("shop.yaml", "list:\n  a: 1\n"), ("shop/list.yaml", "b: 2\n")]
  shorter_list = [("shop.yaml", "list: [x, y]\n"), ("shop/list.yaml", "[z]\n")]
  as_long_list = [("shop.yaml", "list: [x, y]\n"), ("shop/list.yaml", "[z, w]\n")]
  added_keys = [("shop.yaml", "title: shop\n"), ("shop/list.yaml", "title: inner\n")]
  same_value = [("a.yaml", "title: same\n"), ("a.json", "{\"title\": \"same\"}")]

proc shop(path: string): Found =
  (path, @["content/shop.yaml", "content/shop/list.yaml"], "content/shop/list.yaml")

type Records = tuple[writers: seq[string], origin: string, replaced: seq[string],
                     replaced_writers: seq[string]]

proc records(site: Site, path: openArray[string]): Records =
  ## What the arena holds for the value at a path: the loaders that wrote the
  ## node itself, the file of its origin, the files of the values it replaced,
  ## and the loaders that wrote the value it replaced.
  let ctx = site.state.context
  let root = site.directories.root
  proc writers(node: NodeId): seq[string] =
    for rec in ctx.arena.accesses:
      let label = ctx.consumer_label(rec.consumerId)
      if rec.kind == akWrite and rec.nodeId == node and rec.edge == NoEdge and
         label.startsWith("@load "):
        let file = label[6 .. ^1].site_relative(root)
        if file notin result: result.add(file)
  proc origin(node: NodeId): string =
    let o = ctx.arena.getNodeOrigin(node)
    if o != InvalidOriginId:
      result = ctx.arena.getSourcePath(ctx.arena.getOrigin(o).sourceId).site_relative(root)
  ctx.untracked:
    let node = ctx.lookupPath(path)
    result.writers = writers(node)
    result.origin = origin(node)
    var seen = @[node]
    for value in ctx.arena.valueHistory(node):
      if value in seen: continue
      seen.add(value)
      result.replaced.add(origin(value))
      if result.replaced_writers.len == 0: result.replaced_writers = writers(value)

proc edge_writers(site: Site, path: openArray[string]): seq[string] =
  ## The loaders that wrote an edge of the mapping at a path, as file#edge.
  let ctx = site.state.context
  ctx.untracked:
    let node = ctx.lookupPath(path)
    for rec in ctx.arena.accesses:
      let label = ctx.consumer_label(rec.consumerId)
      if rec.kind == akWrite and rec.nodeId == node and rec.edge != NoEdge and
         label.startsWith("@load "):
        let entry = label[6 .. ^1].site_relative(site.directories.root) & "#" & $rec.edge
        if entry notin result: result.add(entry)

suite "What the arena records":
  const
    list = ["shop", "list"]
    a = "content/a.yaml"
    j = "content/a.json"
    s = "content/shop.yaml"
    l = "content/shop/list.yaml"

  proc recorded(files: openArray[(string, string)], path: openArray[string],
                flow: Flow): Records =
    let site = in_flow(files, flow)
    defer: removeDir(site.directories.root)
    site.records(path)

  test "a value merged over in place: both loaders wrote it, it has the earlier file's origin":
    for flow in [full, from_cache]:
      checkpoint $flow
      check recorded(same_key, ["a", "title"], flow) == (@[j, a], j, @[], @[])
      check recorded(nested_scalar, ["shop", "list", "title"], flow) == (@[s, l], s, @[], @[])
      check recorded(as_long_list, ["shop", "list"], flow).writers == @[s]
    # Both files are loaded again, into nodes that are then merged into these,
    # and what their loaders wrote is cleared.
    for flow in [earlier_changed, later_changed]:
      checkpoint $flow
      check recorded(same_key, ["a", "title"], flow) == (@[], j, @[], @[])
      check recorded(nested_scalar, ["shop", "list", "title"], flow) == (@[], s, @[], @[])

  test "a value replaced whole: the history names the earlier file's value":
    for files in [@scalar_to_mapping, @other_keys, @shorter_list]:
      for flow in [full, from_cache]:
        checkpoint $flow
        # The replaced value is retired, which is a write by the later loader.
        check recorded(files, list, flow) == (@[l], l, @[s], @[s, l])
      for flow in [earlier_changed, later_changed]:
        checkpoint $flow
        # What was replaced in this build, in nodes that nothing wrote.
        check recorded(files, list, flow) == (@[], l, @[s], @[])

  test "two files that add keys to one mapping: each wrote an edge of it":
    for flow in [full, from_cache]:
      let site = in_flow(added_keys, flow)
      check site.edge_writers(["shop"]) == @[s & "#0", l & "#1"]
      check site.records(["shop"]) == (@[s], s, @[], @[])
      removeDir(site.directories.root)
    for flow in [earlier_changed, later_changed]:
      let site = in_flow(added_keys, flow)
      check site.edge_writers(["shop"]).len == 0
      removeDir(site.directories.root)

  test "two files that give the same value: the later one wrote nothing":
    for flow in [full, from_cache]:
      check recorded(same_value, ["a", "title"], flow) == (@[j], j, @[], @[])
    for flow in [earlier_changed, later_changed]:
      check recorded(same_value, ["a", "title"], flow) == (@[], j, @[], @[])

suite "Content files that set the same value":
  test "two files at one key, with different values":
    for flow in [full, from_cache]:
      checkpoint $flow
      check overlaps_in(same_key, flow) == same_key_found
    # A build that loads one of them again loads both, which share the key, and
    # what they merged over in place is not recorded then.
    for flow in [earlier_changed, later_changed]:
      checkpoint $flow
      let site = in_flow(same_key, flow)
      check site.found.len == 0
      check site.unseen == @["content/a.json", "content/a.yaml"]
      removeDir(site.directories.root)

  test "a key of a file and a file in the directory of that name: a value inside":
    for flow in [full, from_cache]:
      checkpoint $flow
      check overlaps_in(nested_scalar, flow) == @[shop("shop.list.title")]
    for flow in [earlier_changed, later_changed]:
      checkpoint $flow
      check overlaps_in(nested_scalar, flow).len == 0

  test "... a scalar that a mapping replaces":
    for flow in Flow:
      checkpoint $flow
      check overlaps_in(scalar_to_mapping, flow) == @[shop("shop.list")]

  test "... a mapping whose keys differ":
    for flow in Flow:
      checkpoint $flow
      check overlaps_in(other_keys, flow) == @[shop("shop.list")]

  test "... a list that a shorter one replaces":
    for flow in Flow:
      checkpoint $flow
      check overlaps_in(shorter_list, flow) == @[shop("shop.list")]

  test "... a list merged with one as long, value by value":
    for flow in [full, from_cache]:
      checkpoint $flow
      check overlaps_in(as_long_list, flow) ==
        @[shop("shop.list[0]"), shop("shop.list[1]")]
    for flow in [earlier_changed, later_changed]:
      checkpoint $flow
      check overlaps_in(as_long_list, flow).len == 0

  test "two files that add different keys to one mapping do not overlap":
    for flow in Flow:
      checkpoint $flow
      check overlaps_in(added_keys, flow).len == 0

  test "two files that give the same value are not seen":
    for flow in Flow:
      checkpoint $flow
      check overlaps_in(same_value, flow).len == 0

  test "a file loaded again, alone, overlaps with nothing":
    let site = in_flow([("a.yaml", "title: one\n"), ("b.yaml", "list: [x]\n")], full)
    defer: removeDir(site.directories.root)
    write(site.directories.root / "content/a.yaml", "title: [two]\n")
    site.built(["content/a.yaml"])
    write(site.directories.root / "content/a.yaml", "title: three\n")
    site.built(["content/a.yaml"])
    check site.found.len == 0

  test "a file whose keys change, and a file added beside a directory, overlap with nothing":
    let site = in_flow([("site.yaml", "name: a\n"), ("blog/first.yaml", "title: first\n")], full)
    let root = site.directories.root
    defer: removeDir(root)
    write(root / "content/site.yaml", "name: a\ntagline: b\n")
    site.built(["content/site.yaml"])
    check site.found.len == 0
    write(root / "content/blog.yaml", "title: blog\n")
    site.built(["content/blog.yaml"])
    check site.found.len == 0
    write(root / "content/site.yaml", "name: [a]\n")
    site.built(["content/site.yaml"])
    check site.found.len == 0

  test "what @markdown converts is no overlap, but what it converted can be":
    let site = in_flow([
      ("a.yaml", "intro-markdown:\n  text: '*two*'\n"),
      ("a.json", "{\"intro-markdown\": {\"text\": \"*one*\"}}"),
      ("b.yaml", "body-markdown:\n  text: '**alone**'\n")], full)
    defer: removeDir(site.directories.root)
    check "<em>two</em>" in $site.context["a"]
    check site.found == @[(path: "a.intro-markdown.text",
                           files: @["content/a.json", "content/a.yaml"],
                           winner: "content/a.yaml")]

  test "what a script writes over a loaded value is no overlap":
    let root = make_site([("shop.yaml", "title: shop\nprice: 3\nlist: [x]\n")],
                         "      - {script: change.js}\n")
    defer: removeDir(root)
    write(root / "scripts/change.js",
      "context.shop.title = 'changed'; context.shop.price = {amount: 3}; context.shop.list = []")
    let site = open_site(root)
    check not site.build().failed
    check site.context["shop"]["title"].getStr == "changed"
    check site.found.len == 0

  test "which were merged in place, and which the history of the value shows":
    for (files, in_place) in [(@same_key, true), (@nested_scalar, true),
                              (@as_long_list, true), (@scalar_to_mapping, false),
                              (@other_keys, false), (@shorter_list, false)]:
      let site = in_flow(files, full)
      check site.content_overlaps.overlaps.allIt(it.in_place == in_place)
      removeDir(site.directories.root)

suite "What acc dev says":
  setup:
    var report: OverlapReport
    proc said(site: Site): seq[string] =
      for message in report.update(site.content_overlaps, site.loaded_content,
                                   site.directories.root):
        result.add((if message.warning: "warn: " else: "info: ") & message.text)
    template said_once(site: Site): seq[string] =
      ## Once: what is said changes what is said next.
      let words = site.said
      words

  test "every overlap after the first build, nothing again after a rebuild":
    let site = in_flow(@same_key & @scalar_to_mapping, full)
    defer: removeDir(site.directories.root)
    check site.said_once == @[
      "warn: content/a.json and content/a.yaml both set a.title; " &
        "the value from content/a.yaml is used",
      "warn: content/shop.yaml and content/shop/list.yaml both set shop.list; " &
        "the value from content/shop/list.yaml is used"]
    site.built(["content/shop/list.yaml"])
    check site.said_once.len == 0
    # a.title is merged in place, which a build that loads a.yaml again leaves
    # unrecorded: it is neither said again nor said to be gone.
    site.built(["content/a.yaml"])
    check site.said_once.len == 0

  test "an overlap that is new, and one that is gone":
    let site = in_flow(@added_keys & @same_key, full)
    let root = site.directories.root
    defer: removeDir(root)
    check site.said_once.len == 1
    write(root / "content/shop.yaml", "title: shop\nlist: plain\n")
    site.built(["content/shop.yaml"])
    check site.said_once == @[
      "warn: content/shop.yaml and content/shop/list.yaml both set shop.list; " &
        "the value from content/shop/list.yaml is used"]
    write(root / "content/shop.yaml", "title: shop\n")
    site.built(["content/shop.yaml"])
    check site.said_once == @[
      "info: content/shop.yaml and content/shop/list.yaml no longer both set shop.list"]
    # Gone with a file that is no longer there, although what is left of it was
    # merged in place.
    removeFile(root / "content/a.json")
    site.built(removed = ["content/a.json"])
    check site.said_once == @["info: content/a.json and content/a.yaml no longer both set a.title"]

  test "three files":
    let site = in_flow([("a.yaml", "title: 1\n"), ("a/title.yaml", "2\n"),
                        ("a.json", "{\"title\": 0}")], full)
    defer: removeDir(site.directories.root)
    check site.said_once == @["warn: content/a.json, content/a.yaml and content/a/title.yaml " &
      "all set a.title; the value from content/a/title.yaml is used"]

  test "paths come out the same with either separator":
    let overlap = ContentOverlap(path: "shop.list.title",
      files: @["C:\\site\\content\\shop.yaml", "C:\\site\\content/shop/list.yaml"],
      winner: "C:\\site\\content\\shop\\list.yaml")
    let expected = "content/shop.yaml and content/shop/list.yaml both set " &
      "shop.list.title; the value from content/shop/list.yaml is used"
    check overlap.describe("C:\\site") == expected
    check overlap.describe("C:\\site\\") == expected
    check overlap.describe("C:/site") == expected
    let posix = ContentOverlap(path: "shop.list.title",
      files: @["/srv/site/content/shop.yaml", "/srv/site/content/shop/list.yaml"],
      winner: "/srv/site/content/shop/list.yaml")
    check posix.describe("/srv/site") == expected
    report = OverlapReport()
    let found = ContentOverlaps(overlaps: @[overlap])
    check report.update(found, overlap.files, "C:\\site")[0].text == expected
    check report.update(ContentOverlaps(), overlap.files, "C:\\site")[0].text ==
      "content/shop.yaml and content/shop/list.yaml no longer both set shop.list.title"

suite "Only acc dev looks":
  test "a build through the library or acc build never runs the check":
    let root = make_site(@same_key & @scalar_to_mapping)
    defer: removeDir(root)
    overlap_checks = 0
    loads_apart = 0
    var site = open_site(root)
    check not site.build().failed
    site.built(["content/a.yaml"])
    check not site.run_workflow("build").failed
    site.close()
    for strategy in ["full", "mtime"]:
      site = open_site(root)
      command.build(site, Command(strategy: strategy))
      site.close()
    check overlap_checks == 0
    check loads_apart == 0
    site = open_site(root)
    check not site.build().failed
    check site.found.len == 2
    check overlap_checks == 1

suite "acc dev parses the files a rebuild loaded again":
  setup:
    var report: OverlapReport
    proc said(site: Site): seq[string] =
      let found = site.content_overlaps(parse_unseen = true)
      for message in report.update(found, site.loaded_content, site.directories.root):
        result.add((if message.warning: "warn: " else: "info: ") & message.text)
      for problem in found.problems:
        result.add("warn: " & problem_message(problem, site.directories.root))
    template said_once(site: Site): seq[string] =
      let words = site.said
      words
    proc output_of(root: string): seq[(string, string)] =
      for file in walkDirRec(root / "public", relative = true):
        result.add((file, readFile(root / "public" / file)))
      result.sort

  test "a value merged in place: new, unchanged, gone":
    let site = in_flow(added_keys, full)
    let root = site.directories.root
    defer: removeDir(root)
    check site.said_once.len == 0
    write(root / "content/shop.yaml", "title: shop\nlist:\n  title: outer\n")
    site.built(["content/shop.yaml"])
    check site.said_once == @["warn: content/shop.yaml and content/shop/list.yaml " &
      "both set shop.list.title; the value from content/shop/list.yaml is used"]
    write(root / "content/shop.yaml", "title: other shop\nlist:\n  title: outer\n")
    site.built(["content/shop.yaml"])
    check site.said_once.len == 0
    write(root / "content/shop/list.yaml", "title: inner, edited\n")
    site.built(["content/shop/list.yaml"])
    check site.said_once.len == 0
    write(root / "content/shop.yaml", "title: shop\n")
    site.built(["content/shop.yaml"])
    check site.said_once ==
      @["info: content/shop.yaml and content/shop/list.yaml no longer both set shop.list.title"]

  test "two extensions: new and gone":
    let site = in_flow(same_value, full)
    let root = site.directories.root
    defer: removeDir(root)
    check site.said_once.len == 0
    write(root / "content/a.yaml", "title: different\n")
    site.built(["content/a.yaml"])
    check site.said_once == @["warn: content/a.json and content/a.yaml both set " &
      "a.title; the value from content/a.yaml is used"]
    write(root / "content/a.json", "{\"title\": \"changed too\"}")
    site.built(["content/a.json"])
    check site.said_once.len == 0
    write(root / "content/a.json", "{\"title\": \"different\"}")
    site.built(["content/a.json"])
    check site.said_once == @["info: content/a.json and content/a.yaml no longer both set a.title"]

  test "after rebuilds, what a full build of the same content finds":
    for files in [@same_key, @nested_scalar, @scalar_to_mapping, @other_keys,
                  @shorter_list, @as_long_list, @added_keys, @same_value]:
      let expected = overlaps_in(files, full).ordered
      for flow in Flow:
        checkpoint $files & " " & $flow
        let site = in_flow(files, flow)
        check site.found(parse_unseen = true).ordered == expected
        check site.content_overlaps(parse_unseen = true).unseen.len == 0
        removeDir(site.directories.root)
    # And over several rebuilds, with an overlap that is not one of the files'.
    let site = in_flow(@nested_scalar & @same_key & @[("b.yaml", "x: 1\n")], full)
    let root = site.directories.root
    defer: removeDir(root)
    for (name, text) in [("shop/list.yaml", "title: second\n"), ("a.json", "{\"title\": 2}"),
                         ("b.yaml", "x: 2\n"), ("shop.yaml", "list:\n  title: [x]\n"),
                         ("shop.yaml", "list:\n  title: back\n")]:
      write(root / "content" / name, text)
      site.built(["content/" & name])
      let fresh = createTempDir("acc_overlaps_fresh", "").expandFilename
      copyDir(root / "content", fresh / "content")
      copyDir(root / "src", fresh / "src")
      copyFile(root / "acc.yaml", fresh / "acc.yaml")
      let full_site = open_site(fresh)
      check not full_site.build().failed
      checkpoint name & ": " & text
      check site.found(parse_unseen = true).ordered == full_site.found.ordered
      removeDir(fresh)

  test "a file that no longer parses is reported, and nothing else changes":
    let site = in_flow(nested_scalar, full)
    let root = site.directories.root
    defer: removeDir(root)
    check site.said_once.len == 1
    site.built(["content/shop.yaml"])
    # Saved after the build that loaded it, before acc dev asked.
    write(root / "content/shop.yaml", "list: [unclosed\n")
    let words = site.said_once
    check words.len == 1
    check words[0].startsWith("warn: Could not parse content/shop.yaml again to look for " &
      "values that other content files set too: ")
    let found = site.content_overlaps(parse_unseen = true)
    check found.unseen.len == 2
    write(root / "content/shop.yaml", "list:\n  title: outer\n")
    site.built(["content/shop.yaml"])
    check site.said_once.len == 0

  test "the context, the cache and the output are as they were":
    let site = in_flow(@nested_scalar & @same_key, full)
    let root = site.directories.root
    defer: removeDir(root)
    site.built(["content/shop.yaml"])
    let
      context = $site.context
      cache = readFile(root / "work/context.cache")
      output = output_of(root)
      records = site.state.context.arena.accesses.len
      loaded = site.loaded_content
    loads_apart = 0
    check site.found(parse_unseen = true).len == 2
    # shop.yaml and shop/list.yaml, which share its key; not a.json or a.yaml.
    check loads_apart == 2
    check $site.context == context
    check readFile(root / "work/context.cache") == cache
    check output_of(root) == output
    check site.state.context.arena.accesses.len == records
    check site.loaded_content == loaded

suite "Overlaps between two loader steps":
  proc two_steps(files: openArray[(string, string)], prefix: string): Site =
    let root = make_site(files)
    write(root / "acc.yaml", """
manifest_version: v1
directories: {src: src, content: content, destination: public, work: work}
workflows:
  - name: build
    steps:
      - {module: '@yaml', glob: '**/*.yaml'}
      - {module: '@yaml', glob: '**/*.json'""" & prefix & """}
      - {module: '@liquid', glob: '**/*.liquid'}
""")
    result = open_site(root)
    check not result.build().failed

  const across = [("shop.yaml", "list:\n  title: outer\n"),
                  ("shop/list.json", "{\"title\": \"inner\"}")]

  test "a file of one step below a file of the other, in a full build and after an edit":
    let site = two_steps(across, "")
    defer: removeDir(site.directories.root)
    let expected = @[(path: "shop.list.title",
                      files: @["content/shop.yaml", "content/shop/list.json"],
                      winner: "content/shop/list.json")]
    check site.found == expected
    write(site.directories.root / "content/shop/list.json", "{\"title\": \"changed\"}")
    site.built(["content/shop/list.json"])
    check site.state.loaded_keys.len == 2
    check site.found(parse_unseen = true) == expected

  test "the same files under different prefixes do not overlap":
    let site = two_steps(across, ", context_path_prefix: data")
    defer: removeDir(site.directories.root)
    check site.found.len == 0
    check site.context == %*{"shop": {"list": {"title": "outer"}},
                             "data": {"shop": {"list": {"title": "inner"}}}}
    write(site.directories.root / "content/shop/list.json", "{\"title\": \"changed\"}")
    site.built(["content/shop/list.json"])
    check site.state.loaded_keys == @[@["data", "shop", "list"]]
    check site.found(parse_unseen = true).len == 0
