## The values that steps such as `@markdown` work on, found as they are
## stored rather than searched for afterwards.
##
## A step declares a test, on a value's path and on its text. Whatever
## stores a value into the context (the `@yaml` loader, a script's changes,
## the step itself when it writes) has every declared test run on it, and
## each test keeps the slots it passed in. The step then takes its list.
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

proc key_segment*(key: string): Segment = Segment(key: key, index: -1)

proc path_text*(segments: openArray[Segment]): string =
  for segment in segments:
    if segment.index < 0: result.add("." & segment.key)
    else: result.add("[" & $segment.index & "]")

proc declare*(tests: var ValueTests, name: string, test: ValueTest) =
  ## Steps that declare the same name share one list, so the name says what
  ## the test is.
  for list in tests.lists:
    if list.name == name: return
  tests.lists.add(TestList(name: name, test: test))

proc clear*(tests: var ValueTests) = tests.lists = @[]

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

proc test_value(tests: var ValueTests, segments: seq[Segment], node: NodeId,
                text: string) =
  let path = segments.path_text
  for list in tests.lists.mitems:
    let passes = list.test.path(path) or list.test.content(text)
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
