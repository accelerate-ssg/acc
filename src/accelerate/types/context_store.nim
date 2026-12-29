## The build context, backed by an arena instead of a JsonNode tree.
##
## JsonNode remains the exchange currency at most boundaries: values come in
## as JsonNode (scripts) and go out as JsonNode (template engines, the render
## state calculation), while the tree between those boundaries lives in the
## arena. Content files are parsed into an arena of their own and merged
## from there (`mergePath` with an arena). This is what later lets the arena track which
## consumer read which node, and answer what a changed file invalidates.
##
## Two write semantics exist because two did before:
##
##   setPlainPath — the std/json `{}=` behavior yaml_loader relied on when
##   state.context was a JsonNode: plain keys, missing intermediates become
##   objects, no array syntax, no empty-key skipping.
##
##   setAccPath — the State-level `{}=` behavior from global_state: `key[i]`
##   array syntax, empty atoms skipped, arrays padded with nulls up to the
##   index, missing intermediates vivified.
##
## Reads mirror the State-level `{}`: plain keys only, any miss or null
## yields JNull. Reads return materialized copies, never live views.

import std/[algorithm, json, sequtils, sets, strutils, tables, streams, times, os, options]
import regex

import ../logger
import arena_context_store
import ./render_state/content_lookup

type
  GitLookup* = object
    ## What this build has asked git, see git_filter.nim.
    root*: string
      ## The site's directory; git runs here. Empty until a build starts.
    ready*: bool
    prefix*: string
      ## The root's own path inside the repository ("" when it is the
      ## repository root, "site/" when the site is a subdirectory), from
      ## `git rev-parse --show-prefix`.
    shas*: Table[string, string]
      ## Absolute path -> short sha, resolved once per build.

  ContextStore* = ref object
    arena*: Arena
    root*: NodeId
    ## Consumer registry: the arena tracks consumers as bare uint32 ids,
    ## these map them to human-meaningful labels — "@load <file>",
    ## "@router <workflow>", "@step <module>", one per render item later.
    consumer_names*: seq[string]
    consumer_ids: Table[string, uint32]
    ## The pages the previous build routed, as (source, output) pairs:
    ## what route-set diffing compares against to find pages that
    ## appeared or disappeared.
    previous_outputs*: seq[tuple[source: string, output: string]]
    ## Values derived from files rather than loaded from content — the
    ## git_object_id filter's shas, keyed by the file's absolute path. A detached
    ## object, not bound under root, so templates and whole-context reads
    ## never see it; a page that reads an entry records the read like any
    ## other, which is what lets a changed file invalidate the page.
    files*: NodeId
    ## The partials pages asked for, keyed by engine and name, as
    ## `@liquid:partials/head.html`. Detached like `files`. A page reads the
    ## entry of each partial it asks for, found or not, and a change to a
    ## file that can go by that name writes it, which invalidates the page.
    ## `@content:<path>` entries are kept here too, for the static pages that
    ## found no mapping at a path (see `use_content_path`).
    partials*: NodeId
    git*: GitLookup
    ## The top-level keys that the `script:` steps of the last build wrote.
    script_keys*: seq[string]
    ## While a build that loads only changed content has not come to its pages:
    ## what was at the keys it loads and its scripts write. See `set_aside`.
    sets_aside*: bool
    aside: OrderedTable[seq[string], NodeId]
    ## Top-level keys that only the scripts of the last build wrote, which those
    ## of this one are not to find.
    hidden*: HashSet[string]

let path_regex = re2"^(.+)\[(\d*)\]$"

proc newContextStore*(): ContextStore =
  new(result)
  result.arena = initArena()
  result.root = result.arena.newObj()
  result.files = result.arena.newObj()
  result.partials = result.arena.newObj()
  result.consumer_names = @[]
  result.consumer_ids = initTable[string, uint32]()

proc consumer*(ctx: ContextStore, label: string): uint32 =
  ## Intern a consumer label. The same label always yields the same id.
  if label in ctx.consumer_ids:
    return ctx.consumer_ids[label]
  result = uint32(ctx.consumer_names.len)
  ctx.consumer_names.add(label)
  ctx.consumer_ids[label] = result

proc consumer_label*(ctx: ContextStore, id: uint32): string =
  ## The label behind a consumer id, for reporting.
  if int(id) < ctx.consumer_names.len:
    ctx.consumer_names[int(id)]
  else:
    "<unknown consumer " & $id & ">"

proc known_consumer*(ctx: ContextStore, label: string): bool =
  ## Whether the label has been interned, without interning it.
  label in ctx.consumer_ids

template untracked*(ctx: ContextStore, body: untyped) =
  ## Run body without attributing arena accesses to any consumer. For
  ## work that reads the arena on some consumer's behalf without being a
  ## dependency of the active one — like materializing compatibility
  ## copies whose real consumers record their own accesses.
  if ctx.arena.tracking != nil:
    let saved_consumers = ctx.arena.tracking.consumerStack
    ctx.arena.tracking.consumerStack = @[]
    try:
      body
    finally:
      ctx.arena.tracking.consumerStack = saved_consumers
  else:
    body

proc track*(ctx: ContextStore, label: string): uint32 =
  ## Begin attributing accesses to the labeled consumer: clears its
  ## previous records (a rerun replaces them) and pushes it. Pair with
  ## untrack.
  result = ctx.consumer(label)
  ctx.arena.clearTracking(result)
  ctx.arena.pushConsumer(result)

proc resume*(ctx: ContextStore, label: string) =
  ## `track` without clearing what the consumer has recorded: for one that
  ## runs a second time in a build and depends on what it read in both.
  ctx.arena.pushConsumer(ctx.consumer(label))

const
  script_prefix = "@script "
  script_page = " -> "

proc script_label*(script, output: string): string =
  ## The consumer for one script working on one page. Both are in it: the
  ## page is what has to be rendered again, the script is why.
  script_prefix & script & script_page & output

proc parse_script_label*(label: string): tuple[script, output: string] =
  ## Both empty for any other consumer.
  if not label.startsWith(script_prefix): return
  let cut = label.find(script_page, script_prefix.len)
  if cut >= 0:
    (label[script_prefix.len ..< cut], label[cut + script_page.len .. ^1])
  else: ("", "")

proc untrack*(ctx: ContextStore) =
  ctx.arena.popConsumer()

proc partial_label*(key: string): string = "@partial " & key

proc use_partials*(ctx: ContextStore, keys: openArray[string]) =
  ## Record that the active consumer, a page, used these partials. An entry
  ## a partial does not have yet is made by its own consumer, which is the
  ## one that writes it when the partial changes.
  for key in keys:
    var node = InvalidNodeId
    ctx.untracked:
      node = ctx.arena.objGet(ctx.partials, key)
    if node == InvalidNodeId:
      discard ctx.track(partial_label(key))
      try: ctx.arena.objSet(ctx.partials, key, ctx.arena.newStr("0"))
      finally: ctx.untrack()
    discard ctx.arena.getStr(ctx.arena.objGet(ctx.partials, key))

proc change_partials*(ctx: ContextStore, keys: openArray[string]): HashSet[uint32] =
  ## Write the entries of partials that changed, appeared or went, and give
  ## the consumers that read them. A partial no page asked for has no entry
  ## and costs nothing.
  for key in keys:
    let label = partial_label(key)
    if not ctx.known_consumer(label): continue
    var node = InvalidNodeId
    var count = "0"
    ctx.untracked:
      node = ctx.arena.objGet(ctx.partials, key)
      if node != InvalidNodeId: count = ctx.arena.getStr(node)
    if node == InvalidNodeId: continue
    discard ctx.track(label)
    try: ctx.arena.setStr(node, $(parseInt(count) + 1))
    finally: ctx.untrack()
    result.incl(ctx.arena.invalidatedBy(ctx.consumer(label)))

const content_path_prefix = "@content:"

proc content_path_key(keys: openArray[string]): string =
  content_path_prefix & keys.join("/")

proc set_content_path(ctx: ContextStore, key: string, node: NodeId, value: string) =
  ## Write an entry, as its own consumer, so that the pages that read it can
  ## be found by what it wrote.
  discard ctx.track(partial_label(key))
  try:
    if node == InvalidNodeId: ctx.arena.objSet(ctx.partials, key, ctx.arena.newStr(value))
    else: ctx.arena.setStr(node, value)
  finally: ctx.untrack()

proc use_content_path*(ctx: ContextStore, keys: openArray[string]) =
  ## Record that the active consumer, a page, looked for a mapping at this path
  ## and found none. An entry beside the partials' stands for the answer:
  ## looking it up in the context would record that the page depends on every
  ## key of the node where the path stops, and that changes whenever any of
  ## them is bound again, which a list that gets shorter is.
  ##
  ## The entry says "0" while a page has found nothing there, and
  ## `change_content_paths` makes it "1" when there is a mapping, once.
  let key = content_path_key(keys)
  var
    node = InvalidNodeId
    value = ""
  ctx.untracked:
    node = ctx.arena.objGet(ctx.partials, key)
    if node != InvalidNodeId: value = ctx.arena.getStr(node)
  if value != "0": ctx.set_content_path(key, node, "0")
  discard ctx.arena.getStr(ctx.arena.objGet(ctx.partials, key))

proc change_content_paths*(ctx: ContextStore): HashSet[uint32] =
  ## Write the entries of the paths that pages found no mapping at and that
  ## have one now, and give the pages that read them. An entry already
  ## written stays as it is until a page finds nothing there again.
  var changed: seq[(string, NodeId)]
  ctx.untracked:
    for key, entry in objPairs(ctx.arena, ctx.partials):
      if not key.startsWith(content_path_prefix) or
          ctx.arena.getStr(entry) != "0": continue
      let node = ctx.arena.content_node(ctx.root,
        key[content_path_prefix.len .. ^1].split('/'))
      if node != InvalidNodeId and ctx.arena.kind(node) == nkObject:
        changed.add((key, entry))
  for (key, entry) in changed:
    ctx.set_content_path(key, entry, "1")
    result.incl(ctx.arena.invalidatedBy(ctx.consumer(partial_label(key))))

proc lenLike(ctx: ContextStore, id: NodeId): int =
  ## JsonNode.len semantics: objects and arrays are counted, scalars are 0.
  case ctx.arena.kind(id)
  of nkObject: ctx.arena.objLen(id)
  of nkArray: ctx.arena.arrLen(id)
  else: 0

proc bindPath*(ctx: ContextStore, keys: openArray[string], node: NodeId) =
  ## Bind an already-built arena subtree at a plain key path. Same
  ## traversal as std/json's `{}=`: plain keys, missing intermediates
  ## become objects, the last key is bound. Intermediates created here are
  ## deliberately untagged — they are shared structure, not content of
  ## whichever file happens to vivify them first.
  assert keys.len > 0, "bindPath needs at least one key"
  var target = ctx.root
  for i in 0 .. keys.len - 2:
    var child = ctx.arena.objGet(target, keys[i])
    if child == InvalidNodeId:
      child = ctx.arena.newObj()
      ctx.arena.objSet(target, keys[i], child)
    target = child
  # A rebind retires whatever was bound before, so readers holding
  # direct handles into the old subtree invalidate too.
  let previous = ctx.arena.objGet(target, keys[^1])
  if previous != InvalidNodeId and previous != node:
    ctx.arena.retireSubtree(previous)
  ctx.arena.objSet(target, keys[^1], node)

proc unbindPath*(ctx: ContextStore, keys: openArray[string]) =
  ## Remove the last key of a plain key path, retiring what was bound
  ## there. A path that does not exist is left alone.
  assert keys.len > 0, "unbindPath needs at least one key"
  var target = ctx.root
  for i in 0 .. keys.len - 2:
    target = ctx.arena.objGet(target, keys[i])
    if target == InvalidNodeId or ctx.arena.kind(target) != nkObject:
      return
  let previous = ctx.arena.objGet(target, keys[^1])
  if previous == InvalidNodeId:
    return
  ctx.arena.retireSubtree(previous)
  discard ctx.arena.objDelete(target, keys[^1])

proc setPlainPath*(ctx: ContextStore, keys: openArray[string], value: JsonNode) =
  ## Port of std/json's `{}=`: plain keys, missing intermediates become
  ## objects, the last key is assigned.
  ctx.bindPath(keys, ctx.arena.fromJson(value))

proc setAccPath*(ctx: ContextStore, keys: openArray[string], value: JsonNode) =
  ## Faithful port of the State-level `{}=` from global_state, including
  ## its quirks: a bare `key[]` resolves the index against the length of
  ## the node enclosing the array, and an indexed last key appends after
  ## padding rather than assigning in place.
  var node = ctx.root
  var m: RegexMatch2
  let last_key = keys.len - 1

  for i in 0 .. last_key:
    if keys[i] == "": continue

    if keys[i].match(path_regex, m):
      let key = keys[i][m.group(0)]
      let idx = keys[i][m.group(1)]
      let index = if idx != "": idx.parse_int else: ctx.lenLike(node)

      var next = ctx.arena.objGet(node, key)
      if next == InvalidNodeId:
        notice "Didn't find key \"", key, "\" in the context, creating an array for it"
        next = ctx.arena.newArr()
        ctx.arena.objSet(node, key, next)
      node = next

      while ctx.lenLike(node) < index:
        ctx.arena.arrPush(node, ctx.arena.newNull())

      if i == last_key:
        ctx.arena.arrPush(node, ctx.arena.fromJson(value))
      else:
        if index >= ctx.lenLike(node):
          ctx.arena.arrPush(node, ctx.arena.newObj())

      node = ctx.arena.arrGet(node, index)

    else:
      if i == last_key:
        ctx.arena.objSet(node, keys[i], ctx.arena.fromJson(value))
      else:
        if ctx.arena.objGet(node, keys[i]) == InvalidNodeId:
          ctx.arena.objSet(node, keys[i], ctx.arena.newObj())

      node = ctx.arena.objGet(node, keys[i])

proc getPath*(ctx: ContextStore, keys: openArray[string]): JsonNode =
  ## Faithful port of the State-level `{}` read: plain keys, any miss,
  ## non-object intermediate or null yields JNull. The result is a
  ## materialized copy of the subtree, not a view into the arena.
  var node = ctx.root
  for key in keys:
    if ctx.arena.kind(node) != nkObject:
      return newJNull()
    let child = ctx.arena.objGet(node, key)
    if child == InvalidNodeId or ctx.arena.kind(child) == nkNull:
      return newJNull()
    node = child
  ctx.arena.toJson(node)

proc toJson*(ctx: ContextStore): JsonNode =
  ## Materialize the whole context as a JsonNode tree.
  ctx.arena.toJson(ctx.root)

proc mergeNode(ctx: ContextStore, id: NodeId, j: JsonNode,
               strict_keys: bool): bool =
  ## Reconcile an arena node with a JsonNode in place where possible, so
  ## unchanged nodes keep their identity and produce no write records.
  ## Returns false when the caller must rebind instead: the kind changed
  ## or an array shrank.
  ##
  ## strict_keys decides what an object whose key set or key order
  ## differs means: content reloads rebind it (removals and reordering
  ## must take effect, and a fresh build must be indistinguishable),
  ## script write-back merges what is there and lets removed keys linger.
  let k = ctx.arena.kind(id)
  case j.kind
  of JString:
    if k != nkString: return false
    if ctx.arena.getStr(id) != j.getStr: ctx.arena.setStr(id, j.getStr)
    true
  of JInt:
    if k != nkInt: return false
    if ctx.arena.getInt(id) != j.getInt: ctx.arena.setInt(id, j.getInt)
    true
  of JFloat:
    if k != nkFloat: return false
    if ctx.arena.getFloat(id) != j.getFloat: ctx.arena.setFloat(id, j.getFloat)
    true
  of JBool:
    if k != nkBool: return false
    if ctx.arena.getBool(id) != j.getBool: ctx.arena.setBool(id, j.getBool)
    true
  of JNull:
    k == nkNull
  of JObject:
    if k != nkObject: return false
    if strict_keys:
      # The key sequence must match exactly; otherwise this container is
      # rebound wholesale. Additions, removals and reorderings all land
      # here — element-level precision is for value changes.
      if ctx.arena.objLen(id) != j.len: return false
      var index = 0
      for key in j.keys:
        if ctx.arena.objGetKey(id, index) != key: return false
        inc index
    for key, val in j:
      let child = ctx.arena.objGet(id, key)
      if child == InvalidNodeId or not ctx.mergeNode(child, val, strict_keys):
        if child != InvalidNodeId:
          ctx.arena.retireSubtree(child)
        ctx.arena.objSet(id, key, ctx.arena.fromJson(val))
    true
  of JArray:
    if k != nkArray: return false
    let existing = ctx.arena.arrLen(id)
    if j.len < existing: return false
    for i in 0 ..< existing:
      let element = ctx.arena.arrGet(id, i)
      if not ctx.mergeNode(element, j[i], strict_keys):
        # One element changed shape: rebind that slot, not the array.
        ctx.arena.retireSubtree(element)
        ctx.arena.arrSet(id, i, ctx.arena.fromJson(j[i]))
    for i in existing ..< j.len:
      ctx.arena.arrPush(id, ctx.arena.fromJson(j[i]))
    true

proc lookupPath*(ctx: ContextStore, keys: openArray[string]): NodeId =
  ## The node bound at a plain key path, or InvalidNodeId.
  result = ctx.root
  for key in keys:
    if ctx.arena.kind(result) != nkObject:
      return InvalidNodeId
    result = ctx.arena.objGet(result, key)
    if result == InvalidNodeId:
      return InvalidNodeId

proc mergePath*(ctx: ContextStore, keys: openArray[string], value: JsonNode) =
  ## Bind value at a plain key path, merging into the existing subtree
  ## when one is there: unchanged nodes keep their NodeIds and produce
  ## no write records, so reloading a file invalidates only the readers
  ## of what actually changed in it.
  let existing = ctx.lookupPath(keys)
  if existing == InvalidNodeId or not ctx.mergeNode(existing, value, strict_keys = true):
    ctx.bindPath(keys, ctx.arena.fromJson(value))

# ─── Reconciling with another tree in arena form ─────────────────────
#
# `mergeNode` with a JsonNode turned into arena nodes: the subtree it is
# compared with is read from an arena, straight from its buffers and without
# recording anything there. The context side is read and written as
# `mergeNode` does, so the writes, their order and the buffers they leave are
# the same; it records fewer reads, since what was read twice there is read
# once here.
#
# Where `mergeNode` creates nodes with `fromJson`, the source node is either
# copied with `copySubtree` (`adopt = false`, from another arena) or bound as
# it is (`adopt = true`, from the context's own arena). Only object keys in
# the same sequence merge (`strict_keys = true`).

proc same_bytes(a: Arena, aOffset, aLen: uint32, b: ptr Arena, bOffset, bLen: uint32): bool {.inline.} =
  aLen == bLen and
    (aLen == 0 or equalMem(unsafeAddr a.strings[aOffset], addr b[].strings[bOffset], int(aLen)))

proc source_key(src: ptr Arena, entry: Entry): string {.inline.} =
  src[].readString(entry.keyOffset, entry.keyLen)

template replacement(ctx: ContextStore, src: ptr Arena, sid: NodeId, adopt: static bool): NodeId =
  when adopt: sid
  else: ctx.arena.copySubtree(src[], sid)

proc mergeFrom(ctx: ContextStore, id: NodeId, src: ptr Arena, sid: NodeId,
               adopt: static bool): bool =
  ## Reconcile the context node `id` with node `sid` of `src`, in place where
  ## possible. False when the caller has to rebind: the kind changed, an
  ## object's key sequence did, or an array shrank.
  let k = ctx.arena.kind(id)
  let s = src[].nodes[uint32(sid)]
  case s.kind
  of nkString:
    if k != nkString: return false
    let d = ctx.arena.nodes[uint32(id)]
    if not same_bytes(ctx.arena, d.strOffset, d.strLen, src, s.strOffset, s.strLen):
      # A copy, since the source can be the arena that is written.
      let value = src[].readString(s.strOffset, s.strLen)
      ctx.arena.setStr(id, value)
    true
  of nkInt:
    if k != nkInt: return false
    if ctx.arena.nodes[uint32(id)].intVal != s.intVal: ctx.arena.setInt(id, s.intVal)
    true
  of nkFloat:
    if k != nkFloat: return false
    # `!=`, as mergeNode compares: NaN is written again every time.
    if ctx.arena.nodes[uint32(id)].floatVal != s.floatVal: ctx.arena.setFloat(id, s.floatVal)
    true
  of nkBool:
    if k != nkBool: return false
    if ctx.arena.nodes[uint32(id)].boolVal != s.boolVal: ctx.arena.setBool(id, s.boolVal)
    true
  of nkNull:
    k == nkNull
  of nkObject:
    if k != nkObject: return false
    if ctx.arena.objLen(id) != int(s.entryCount): return false
    let d = ctx.arena.nodes[uint32(id)]
    for i in 0'u32 ..< s.entryCount:
      let a = ctx.arena.entries[d.entryOffset + i]
      let b = src[].entries[s.entryOffset + i]
      if not same_bytes(ctx.arena, a.keyOffset, a.keyLen, src, b.keyOffset, b.keyLen):
        return false
    for i in 0'u32 ..< s.entryCount:
      let child = ctx.arena.objGetVal(id, int(i))
      let entry = src[].entries[s.entryOffset + i]
      if not ctx.mergeFrom(child, src, entry.valueNode, adopt):
        ctx.arena.retireSubtree(child)
        let fresh = ctx.replacement(src, entry.valueNode, adopt)
        ctx.arena.objSet(id, src.source_key(entry), fresh)
    true
  of nkArray:
    if k != nkArray: return false
    let existing = ctx.arena.arrLen(id)
    if int(s.childLen) < existing: return false
    for i in 0 ..< existing:
      let element = ctx.arena.arrGet(id, i)
      let other = src[].children[s.childOffset + uint32(i)]
      if not ctx.mergeFrom(element, src, other, adopt):
        # One element changed shape: rebind that slot, not the array.
        ctx.arena.retireSubtree(element)
        let fresh = ctx.replacement(src, other, adopt)
        ctx.arena.arrSet(id, i, fresh)
    for i in existing ..< int(s.childLen):
      let fresh = ctx.replacement(src, src[].children[s.childOffset + uint32(i)], adopt)
      ctx.arena.arrPush(id, fresh)
    true

proc mergePathFrom(ctx: ContextStore, keys: openArray[string], src: ptr Arena,
                   sid: NodeId, adopt: static bool) =
  let existing = ctx.lookupPath(keys)
  if existing == InvalidNodeId or not ctx.mergeFrom(existing, src, sid, adopt):
    let fresh = ctx.replacement(src, sid, adopt)
    ctx.bindPath(keys, fresh)

proc mergePath*(ctx: ContextStore, keys: openArray[string], src: Arena, root: NodeId) =
  ## `mergePath` of the subtree at `root` of another arena, such as one a
  ## content file was parsed into: what it creates in the context is copied
  ## from there. Gives the context what `mergePath(keys, src.toJson(root))`
  ## gives, node for node and write for write, and records nothing in `src`.
  if unsafeAddr(src) == unsafeAddr(ctx.arena):
    raise newException(ValueError, "mergePath: the source is the context's own arena")
  ctx.mergePathFrom(keys, unsafeAddr src, root, adopt = false)

proc is_aside*(ctx: ContextStore, keys: openArray[string]): bool =
  ## Whether this key, or one that it is inside, is set aside.
  for path in ctx.aside.keys:
    if path.len <= keys.len and path == keys[0 ..< path.len]: return true

proc set_aside*(ctx: ContextStore, keys: seq[string], replacement: NodeId) =
  ## Bind something else at a key until `put_back`, which tells what differs in
  ## the end. Nothing of what happens there until then is a change to the pages
  ## that read the key: they know the nodes that are set aside. Only a top-level
  ## key may be one that does not exist.
  if ctx.is_aside(keys): return
  ctx.untracked:
    let parent = ctx.lookupPath(keys[0 ..< keys.len - 1])
    ctx.aside[keys] = ctx.arena.objGet(parent, keys[^1])
    ctx.arena.objSet(parent, keys[^1], replacement)
  if keys.len == 1: ctx.hidden.excl(keys[0])

proc put_back*(ctx: ContextStore) =
  ## Bring the nodes that were set aside up to date and bind them again. To be
  ## called under a consumer, whose writes are then the real differences.
  ##
  ## The nodes this build made are merged into them as content is: unchanged
  ## ones keep the old ids and record nothing. Where the old ones have to be
  ## replaced, the new ones take their place as they are, with what they were
  ## loaded with, as in a build that loads everything. Nothing reads them on
  ## the way, as nothing read them when they were made into a JsonNode first.
  ##
  ## The last one first: it can have an earlier one inside it.
  for keys in toSeq(ctx.aside.keys).reversed:
    let before = ctx.aside[keys]
    var now, parent: NodeId
    ctx.untracked:
      now = ctx.lookupPath(keys)
      if now != InvalidNodeId:
        parent = ctx.lookupPath(keys[0 ..< keys.len - 1])
        if before != InvalidNodeId:
          ctx.arena.objSet(parent, keys[^1], before)
    if now == InvalidNodeId: continue  # A script has replaced what it was in.
    if before == InvalidNodeId: ctx.arena.objSet(parent, keys[^1], now)
    else: ctx.mergePathFrom(keys, addr ctx.arena, now, adopt = true)
  for key in ctx.hidden: ctx.unbindPath([key])
  ctx.aside.clear()
  ctx.hidden.clear()
  ctx.sets_aside = false

proc applyScriptChanges*(ctx: ContextStore, j: JsonNode) =
  ## Merge mutations a script made to a materialized snapshot back into
  ## the store. Values are updated in place where the shape allows, so
  ## untouched subtrees keep their NodeIds; kind changes and shrunken
  ## arrays rebind wholesale. Keys the script deleted linger, matching
  ## how re-loading a shrunken content file has always behaved.
  if j == nil or j.kind != JObject:
    return
  proc apply() =
    for key, val in j:
      let child = ctx.arena.objGet(ctx.root, key)
      if child == InvalidNodeId or not ctx.mergeNode(child, val, strict_keys = false):
        ctx.arena.objSet(ctx.root, key, ctx.arena.fromJson(val))
  for key in j.keys:
    if key notin ctx.script_keys: ctx.script_keys.add(key)
  if not ctx.sets_aside:
    apply()
    return
  ctx.untracked:
    for key, val in j:
      if ctx.is_aside([key]): continue
      let there = ctx.arena.objGet(ctx.root, key)
      ctx.set_aside(@[key], ctx.arena.fromJson(
        if there == InvalidNodeId or key in ctx.hidden: val
        else: ctx.arena.toJson(there)))
    apply()

proc `$`*(ctx: ContextStore): string =
  $ctx.toJson

# ─── Cache ───────────────────────────────────────────────────────────

const ContextCacheMagic = 0x41434343'u32  # "ACCC"
const ContextCacheVersion = 5'u32

proc writeStr(s: Stream, v: string) =
  s.write(uint32(v.len))
  if v.len > 0:
    s.writeData(unsafeAddr v[0], v.len)

proc readStr(s: Stream): string =
  let len = int(s.readUint32())
  result = newString(len)
  if len > 0:
    if s.readData(addr result[0], len) != len:
      raise newException(IOError, "truncated")

proc saveCache*(ctx: ContextStore, path: string, stamp: Time) =
  ## Persist the context — tree, origins, access log, consumer labels,
  ## the previous build's routed pages, the file-derived values —
  ## with the build stamp that mtime-based change detection compares
  ## against.
  createDir(path.parentDir)
  let s = openFileStream(path, fmWrite)
  defer: s.close()
  s.write(ContextCacheMagic)
  s.write(ContextCacheVersion)
  s.write(int64(stamp.toUnix))
  s.write(uint32(ctx.root))
  s.write(uint32(ctx.consumer_names.len))
  for name in ctx.consumer_names:
    s.writeStr(name)
  s.write(uint32(ctx.previous_outputs.len))
  for (source, output) in ctx.previous_outputs:
    s.writeStr(source)
    s.writeStr(output)
  s.write(uint32(ctx.files))
  s.write(uint32(ctx.partials))
  s.write(uint32(ctx.script_keys.len))
  for key in ctx.script_keys:
    s.writeStr(key)
  ctx.arena.saveArena(s)

proc loadCache*(path: string): Option[tuple[store: ContextStore, stamp: Time]] =
  ## Load a persisted context. A missing, corrupt or version-mismatched
  ## cache is reported and ignored — the cache is always regenerable.
  if not path.fileExists:
    return
  try:
    let s = newFileStream(path, fmRead)
    defer: s.close()
    if s.readUint32() != ContextCacheMagic:
      warn "Ignoring context cache with unknown format: ", path
      return
    let version = s.readUint32()
    if version != ContextCacheVersion:
      warn "Ignoring context cache from format version ", $version
      return
    let stamp = fromUnix(s.readInt64())
    let root = NodeId(s.readUint32())
    var names: seq[string] = @[]
    for i in 0 ..< int(s.readUint32()):
      names.add(s.readStr())
    var outputs: seq[tuple[source: string, output: string]] = @[]
    for i in 0 ..< int(s.readUint32()):
      let source = s.readStr()
      let output = s.readStr()
      outputs.add((source, output))
    let files = NodeId(s.readUint32())
    let partials = NodeId(s.readUint32())
    var script_keys: seq[string] = @[]
    for i in 0 ..< int(s.readUint32()):
      script_keys.add(s.readStr())
    let store = ContextStore(arena: loadArena(s), root: root,
                             previous_outputs: outputs,
                             files: files,
                             partials: partials,
                             script_keys: script_keys)
    for name in names:
      discard store.consumer(name)
    result = some((store, stamp))
  except CatchableError as e:
    warn "Ignoring unreadable context cache: ", e.msg

proc `{}=`*(ctx: ContextStore, keys: varargs[string], value: JsonNode) =
  ## Same call shape yaml_loader used when the context was a JsonNode,
  ## with the same (std/json) semantics.
  ctx.setPlainPath(keys, value)

proc `{}`*(ctx: ContextStore, keys: varargs[string]): JsonNode =
  ctx.getPath(keys)
