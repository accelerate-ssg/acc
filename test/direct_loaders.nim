## The content loaders build arena nodes straight from the parsers. They have
## to give what the JsonNode path gave: `fromJson(contentToJson(...))`, merged
## into the context with `mergePath`. That path is gone; what it gave is in
## direct_loaders.frozen.txt, taken from it in the commit that froze it.
##
## Besides the inputs below, every .yaml, .yml and .json file under the
## directories in ACC_CONTENT_DIRS (separated by ':') is loaded, without
## being copied anywhere. That is a load-only check: those files are not
## frozen, so there is nothing to compare what they load as with.

import std/[json, math, os, sequtils, sets, strutils, tables, unittest]
import yaml/[native, parser]
import arena_context_store
import accelerate/action/internal_functions/yaml_loader

type Outcome = object
  error: string     ## the exception's type, empty when it loaded
  arena: Arena
  root: NodeId

proc new_path(path, data: string): Outcome =
  try:
    let (arena, root) = loadContent(path, data)
    result.arena = arena
    result.root = root
  except CatchableError as e:
    result.error = $e.name

# ─── Frozen results of the JsonNode path ────────────────────────────────
#
# What the JsonNode path gave, in direct_loaders.frozen.txt, one JSON object
# per line: `key`, the case, and `value`, what it gave.

const frozen_file = currentSourcePath().parentDir / "direct_loaders.frozen.txt"
var frozen: Table[string, string]
for line in lines(frozen_file):
  let entry = parseJson(line)
  frozen[entry["key"].getStr] = entry["value"].getStr

var undigested: Table[string, string]
  ## The text behind each digest `short` gave, to print one that differs.

proc matches_frozen(key, value: string): bool =
  ## Whether `value` is what was frozen for `key`. When it is not, what
  ## differs is printed, field by field where both are JSON objects.
  result = key in frozen and frozen[key] == value
  if result: return
  if key notin frozen:
    echo "    nothing frozen for ", key, ": ", value
    return
  try:
    let was = parseJson(frozen[key])
    let now = parseJson(value)
    if was.kind == JObject and now.kind == JObject:
      for field, before in was:
        let after = now{field}
        if after == nil or $after != $before:
          echo "    ", key, " ", field, "\n      frozen: ", before,
               "\n      actual: ", after
          if after != nil and after.kind == JString and after.getStr in undigested:
            echo "      actual, undigested: ", undigested[after.getStr]
      for field, after in now:
        if field notin was: echo "    ", key, " ", field, " not frozen: ", after
      return
  except JsonParsingError: discard
  echo "    ", key, "\n      frozen: ", frozen[key], "\n      actual: ", value

proc outcome_text(o: Outcome): string =
  ## The tree as JSON text, which tells -0.0 from 0.0 and 1 from 1.0, or the
  ## exception's type.
  if o.error != "": "error " & o.error else: "tree " & $o.arena.toJson(o.root)

proc compare(key, path, data: string): string =
  ## Empty when the loader gives what the JsonNode path gave, otherwise what
  ## differs.
  if key notin frozen: return "nothing frozen for " & key
  let new = new_path(path, data)
  if frozen[key] == "nil":
    # A nil or a cycle in the old tree, which it could not go on with; the
    # new path rejects it.
    if new.error != "YamlConstructionError":
      return "a nil or cycle in the old tree, and the new path gave " &
        (if new.error == "": "a tree" else: new.error)
    return ""
  if new.outcome_text != frozen[key]:
    return "old: " & frozen[key] & ", new: " & new.outcome_text

const yaml_cases = [
  # Empty streams and documents
  "", "   \n", "# only a comment\n", "---\n", "---\n...\n", "---\n---\n",
  "--- a\n--- b\n--- c\n", "---\na: 1\n---\n- x\n", "a: 1\n...\n---\nb: 2\n",
  # Plain scalars of every type the core schema guesses
  "a: 1\nb: -2\nc: +3\nd: 0\ne: 007\nf: 1_000\ng: 0x1F\nh: 0o17\n",
  "a: 1.5\nb: -0.0\nc: 0.0\nd: 1e3\ne: 1.5E-3\nf: .5\ng: 5.\nh: 1_0.5\n",
  "a: .inf\nb: -.inf\nc: +.inf\nd: .Inf\ne: .INF\nf: .nan\ng: .NaN\nh: .NAN\n",
  "a: true\nb: True\nc: TRUE\nd: false\ne: False\nf: FALSE\ng: yes\nh: no\ni: on\n",
  "a: null\nb: Null\nc: NULL\nd: ~\ne:\nf: ''\n",
  "a: 9223372036854775807\nb: -9223372036854775808\n",
  "a: 9223372036854775808\n", "a: 99999999999999999999\n",
  "a: 1e400\nb: -1e400\nc: 1e-400\n",
  "a: 2024-01-02\nb: 12:30:00\nc: 1:2\nd: 1.2.3\ne: v1\nf: '0'\n",
  # Tags
  "a: !!str 12\nb: !!int '12'\nc: !!float 1.5\nd: !!bool true\ne: !!null ''\n",
  "a: !!int abc\n", "a: !!float abc\n", "a: !!float 3\n", "a: !!bool maybe\n",
  "a: !!int 0x10\n", "a: !!float .nan\nb: !!float -.inf\n", "a: !!null x\n",
  "a: !!binary aGk=\nb: !!timestamp 2001-12-14\nc: !foo 12\nd: !<tag:x> y\n",
  "a: ! 12\nb: !!seq [1]\nc: !!map {x: 1}\nd: !!set {x, y}\ne: !!omap [a: 1]\n",
  "%TAG !e! tag:example.com,2000:\n---\na: !e!x 1\n",
  # Quoted and block scalars
  "a: 'single ''quoted'''\nb: \"double \\\"quoted\\\" \\u00e5 \\t\"\nc: 'true'\nd: \"1\"\n",
  "a: |\n  literal\n  text\nb: >\n  folded\n  text\nc: |-\n  strip\nd: |+\n  keep\n\ne: x\n",
  "a: >2\n   indented\nb: |\n\n  leading blank\n",
  "a: multi\n  line\n  plain\nb: 'multi\n  line'\n",
  "a: \"\\x41\\u00C5\\U0001F600\\0\\a\\b\\e\\f\\n\\r\\v\\N\\_\\L\\P\"\n",
  # Anchors and aliases
  "a: &x 1\nb: *x\n", "a: &x [1, 2]\nb: *x\nc: [*x, *x]\n",
  "a: &x {k: v}\nb: *x\nc: &x 2\nd: *x\n", "a: &x [ &x 1, *x ]\nb: *x\n",
  "base: &b\n  x: 1\nchild:\n  <<: *b\n  y: 2\n", "- &a a\n- *a\n- &b [*a]\n- *b\n",
  "---\n- &a 1\n---\n- *a\n",
  # Inputs the old path cannot load or turns into a nil or a cycle
  "a: *nope\n", "a: &x\n  b: *x\n", "- &x [*x]\n", "--- &a x\n---\n- *a\n",
  "&k a: 1\n", "x: &k a\n*k : 1\n", "? [x]\n: y\n", "? {x: 1}\n: y\n",
  "? &q [x]\n: y\n", "a: [1, 2\n", "a: b: c\n", "- a\nb: 1\n", "a: 'x\n",
  "a: \"\\q\"\n", "\t- a\n", "a:\n\t- b\n", "--- *a\n", "a: !<!> 1\n",
  # Keys
  "1: a\n2.5: b\ntrue: c\nnull: d\n~: e\n'': f\n? |\n  block key\n: g\n",
  "a: 1\nb: 2\na: 3\n", "a: {x: 1}\na: [1]\na: 2\n", "a: &q [1]\na: *q\n",
  "a: 1\nb:\n  c: 1\n  c: 2\n  d: 3\n",
  "? a\n? b\n", "a: {b, c: 1}\n",
  # Containers
  "[]", "{}", "a: []\nb: {}\nc: [[]]\nd: [{}]\ne: {f: {}}\n",
  "- - - deep\n- [a, [b, [c, {d: [e]}]]]\n", "[1, 'a', true, null, 1.5, {b: c}]",
  "a:\n- 1\n- 2\nb:\n  - 3\n", "- a: 1\n  b: 2\n- c: 3\n",
  # Root scalars
  "42", "hello", "'quoted'", "true", "~", ".nan", "|\n  block root\n",
  # Unicode
  "\xEF\xBB\xBFa: bom\n", "å: ä\nkey: \"ö\"\n", "a: \xF0\x9F\x98\x80\n",
]

const json_cases = [
  "", "  \n\t ", "{}", "[]", "1", "-0", "1.5", "-0.0", "1e3", "1E-3", "1.5e+2",
  "\"s\"", "true", "false", "null", "[1, \"a\", true, null, 1.5, {\"b\": []}]",
  "{\"a\": 1, \"b\": 2, \"a\": 3}", "{\"a\": {\"x\": 1}, \"a\": [1]}",
  "{\"i\": 9223372036854775807, \"j\": -9223372036854775808, \"k\": 9223372036854775808}",
  "{\"big\": 99999999999999999999999, \"f\": 1e400, \"g\": 1.0}",
  "{\"u\": \"\\u00e5\\u00C5\\ud83d\\ude00\\n\\t\\\\\\/\\\"\"}",
  "\xEF\xBB\xBF{\"bom\": 1}", "{\"a\":\n [1,\n 2]\n}\n",
  "{\"\": 1, \"k\": {\"\": {}}}",
  "{\"a\": 1,}", "[1,]", "{a: 1}", "a: 1", "{\"a\" 1}", "[1 2]", "{\"a\": 1}}",
  "{\"a\": 1} x", "'x'", "NaN", "Infinity", "01", "1.", ".5", "+1", "\"\\x\"",
  "{\"a\": tru}", "[", "{", "\"open",
]

proc corpus_dirs(): seq[string] =
  for dir in getEnv("ACC_CONTENT_DIRS").split(':'):
    if dir != "": result.add(dir)

suite "Direct loaders give the tree of the JsonNode path":
  test "YAML inputs":
    for i, data in yaml_cases:
      checkpoint "YAML: " & data.escape
      check compare("yaml " & $i, "x.yaml", data) == ""

  test "JSON inputs":
    for i, data in json_cases:
      checkpoint "JSON: " & data.escape
      check compare("json " & $i, "x.json", data) == ""

  test "JSON inputs read as YAML, as a .yaml file holding JSON is":
    for i, data in json_cases:
      checkpoint "YAML: " & data.escape
      check compare("json as yaml " & $i, "x.yaml", data) == ""

  test "nesting deep enough to reach std/json's depth limit":
    for depth in [999, 1000, 1001, 1002]:
      check compare("depth json " & $depth, "x.json", "[".repeat(depth) & "]".repeat(depth)) == ""
      check compare("depth yaml " & $depth, "x.yaml", "[".repeat(200) & "]".repeat(200)) == ""

  test "the old path's exceptions for what it rejects":
    expect YamlConstructionError: discard loadContent("x.yaml", "a: !!int abc\n")
    expect YamlParserError: discard loadContent("x.yaml", "a: [1, 2\n")
    expect JsonParsingError: discard loadContent("x.json", "a: 1")
    expect YamlConstructionError: discard loadContent("x.yaml", "a: *nope\n")
    expect YamlConstructionError: discard loadContent("x.yaml", "a: &x\n  b: *x\n")

  test "every content file of the sites in ACC_CONTENT_DIRS":
    # Load-only: these files are not in the frozen results, so all this
    # checks is that each of them loads.
    var files = 0
    for dir in corpus_dirs():
      for path in walkDirRec(dir):
        let lower = path.toLowerAscii
        if not (lower.endsWith(".yaml") or lower.endsWith(".yml") or lower.endsWith(".json")):
          continue
        if "/node_modules/" in path or "/.git/" in path: continue
        inc files
        checkpoint path
        let loaded = new_path(path, readFile(path))
        check loaded.error == ""
    if corpus_dirs().len > 0:
      check files > 0
      echo "  compared ", files, " files"

# ─── Reconciling with the context ───────────────────────────────────────
#
# The loader merges what it parsed into the context arena to arena. Run it
# over files that change, step by step, and compare the context after each
# step with what the JsonNode path it replaced, `mergePath(key,
# contentToJson(...))` as `parse` called it, left there.

import std/[random, tables, algorithm]
import accelerate/state as state_module
import accelerate/config
import accelerate/portable_path
import accelerate/types/context_store
import accelerate/action/internal_functions/key_stack
import ./content_fixture

type Pair = object
  dir: string
  state: State          ## loaded by yaml_loader.run, as a build does

proc content_extension(file: string): bool =
  let lower = file.toLowerAscii
  lower.endsWith(".yaml") or lower.endsWith(".yml") or lower.endsWith(".json")

proc new_pair(name: string): Pair =
  result.dir = getTempDir() / "acc_direct_loaders" / name / "content"
  removeDir(result.dir)
  createDir(result.dir)
  result.state = State(config: Config(), context: newContextStore())
  result.state.config.directories.content = result.dir

proc write(p: Pair, file, text: string) =
  createDir((p.dir / file).parentDir)
  writeFile(p.dir / file, text)

proc load(p: Pair) =
  tables.clear(p.state.source_texts)  # as at the end of a build
  yaml_loader.run(Step(extraConfig: %*{"glob": "**/*.{yml,yaml,json}"}), p.state)

proc read_all(p: Pair, label: string) =
  ## A page that reads everything, the same in both.
  let ctx = p.state.context
  discard ctx.track(label)
  discard ctx.arena.toJson(ctx.root)
  ctx.untrack()


proc fnv(text: string): string =
  ## FNV-1a, 64 bits: a digest that does not depend on Nim's own hash.
  var h = 0xcbf29ce484222325'u64
  for c in text:
    h = (h xor uint64(ord(c))) * 0x100000001b3'u64
  h.toHex.toLowerAscii

proc local(label, dir: string): string =
  ## A label without the temporary directory, which differs between machines,
  ## and is followed by \ on Windows.
  result = label.replace(dir & "/", "").replace(dir & DirSep, "")
  # The file's own path as well, as the frozen text has it.
  when defined(windows): result = result.replace('\\', '/')

proc paths(ctx: ContextStore): Table[NodeId, string] =
  ## Every node reachable from the root, or from the detached objects, by its
  ## path as JSON text. Read from the buffers, so nothing is recorded.
  let a = ctx.arena
  proc walk(t: var Table[NodeId, string], id: NodeId, path: JsonNode) =
    if id in t: return
    t[id] = $path
    let n = a.nodes[uint32(id)]
    case n.kind
    of nkObject:
      for i in 0'u32 ..< n.entryCount:
        let e = a.entries[n.entryOffset + i]
        var p = path.copy
        p.add(%a.readString(e.keyOffset, e.keyLen))
        t.walk(e.valueNode, p)
    of nkArray:
      for i in 0'u32 ..< n.childLen:
        var p = path.copy
        p.add(%int(i))
        t.walk(a.children[n.childOffset + i], p)
    else: discard
  result.walk(ctx.root, newJArray())
  result.walk(ctx.files, %["@files"])
  result.walk(ctx.partials, %["@partials"])

proc edge_name(a: Arena, id: NodeId, edge: uint32): string =
  ## The key or index an edge stands for, as the node has it now.
  if edge == NoEdge: return ""
  let n = a.nodes[uint32(id)]
  case n.kind
  of nkObject:
    if edge < n.entryCount:
      let e = a.entries[n.entryOffset + edge]
      return "." & a.readString(e.keyOffset, e.keyLen)
  of nkArray: return "[" & $edge & "]"
  else: discard
  "#" & $edge

proc records_text(ctx: ContextStore, dir: string, writes: bool): string =
  ## The reads or the writes, in order, by consumer and node path. A node no
  ## longer reachable is `<detached>`.
  let a = ctx.arena
  let at = ctx.paths
  for r in a.accesses:
    if (r.kind == akWrite) != writes: continue
    result.add(ctx.consumer_label(r.consumerId).local(dir) & " " &
               at.getOrDefault(r.nodeId, "<detached>") & a.edge_name(r.nodeId, r.edge) & "\n")

proc origins_text(ctx: ContextStore, dir: string): string =
  ## For each reachable node with an origin, in path order: the chain of the
  ## files and steps it came from, the latest first.
  let a = ctx.arena
  var lines: seq[string]
  for id, path in ctx.paths:
    let chain = a.originHistory(id)
    if chain.len == 0: continue
    var sources: seq[string]
    for o in chain:
      let origin = a.getOrigin(o)
      sources.add($origin.format & " " & a.getSourcePath(origin.sourceId).local(dir))
    lines.add(path & " <- " & sources.join(" <- "))
  lines.sort()
  lines.join("\n")

proc short(text: string): string =
  ## The text itself, or a digest of it when it is too long to read.
  if text.len <= 300: return text
  result = "fnv " & fnv(text)
  undigested[result] = text

proc state_text(ctx: ContextStore, dir: string): JsonNode =
  ## What a build can see of the context, other than reads: the tree, the
  ## consumers, the writes by path, what each loader invalidates, and where
  ## each node came from. Nothing of how the arena lays it out.
  var stale = newJObject()
  for label in ctx.consumer_names:
    if label.startsWith("@load "):
      var labels: seq[string]
      for id in ctx.arena.invalidatedBy(ctx.consumer(label)):
        labels.add(ctx.consumer_label(id).local(dir))
      stale[label.local(dir)] = %short($labels.sorted)
  var consumers: seq[string]
  for label in ctx.consumer_names: consumers.add(label.local(dir))
  %*{"tree": short($ctx.toJson), "consumers": short($consumers),
     "writes": short(ctx.records_text(dir, writes = true)),
     "stale": stale, "origins": short(ctx.origins_text(dir))}

proc frozen_state(p: Pair): string =
  ## What the context holds, to compare with what the JsonNode path left, and
  ## the reads the loader made, which were fewer than the old path's.
  var j = p.state.context.state_text(p.dir)
  j["reads"] = %short(p.state.context.records_text(p.dir, writes = false))
  $j

proc check_sequence(name: string, files: openArray[(string, seq[string])]) =
  ## Load each file's versions in turn, all files at each step, with a page
  ## reading everything in between, and compare after every step.
  var p = new_pair(name)
  var steps = 0
  for (_, versions) in files: steps = max(steps, versions.len)
  for i in 0 ..< steps:
    for (file, versions) in files:
      if i < versions.len:
        if versions[i] == "<gone>": removeFile(p.dir / file)
        else: p.write(file, versions[i])
    p.load()
    checkpoint name & ", step " & $i
    check matches_frozen(name & ", step " & $i, p.frozen_state)
    p.read_all("@page step " & $i)

var r = initRand(20261221)
  ## Random content, the same in every run.

proc scalar(): JsonNode =
  case r.rand(5)
  of 0: newJInt(r.rand(3))
  of 1: newJFloat(float(r.rand(3)) / 2)
  of 2: newJString(["a", "b", "", "a longer string value"][r.rand(3)])
  of 3: newJBool(r.rand(1) == 0)
  of 4: newJNull()
  else: newJString($r.rand(1000))
proc tree(depth: int): JsonNode =
  if depth <= 0 or r.rand(2) == 0: return scalar()
  if r.rand(1) == 0:
    result = newJArray()
    for i in 0 ..< r.rand(4): result.add(tree(depth - 1))
  else:
    result = newJObject()
    for i in 0 ..< r.rand(4): result[["a", "b", "c", "d", "e"][r.rand(4)]] = tree(depth - 1)
proc mutate(j: JsonNode, depth: int): JsonNode =
  ## A copy with one random change somewhere, or several.
  result = j.copy
  case r.rand(9)
  of 0: return tree(depth)
  of 1: return scalar()
  else: discard
  case result.kind
  of JArray:
    if result.len > 0 and r.rand(2) == 0: result.elems.setLen(r.rand(result.len - 1))
    elif r.rand(1) == 0: result.add(tree(depth))
    if result.len > 0:
      let i = r.rand(result.len - 1)
      result.elems[i] = mutate(result.elems[i], depth - 1)
  of JObject:
    let keys = toSeq(result.keys)
    if keys.len > 0 and r.rand(3) == 0: result.delete(keys[r.rand(keys.len - 1)])
    elif r.rand(2) == 0: result[["a", "b", "c", "f"][r.rand(3)]] = tree(depth)
    elif keys.len > 1 and r.rand(1) == 0:
      var reordered = newJObject()
      for k in keys.reversed: reordered[k] = result[k]
      result = reordered
    let left = toSeq(result.keys)
    if left.len > 0:
      let k = left[r.rand(left.len - 1)]
      result[k] = mutate(result[k], depth - 1)
  else: discard

suite "Reconciling arena to arena, as the JsonNode path did":
  test "a value changed":
    check_sequence("value", [("posts.yaml", @[
      "- slug: first\n  title: One\n- slug: second\n  title: Two\n",
      "- slug: first\n  title: Renamed\n- slug: second\n  title: Two\n",
      "- slug: first\n  title: Renamed\n- slug: second\n  title: Two\n",
      "- slug: first\n  title: A much longer title than the slot it had\n- slug: second\n  title: ''\n",
      "- slug: first\n  title: 1\n- slug: second\n  title: 1.5\n",
      "- slug: first\n  title: 2\n- slug: second\n  title: -0.0\n",
      "- slug: first\n  title: true\n- slug: second\n  title: ~\n"])])

  test "keys added, removed and reordered":
    check_sequence("keys", [("site.yaml", @[
      "name: x\nurl: y\n", "name: x\nurl: y\nlang: sv\n", "url: y\nname: x\nlang: sv\n",
      "url: y\nlang: sv\n", "url: y\nlang: sv\n", "nested: {a: 1, b: 2}\n",
      "nested: {b: 2, a: 1}\n", "nested: {b: 3, a: 1, c: 0}\n"])])

  test "arrays grown and shrunk":
    check_sequence("arrays", [("list.yaml", @[
      "[1, 2]", "[1, 2, 3]", "[1, 2, 3, 4, 5, 6, 7, 8, 9]", "[1]", "[]", "[[1], [2, 3]]",
      "[[1, 2], [3]]", "[[1, 2], [3], {a: [x]}]", "[[1, 2], [3], {a: [x, y]}]"])])

  test "kinds changed":
    check_sequence("kinds", [("thing.yaml", @[
      "a: 1", "a: x", "a: [x]", "a: {x: 1}", "a: ~", "[a]", "a", "{}", "a: {x: {y: [1]}}",
      "a: {x: {y: 1}}", "a: {x: [{y: 1}]}"])])

  test "files emptied and removed":
    check_sequence("emptied", [
      ("a.yaml", @["x: 1\n", "", "x: 2\n", "# nothing\n", "---\n", "x: 1\n"]),
      ("b.json", @["{\"y\": [1, 2]}", "", "  \n", "{\"y\": [1]}", "{\"y\": []}", "[]"])])

  test "files that share a key":
    check_sequence("shared", [
      ("shop.yaml", @["name: shop\n", "name: renamed\n", "name: renamed\n", "name: x\nlist: 1\n"]),
      ("shop/list.yaml", @["title: list\n", "title: list\n", "title: other\nmore: 1\n", "title: l\n"])])

  test "aliases, repeated keys, wide objects and multi-document files":
    var wide, wider: string
    for i in 0 ..< 40: wide.add("k" & $i & ": " & $i & "\n")
    for i in 0 ..< 40: wider.add("k" & $i & ": " & $(i mod 7) & "\n")
    check_sequence("yaml", [
      ("alias.yaml", @["a: &x {b: [1, 2]}\nc: *x\n", "a: &x {b: [1, 3]}\nc: *x\nd: *x\n",
                       "a: &x {b: [1, 3]}\nc: *x\nd: *x\n", "a: &x [1]\nc: *x\nd: *x\n"]),
      ("dup.yaml", @["a: 1\nb: 2\na: 3\n", "a: 1\nb: 2\na: 4\n", "a: {x: 1}\nb: 2\na: [1]\n"]),
      ("wide.yaml", @[wide, wider, wider & "extra: 1\n", wide]),
      ("multi.yaml", @["--- a\n--- b\n", "--- a\n--- c\n--- d\n", "x: 1\n", "---\nx: 1\n--- y\n"])])

  test "JSON files":
    check_sequence("json", [("data.json", @[
      "{\"a\": [1, 2.5, \"x\", true, null]}", "{\"a\": [1, 2.5, \"y\", false, null, {}]}",
      "{\"a\": [1, 2.5]}", "{\"b\": 99999999999999999999999}", "[1, 2]", ""])])

  test "random content and random changes":
    for round in 0 ..< 40:
      var versions: array[3, seq[string]]
      var docs = [tree(4), tree(4), tree(4)]
      docs[0] = %*{"x": docs[0]}  # a.yaml holds a mapping, so that a/b.yaml can go in it
      for step in 0 ..< 8:
        for f in 0 .. 2:
          versions[f].add(if f == 0: docs[f].pretty else: $docs[f])
          docs[f] = mutate(docs[f], 4)
          if f == 0 and docs[0].kind != JObject: docs[0] = %*{"x": docs[0]}
      check_sequence("random " & $round, [("a.yaml", versions[0]), ("a/b.yaml", versions[1]),
                                          ("c.json", versions[2])])

suite "Content files load in the order of their paths":
  test "not in the order they were made in, which the filesystem may keep":
    var p = new_pair("order")
    # Made against the order of their paths, and the order of their names
    # against that of their keys: `b.yaml` before `b/c.yaml`, but `b-x.yaml`
    # before `b.yaml`, since - is below . and /.
    for (file, text) in [("z.yaml", "z: 1\n"), ("posts/z.yaml", "title: z\n"),
                         ("b/c.yaml", "from: b/c\n"), ("posts/a.yaml", "title: a\n"),
                         ("b.yaml", "c: {from: b, only: b}\nd: 1\n"),
                         ("posts/m.json", "{\"title\": \"m\"}"), ("b-x.yaml", "x: 1\n"),
                         ("a.yaml", "a: 1\n")]:
      p.write(file, text)
    p.load()
    let tree = p.state.context.toJson
    var top, posts: seq[string]
    for key, _ in tree: top.add(key)
    for key, _ in tree["posts"]: posts.add(key)
    check top == @["a", "b-x", "b", "posts", "z"]
    check posts == @["a", "m", "z"]
    # b/c.yaml comes after b.yaml, and replaces what b.yaml had at b.c.
    check tree["b"]["c"] == %*{"from": "b/c"}
    check tree["b"]["d"] == %1

suite "Loading a file is all or nothing, and an unchanged one changes nothing":
  type Snapshot = object
    nodes: int
    strings: seq[byte]
    entries: seq[Entry]
    children: seq[NodeId]
    keyIndex: seq[uint32]
    origins: seq[Origin]
    sources: seq[string]
    log: seq[AccessRecord]
    cleared: Table[uint32, int]
    consumers: seq[string]

  proc snapshot(ctx: ContextStore): Snapshot =
    Snapshot(nodes: ctx.arena.nodeCount, strings: ctx.arena.strings,
             entries: ctx.arena.entries, children: ctx.arena.children,
             keyIndex: ctx.arena.keyIndex, origins: ctx.arena.origins,
             sources: ctx.arena.sources, log: ctx.arena.tracking.accesses,
             cleared: ctx.arena.tracking.cleared, consumers: ctx.consumer_names)

  proc same(a, b: Snapshot): bool =
    a.nodes == b.nodes and a.strings == b.strings and a.entries == b.entries and
      a.children == b.children and a.keyIndex == b.keyIndex and a.origins == b.origins and
      a.sources == b.sources and a.log == b.log and a.cleared == b.cleared and
      a.consumers == b.consumers

  test "a file that does not parse leaves the context as it was":
    for (file, good, bad, error) in [
        ("posts.yaml", "- a: 1\n- b: [x, y]\n", "- a: 1\n- b: [x, y\n", "YamlParserError"),
        ("posts.yaml", "- a: 1\n- b: [x, y]\n", "- a: 1\n- b: !!int x\n", "YamlConstructionError"),
        ("posts.yaml", "- a: 1\n- b: [x, y]\n", "- a: 1\n- b: *nope\n", "YamlConstructionError"),
        ("posts.json", "[{\"a\": 1}]", "[{\"a\": 1}, {\"b\": [1, 2}]", "JsonParsingError"),
        ("posts.json", "[{\"a\": 1}]", "[{\"a\": 2}] trailing", "JsonParsingError")]:
      var p = new_pair("all or nothing")
      p.write(file, good)
      p.load()
      p.read_all("@page reader")
      let before = p.state.context.snapshot
      p.write(file, bad)
      tables.clear(p.state.source_texts)
      var raised = ""
      try: yaml_loader.run(Step(extraConfig: %*{"glob": "**/*.{yml,yaml,json}"}), p.state)
      except CatchableError as e: raised = $e.name
      checkpoint file & ": " & bad
      check raised == error
      check same(before, p.state.context.snapshot)

  test "reloading an unchanged file adds nothing and writes nothing":
    var wide: string
    for i in 0 ..< 40: wide.add("k" & $i & ": [" & $i & ", x]\n")
    for (file, text) in [
        ("posts.yaml", "- slug: first\n  tags: [a, b]\n  meta: {n: 1, f: 1.5, t: true, z: ~}\n"),
        ("alias.yaml", "a: &x {b: [1, 2]}\nc: *x\n"),
        ("wide.yaml", wide),
        ("multi.yaml", "--- a\n---\nb: 1\n"),
        ("data.json", "{\"a\": [1, 2.5, \"x\", true, null, {\"b\": []}]}"),
        ("empty.json", "")]:
      checkpoint file
      var p = new_pair("no growth")
      p.write(file, text)
      p.load()
      p.read_all("@page reader")
      let ctx = p.state.context
      let loader = ctx.consumer("@load " & p.dir / file)
      proc others(log: seq[AccessRecord]): seq[AccessRecord] =
        log.filterIt(it.consumerId != loader)
      let before = ctx.snapshot
      let log = ctx.arena.accesses.others
      for i in 1 .. 5:
        tables.clear(p.state.source_texts)
        yaml_loader.run(Step(extraConfig: %*{"glob": "**/*.{yml,yaml,json}"}), p.state)
        check ctx.arena.nodeCount == before.nodes
        check ctx.arena.strings == before.strings
        check ctx.arena.entries == before.entries
        check ctx.arena.children == before.children
        check ctx.arena.writeSet(loader).len == 0
        check ctx.arena.accesses.others == log
      check ctx.arena.invalidatedBy(loader).len == 0

  test "NaN is written again on every load, as before, and still adds nothing":
    var p = new_pair("nan")
    p.write("n.yaml", "a: .nan\nb: 1\n")
    p.load()
    let nodes = p.state.context.arena.nodeCount
    let strings = p.state.context.arena.strings
    for i in 1 .. 3:
      p.load()
      check matches_frozen("nan, load " & $i, p.frozen_state)
      check p.state.context.arena.nodeCount == nodes
      check p.state.context.arena.strings == strings
      check p.state.context.arena.writeSet(
        p.state.context.consumer("@load " & p.dir / "n.yaml")).len == 1

# ─── Putting back what a selective build set aside ──────────────────────
#
# `put_back` merges the nodes a selective build made into those it set aside.
# It used to turn them into a JsonNode first, and content was loaded with
# `mergePath` of a JsonNode. What that left is frozen: the same context, the
# same stale pages, and the same pages for the build after. Not the same
# nodes: `put_back` binds the nodes the build made where the old one made
# copies of them, so it may make fewer.

type Scenario = object
  first, second: seq[(seq[string], JsonNode)]
  script: JsonNode   ## what a script writes, or nil
  reads: seq[seq[string]]

proc play(s: Scenario): ContextStore =
  ## A build that loads everything, pages that read, then one that loads
  ## only `second` and settles.
  let ctx = newContextStore()
  for (key, value) in s.first:
    discard ctx.track("@load " & key.join("/"))
    # As parse does: the file's origin on what it creates.
    let origin = ctx.arena.registerOrigin(sfYaml, key.join("/"))
    ctx.arena.pushOrigin(origin)
    ctx.load(key, value)
    ctx.arena.popOrigin()
    ctx.untrack()
  discard ctx.track("@page everything")
  discard ctx.arena.toJson(ctx.root)
  ctx.untrack()
  for i, path in s.reads:
    discard ctx.track("@page " & $i)
    let node = ctx.lookupPath(path)
    if node != InvalidNodeId: discard ctx.arena.toJson(node)
    ctx.untrack()
  ctx.sets_aside = true
  for (key, _) in s.second.sortedByIt(it[0].len):
    ctx.untracked:
      if ctx.lookupPath(key) != InvalidNodeId: ctx.set_aside(key, ctx.arena.newObj())
  for (key, value) in s.second:
    let loader = ctx.track("@load " & key.join("/"))
    # As parse does: the file's origin on what it creates.
    let origin = ctx.arena.registerOrigin(sfYaml, key.join("/"))
    ctx.arena.pushOrigin(origin)
    ctx.load(key, value)
    ctx.arena.popOrigin()
    ctx.untrack()
    if ctx.is_aside(key): ctx.arena.clearTracking(loader)
  if s.script != nil:
    discard ctx.track("@script s.js -> page.html")
    ctx.applyScriptChanges(s.script)
    ctx.untrack()
  # A step that reads what was loaded, as @markdown does.
  discard ctx.track("@step reader")
  discard ctx.arena.toJson(ctx.root)
  ctx.untrack()
  discard ctx.track("@context")
  ctx.put_back()
  ctx.untrack()
  ctx

proc next_build(ctx: ContextStore, s: Scenario): HashSet[string] =
  ## The pages that a build after it renders, when it loads `second` changed
  ## once more.
  discard ctx.track("@page after")
  discard ctx.arena.toJson(ctx.root)
  ctx.untrack()
  var writers: HashSet[uint32]
  for (key, value) in s.second:
    writers.incl(ctx.track("@load " & key.join("/")))
    # A script can have made what holds the key a list, which raises.
    let changed = if value.kind == JObject: %*{"changed": 1} else: %*[1]
    try: ctx.load(key, changed)
    except ValueError: discard
    ctx.untrack()
  for id in ctx.arena.invalidatedBy(writers):
    if ctx.consumer_label(id).startsWith("@page "): result.incl(ctx.consumer_label(id))

proc labels(ctx: ContextStore, ids: HashSet[uint32]): seq[string] =
  for id in ids: result.add(ctx.consumer_label(id))
  result.sort()

proc compare_put_back(key: string, s: Scenario): seq[string] =
  if key notin frozen: return @["nothing frozen for " & key]
  let old = parseJson(frozen[key])
  let b = s.play()
  if short($b.toJson) != old["context"].getStr:
    result.add("toJson: " & old["context"].getStr & " / " & $b.toJson)
  if %b.labels(b.arena.invalidatedBy(b.consumer("@context"))) != old["stale"]:
    result.add("stale pages")
  if b.arena.nodeCount > old["nodes"].getInt: result.add("more nodes")
  if %toSeq(b.next_build(s)).sorted != old["next"]: result.add("pages of the next build")

suite "Putting back what was set aside, as the JsonNode path did":
  test "by hand":
    let posts = %*[{"slug": "a", "title": "One"}, {"slug": "b", "title": "Two"}]
    let site = %*{"name": "x", "nav": ["a", "b"]}
    let list = %*{"title": "list", "items": [1, 2]}
    let base = @[(@["posts"], posts), (@["site"], site), (@["shop"], %*{"name": "s"}),
                 (@["shop", "list"], list)]
    let reads = @[@["posts"], @["site", "name"], @["site", "nav"], @["shop", "list", "items"]]
    var case_number = 0
    for second in [
        @[(@["posts"], posts)],
        @[(@["posts"], %*[{"slug": "a", "title": "Renamed"}, {"slug": "b", "title": "Two"}])],
        @[(@["posts"], %*[{"slug": "a", "title": "One"}])],
        @[(@["posts"], %*[{"slug": "a", "title": "One"}, {"slug": "b", "title": "Two"}, {"slug": "c"}])],
        @[(@["posts"], %*{"not": "a list"})],
        @[(@["site"], %*{"nav": ["a", "b"], "name": "x"})],
        @[(@["site"], %*{"name": "y", "nav": ["a", {"b": 1}]})],
        @[(@["shop"], %*{"name": "s"}), (@["shop", "list"], %*{"title": "other", "items": [1]})],
        @[(@["shop", "list"], %*{"title": "list", "items": [1, 2, 3]})],
        @[(@["brand", "new"], %*{"v": 1})]]:
      for script in [nil, %*{"shop": {"name": "s", "list": {"title": "by script"}}},
                     %*{"posts": [{"slug": "z"}]}, %*{"fresh": 1}]:
        checkpoint $second & " " & (if script.isNil: "no script" else: $script)
        inc case_number
        check compare_put_back("put back " & $case_number,
                               Scenario(first: base, second: second, script: script,
                                        reads: reads)).len == 0

  test "at random":
    let keys = @[@["a"], @["a", "b"], @["c"], @["d"]]
    for round in 0 ..< 300:
      var s: Scenario
      for key in keys:
        var value = tree(4)
        if key == @["a"]: value = %*{"x": value, "y": tree(2)}
        s.first.add((key, value))
      for (key, value) in s.first:
        if r.rand(2) > 0:
          var changed = if r.rand(3) == 0: value else: mutate(value, 4)
          if key == @["a"] and changed.kind != JObject: changed = %*{"x": changed}
          s.second.add((key, changed))
      if r.rand(2) == 0:
        let top = ["a", "c", "d", "e"][r.rand(3)]
        s.script = %*{top: tree(3)}
      for i in 0 ..< 4:
        var path = keys[r.rand(keys.len - 1)]
        if r.rand(1) == 0: path.add(["x", "y", "b", "a"][r.rand(3)])
        s.reads.add(path)
      checkpoint $round
      let found = compare_put_back("put back at random " & $round, s)
      check found.len == 0
      if found.len > 0: echo "    ", found
