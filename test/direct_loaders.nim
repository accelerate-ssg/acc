## The content loaders build arena nodes straight from the parsers. They have
## to give what the JsonNode path gave: `fromJson(contentToJson(...))`.
##
## Besides the inputs below, every .yaml, .yml and .json file under the
## directories in ACC_CONTENT_DIRS (separated by ':') is compared, without
## being copied anywhere.

import std/[json, math, os, sequtils, sets, strutils, unittest]
import yaml/[native, parser]
import arena_context_store
import accelerate/action/internal_functions/yaml_loader

proc same_value(a: Arena, x: NodeId, b: Arena, y: NodeId): bool =
  ## The same tree, whatever the ids: kinds, values, keys and their order.
  ## Floats compare by their bits, so that -0.0 is not 0.0, and NaN is NaN.
  let n = a.nodes[uint32(x)]
  let m = b.nodes[uint32(y)]
  if n.kind != m.kind: return false
  case n.kind
  of nkNull: true
  of nkBool: n.boolVal == m.boolVal
  of nkInt: n.intVal == m.intVal
  of nkFloat:
    (n.floatVal.isNaN and m.floatVal.isNaN) or
      cast[uint64](n.floatVal) == cast[uint64](m.floatVal)
  of nkString:
    a.readString(n.strOffset, n.strLen) == b.readString(m.strOffset, m.strLen)
  of nkArray:
    if n.childLen != m.childLen: return false
    for i in 0'u32 ..< n.childLen:
      if not same_value(a, a.children[n.childOffset + i], b, b.children[m.childOffset + i]):
        return false
    true
  of nkObject:
    if n.entryCount != m.entryCount: return false
    for i in 0'u32 ..< n.entryCount:
      let e = a.entries[n.entryOffset + i]
      let f = b.entries[m.entryOffset + i]
      if a.readString(e.keyOffset, e.keyLen) != b.readString(f.keyOffset, f.keyLen) or
         not same_value(a, e.valueNode, b, f.valueNode):
        return false
    true

proc same_node(n, m: Node): bool =
  ## Node records alike, field by field.
  if n.kind != m.kind: return false
  case n.kind
  of nkNull: true
  of nkBool: n.boolVal == m.boolVal
  of nkInt: n.intVal == m.intVal
  of nkFloat: cast[uint64](n.floatVal) == cast[uint64](m.floatVal) or
              (n.floatVal.isNaN and m.floatVal.isNaN)
  of nkString: n.strOffset == m.strOffset and n.strLen == m.strLen and n.strCap == m.strCap
  of nkArray: n.childOffset == m.childOffset and n.childLen == m.childLen and
              n.childCap == m.childCap
  of nkObject: n.entryOffset == m.entryOffset and n.entryCount == m.entryCount and
               n.entryCap == m.entryCap and n.indexOffset == m.indexOffset

proc same_arena*(a, b: Arena): bool =
  ## Every buffer alike: what one did to its arena, the other did to its own.
  if a.nodes.len != b.nodes.len: return false
  for i in 0 ..< a.nodes.len:
    if not same_node(a.nodes[i], b.nodes[i]): return false
  a.strings == b.strings and a.entries == b.entries and a.children == b.children and
    a.keyIndex == b.keyIndex and a.stringFreeList == b.stringFreeList and
    a.sources == b.sources and a.origins == b.origins and
    a.nodeOrigins == b.nodeOrigins and a.accesses == b.accesses

proc has_nil(j: JsonNode, open: var HashSet[pointer]): bool =
  ## A nil or a cycle: what an undefined or recursive alias leaves.
  if j.isNil or cast[pointer](j) in open: return true
  open.incl(cast[pointer](j))
  defer: open.excl(cast[pointer](j))
  case j.kind
  of JArray: j.elems.anyIt(it.has_nil(open))
  of JObject: toSeq(j.pairs).anyIt(it[1].has_nil(open))
  else: false

type Outcome = object
  error: string     ## the exception's type, empty when it loaded
  arena: Arena
  root: NodeId

proc old_path(path, data: string): Outcome =
  result.arena = initArena()
  try:
    let j = contentToJson(path, data)
    var open: HashSet[pointer]
    if j.has_nil(open):
      result.error = "nil"
    else:
      result.root = result.arena.fromJson(j)
  except CatchableError as e:
    result.error = $e.name

proc new_path(path, data: string): Outcome =
  try:
    let (arena, root) = loadContent(path, data)
    result.arena = arena
    result.root = root
  except CatchableError as e:
    result.error = $e.name

proc compare(path, data: string): string =
  ## Empty when the two agree, otherwise what differs.
  let old = old_path(path, data)
  let new = new_path(path, data)
  if old.error == "nil":
    # The old path cannot go on with this; the new one rejects it.
    if new.error != "YamlConstructionError":
      return "a nil or cycle in the old tree, and the new path gave " &
        (if new.error == "": "a tree" else: new.error)
    return ""
  if old.error != new.error:
    return "old: " & (if old.error == "": "a tree" else: old.error) &
      ", new: " & (if new.error == "": "a tree" else: new.error)
  if old.error == "" and not same_value(old.arena, old.root, new.arena, new.root):
    return "different trees: " & $old.arena.toJson(old.root) & " and " &
      $new.arena.toJson(new.root)
  if old.error == "":
    # Through the LoadProc, into an arena that tracks, the old and the new
    # loader leave the same arena behind, record for record.
    var a = initArena()
    var b = initArena()
    a.pushConsumer(7)
    b.pushConsumer(7)
    let oid = a.registerOrigin(sfYaml, path)
    a.pushOrigin(oid)
    discard a.fromJson(contentToJson(path, data))
    a.popOrigin()
    discard b.yamlLoad(data, path)
    if not same_arena(a, b):
      return "yamlLoad leaves a different arena than fromJson did"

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
    for data in yaml_cases:
      checkpoint "YAML: " & data.escape
      check compare("x.yaml", data) == ""

  test "JSON inputs":
    for data in json_cases:
      checkpoint "JSON: " & data.escape
      check compare("x.json", data) == ""

  test "JSON inputs read as YAML, as a .yaml file holding JSON is":
    for data in json_cases:
      checkpoint "YAML: " & data.escape
      check compare("x.yaml", data) == ""

  test "nesting deep enough to reach std/json's depth limit":
    for depth in [999, 1000, 1001, 1002]:
      check compare("x.json", "[".repeat(depth) & "]".repeat(depth)) == ""
      check compare("x.yaml", "[".repeat(200) & "]".repeat(200)) == ""

  test "the old path's exceptions for what it rejects":
    expect YamlConstructionError: discard loadContent("x.yaml", "a: !!int abc\n")
    expect YamlParserError: discard loadContent("x.yaml", "a: [1, 2\n")
    expect JsonParsingError: discard loadContent("x.json", "a: 1")
    expect YamlConstructionError: discard loadContent("x.yaml", "a: *nope\n")
    expect YamlConstructionError: discard loadContent("x.yaml", "a: &x\n  b: *x\n")

  test "every content file of the sites in ACC_CONTENT_DIRS":
    var files = 0
    for dir in corpus_dirs():
      for path in walkDirRec(dir):
        let lower = path.toLowerAscii
        if not (lower.endsWith(".yaml") or lower.endsWith(".yml") or lower.endsWith(".json")):
          continue
        if "/node_modules/" in path or "/.git/" in path: continue
        inc files
        checkpoint path
        check compare(path, readFile(path)) == ""
    if corpus_dirs().len > 0:
      check files > 0
      echo "  compared ", files, " files"
