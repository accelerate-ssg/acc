## The values that steps such as `@markdown` work on, found as they are
## stored rather than searched for afterwards.
##
## A step declares a test, on a value's path and on its text. Whatever
## stores a value into the context has every declared test run on it, and
## each test keeps the slots it passed in. The step then takes its list.
##
## The content loader (`@yaml`, `@json`) tests each value as the parser creates it, with a
## `LoadVisitor`, and records the slots once the file is merged. A script's
## changes are tested after they are stored: each value the merge wrote, and
## each subtree it bound new, by walking what is at that path (`test_subtree`).
## What a script left as it was is not tested again. A step that converted a value removes
## its slot from every list (`converted`), and does not test what it wrote.
##
## A slot is where a value is: its path from the root, and the node that was
## there when it was tested. A slot whose path now leads to another node, or
## to none, was replaced or removed since, and is skipped. A path that is
## stored again keeps its place in the list, so a list is in the order the
## values were first stored at.
##
## The lists last for one build. A build that loads only changed content has
## the values of the files it did not load already converted, from the build
## that did.

import std/tables
import arena_context_store

type
  Segment* = object
    ## One step of a path: a key of an object, or an index of an array.
    key*: string
    index*: int  ## -1 for a key.

  Slot* = object
    segments*: seq[Segment]
    node*: NodeId

  ValueTest* = object
    ## A value passes when either test does.
    path*: proc (path: string): bool {.closure.}
      ## The path as `.key.key[2].key`, with a leading dot.
    content*: proc (content: string): bool {.closure.}
      ## A scalar's text: a string as it is, other scalars as JSON writes them, null as `null`.

  TestList = object
    name: string
    test: ValueTest
    slots: seq[Slot]  ## A removed one has InvalidNodeId.
    places: Table[string, int]

  ValueTests* = object
    lists: seq[TestList]
    walked: int  ## Scalars a walk has tested, see `walked`.

proc key_segment*(key: string): Segment = Segment(key: key, index: -1)

proc path_text*(segments: openArray[Segment]): string =
  for segment in segments:
    if segment.index < 0: result.add("." & segment.key)
    else: result.add("[" & $segment.index & "]")

const MaxLists = 256  ## What a `set[uint8]` of them holds.

proc declare*(tests: var ValueTests, name: string, test: ValueTest) =
  ## Steps that declare the same name share one list, so the name says what
  ## the test is.
  for list in tests.lists:
    if list.name == name: return
  if tests.lists.len == MaxLists:
    raise newException(ValueError, "more than " & $MaxLists & " value tests")
  tests.lists.add(TestList(name: name, test: test))

proc clear*(tests: var ValueTests) =
  tests.lists = @[]
  tests.walked = 0

proc walked*(tests: ValueTests): int =
  ## How many scalars were tested by walking a tree already stored, rather
  ## than as they were stored, since the tests were declared.
  tests.walked

proc has_slots(tests: ValueTests): bool =
  for list in tests.lists:
    if list.slots.len > 0: return true

proc any*(tests: ValueTests): bool = tests.lists.len > 0

proc slots*(tests: ValueTests, name: string): seq[Slot] =
  ## A copy of a list, in order, without the slots that were removed.
  for list in tests.lists:
    if list.name == name:
      for slot in list.slots:
        if slot.node != InvalidNodeId: result.add(slot)

proc leaf_text*(arena: Arena, node: NodeId): string =
  ## What a scalar is tested and converted as.
  case arena.kind(node)
  of nkString: arena.getStr(node)
  of nkInt: $arena.getInt(node)
  of nkBool: $arena.getBool(node)
  of nkFloat: $arena.getFloat(node)
  else: "null"  # Containers are walked into, never tested.

proc passes(list: TestList, path, text: string): bool {.inline.} =
  list.test.path(path) or list.test.content(text)

proc set_result(list: var TestList, path: string, segments: seq[Segment],
                node: NodeId, passes: bool) =
  ## A value that passes takes the slot at its path, or a new one at the end;
  ## one that fails removes the slot at its path.
  let place = list.places.getOrDefault(path, -1)
  if passes:
    let slot = Slot(segments: segments, node: node)
    if place < 0:
      list.places[path] = list.slots.len
      list.slots.add(slot)
    else:
      list.slots[place] = slot
  elif place >= 0:
    list.slots[place].node = InvalidNodeId

proc test_value(tests: var ValueTests, segments: seq[Segment], node: NodeId,
                text: string) =
  let path = segments.path_text
  inc tests.walked
  for list in tests.lists.mitems:
    list.set_result(path, segments, node, list.passes(path, text))

proc converted*(tests: var ValueTests, segments: openArray[Segment]) =
  ## The value at this path was converted: remove its slot from every list,
  ## so that no later step converts it again. A value stored at the path
  ## afterwards is tested as any other, and can take a slot again.
  let path = segments.path_text
  for list in tests.lists.mitems:
    let place = list.places.getOrDefault(path, -1)
    if place >= 0: list.slots[place].node = InvalidNodeId

proc test_subtree*(tests: var ValueTests, arena: Arena, segments: seq[Segment],
                   node: NodeId) =
  ## Run every test on each scalar at or below `node`, which is at `segments`.
  ## To be called with nothing tracking: these are no reads of a consumer's.
  if tests.lists.len == 0: return
  case arena.kind(node)
  of nkObject:
    for key, child in arena.objPairs(node):
      tests.test_subtree(arena, segments & key_segment(key), child)
  of nkArray:
    var index = 0
    for child in arena.arrItems(node):
      tests.test_subtree(arena, segments & Segment(index: index), child)
      inc index
  else:
    tests.test_value(segments, node, arena.leaf_text(node))

proc resolve*(arena: Arena, root: NodeId, segments: openArray[Segment]):
    tuple[container, node: NodeId] =
  ## The node at a path and the object or array it is in, or InvalidNodeId
  ## for both when the path leads nowhere.
  result = (InvalidNodeId, root)
  for segment in segments:
    let node = result.node
    let kind = arena.kind(node)
    var child = InvalidNodeId
    if segment.index < 0:
      if kind == nkObject: child = arena.objGet(node, segment.key)
    elif kind == nkArray and segment.index < arena.arrLen(node):
      child = arena.arrGet(node, segment.index)
    if child == InvalidNodeId: return (InvalidNodeId, InvalidNodeId)
    result = (node, child)

proc refresh_slots*(tests: var ValueTests, arena: Arena, root: NodeId,
                    keys: openArray[seq[string]]) =
  ## Find the node of each slot at or below one of these key paths again, by
  ## its path: for nodes that were bound somewhere else while they were tested,
  ## and are replaced since by the ones they were merged into. The values are
  ## the same, so they pass the same tests. A slot that was removed stays so.
  proc below(slot: Slot, keys: seq[string]): bool =
    if slot.segments.len < keys.len: return false
    for i, key in keys:
      if slot.segments[i].index >= 0 or slot.segments[i].key != key: return false
    true
  for list in tests.lists.mitems:
    for slot in list.slots.mitems:
      if slot.node == InvalidNodeId: continue
      for prefix in keys:
        if slot.below(prefix):
          slot.node = arena.resolve(root, slot.segments).node
          break

# ─── Testing values while a file is parsed ─────────────────────────────
#
# A parser that tells a visitor about each value as it creates it (the
# arena's `loadJson`, acc's `yamlToArena`) has the visitor below test each
# scalar there, once. The file is still in an arena of its own then, and may
# yet fail to parse or to merge, so what passed is buffered, and only turned
# into slots by `record` once the file is in the context.

type
  LoadedValue = object
    segments: seq[Segment]
    node: NodeId          ## In the file's own arena.
    passed: set[uint8]    ## The lists whose test it passed.

  LoadVisitor* = object
    ## Tests the values of one content file as they are parsed. The path is
    ## kept as the segments and as the text the tests are given, both reused
    ## from one value to the next.
    tests: ptr ValueTests
    base: int                ## The segments of the file's key.
    segments: seq[Segment]   ## Only the first `depth` are the path.
    depth: int
    path: string
    ends: seq[int]           ## The length of `path` before each segment.
    keep_failed: bool
      ## Whether a value that fails can lose a slot at its path, which only
      ## one merged into what is at the key already can.
    values: seq[LoadedValue]

proc init_load_visitor*(tests: var ValueTests, key: openArray[string],
                        existing: bool): LoadVisitor =
  ## For a file loaded at `key`. `existing`: whether something is at the key
  ## before the file is merged there.
  result.tests = addr tests
  result.keep_failed = existing and tests.has_slots
  for part in key:
    result.ends.add(result.path.len)
    result.path.add('.')
    result.path.add(part)
    result.segments.add(key_segment(part))
  result.base = key.len
  result.depth = key.len

proc push(v: var LoadVisitor): int =
  ## The segment entered, whose string is kept from the last value there.
  v.ends.add(v.path.len)
  if v.depth == v.segments.len: v.segments.add(Segment())
  inc v.depth
  result = v.depth - 1
  v.segments[result].key.setLen(0)

proc enterKey*(v: var LoadVisitor, key: openArray[char]) =
  let at = v.push()
  v.path.add('.')
  for c in key:
    v.path.add(c)
    v.segments[at].key.add(c)
  v.segments[at].index = -1

proc enterIndex*(v: var LoadVisitor, index: int) =
  let at = v.push()
  v.path.add('[')
  v.path.addInt(index)
  v.path.add(']')
  v.segments[at].index = index

proc leave*(v: var LoadVisitor) =
  v.path.setLen(v.ends.pop)
  dec v.depth

proc test_scalar(v: var LoadVisitor, arena: Arena, node: NodeId) =
  let text = arena.leaf_text(node)
  var
    passed: set[uint8]
    failed = false
  for i, list in v.tests[].lists:
    if list.passes(v.path, text): passed.incl(uint8(i))
    elif v.keep_failed and v.path in list.places: failed = true
  if passed != {} or failed:
    v.values.add(LoadedValue(segments: v.segments[0 ..< v.depth], node: node,
                             passed: passed))

proc scalar*(v: var LoadVisitor, arena: var Arena, node: NodeId) =
  ## Run every test on the scalar just created at the current path.
  v.test_scalar(arena, node)

proc walk(v: var LoadVisitor, arena: Arena, node: NodeId) =
  case arena.kind(node)
  of nkObject:
    for key, child in arena.objPairs(node):
      v.enterKey(key)
      v.walk(arena, child)
      v.leave()
  of nkArray:
    var index = 0
    for child in arena.arrItems(node):
      v.enterIndex(index)
      v.walk(arena, child)
      v.leave()
      inc index
  else:
    inc v.tests[].walked
    v.test_scalar(arena, node)

proc aliased*(v: var LoadVisitor, arena: Arena, node: NodeId) =
  ## A node that was parsed already is put at the current path as well, such
  ## as YAML's alias of an anchor: its scalars are tested at this path too.
  v.walk(arena, node)

proc start_over*(v: var LoadVisitor, arena: Arena, root: NodeId) =
  ## Forget what was buffered and test the parsed tree at `root` in one walk,
  ## for a file whose tree is not what the parser showed as it went, such as
  ## a YAML stream of several documents, which becomes an array of them.
  v.values.setLen(0)
  v.walk(arena, root)

proc record*(v: var LoadVisitor, file: Arena, file_root: NodeId, arena: Arena,
             root: NodeId) =
  ## Turn what was buffered into slots, in the order it was parsed, once the
  ## file is merged into the context at `root` of `arena`. A value whose node
  ## is not the one at its path in the file was replaced by a repeated key.
  ## To be called with nothing tracking, as `test_subtree`.
  for value in v.values:
    let at = file.resolve(file_root,
      value.segments.toOpenArray(v.base, value.segments.high)).node
    if at != value.node: continue
    let node = arena.resolve(root, value.segments).node
    if node == InvalidNodeId: continue
    let path = value.segments.path_text
    for i, list in v.tests[].lists.mpairs:
      list.set_result(path, value.segments, node, uint8(i) in value.passed)
  v.values.setLen(0)
