## Values that more than one content file set: what `content_overlaps` finds
## in a full build, in a process that continues from the cache, and after a
## build that loads only changed content, and what `acc dev` says about them.

import std/[algorithm, json, os, sequtils, strutils, tempfiles, times, unittest]

import accelerate
import accelerate/types/content_overlaps
import acc/cli
import acc/dev_server/overlaps
import acc as command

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

proc found(site: Site): seq[Found] =
  let root = site.directories.root
  for overlap in site.content_overlaps.overlaps:
    result.add((overlap.path, overlap.files.mapIt(it.site_relative(root)),
                overlap.winner.site_relative(root)))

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
    site = open_site(root)
    check not site.build().failed
    check site.found.len == 2
    check overlap_checks == 1
