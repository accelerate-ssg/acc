## Values that more than one content file set, found in what the arena
## already records. Only `acc dev` asks: nothing a build runs calls this.
##
## Two records tell. A value that a later file merged over in place, of the
## same kind and, for a mapping, with the same keys in the same order, is one
## node written by the `@load` consumers of both files. One that it replaced,
## of another kind or a mapping whose keys differ, is a new node, whose origin
## names the node it replaced (`valueHistory`), which has the origin of the
## earlier file.
##
## A build that loads only changed content clears what the loaders of the
## files it loads again recorded (see yaml_loader.nim), so the first record is
## gone for those files until the next full build. They are given as `unseen`.

import std/[sequtils, strutils, tables]

import arena_context_store
import ./context_store

type
  ContentOverlap* = object
    path*: string
      ## Where in the context, as `shop.list.title` or `posts[2].title`.
    files*: seq[string]
      ## The content files that set it, as they were loaded (absolute), in the
      ## order their values were merged.
    winner*: string
      ## The one of them whose value is in the context now.
    in_place*: bool
      ## Seen only in what the loaders wrote, which a build that loads one of
      ## the files again no longer holds: a later file merged its value over
      ## an earlier one in place. Otherwise the history of the value shows it.

  ContentOverlaps* = object
    overlaps*: seq[ContentOverlap]
    unseen*: seq[string]
      ## Loaded files whose writes the arena no longer holds, because a build
      ## that loads only changed content loaded them again. A value one of them
      ## merged over in place cannot be seen.
    problems*: seq[tuple[file, message: string]]
      ## A file that could not be parsed again for `parse_unseen`, and why.

var overlap_checks*: int
  ## How many times `find_overlaps` ran, for the test that a build never does.

const load_prefix = "@load "

proc add_once(files: var seq[string], file: string) {.inline.} =
  if file != "" and file notin files: files.add(file)

proc find_overlaps*(ctx: ContextStore, keys: Table[string, seq[string]]): ContentOverlaps =
  ## Every value in the context that more than one content file set, as far as
  ## the arena records it. Not one: two files adding different keys to one
  ## mapping, a value `@markdown` or a script wrote over a loaded one, the same
  ## file loaded again, and two files that give the same value. Records no
  ## access.
  ##
  ## `keys` has the key each file is loaded at. A file sets values at or below
  ## it only: the mappings above, which it makes when nothing is there yet, are
  ## the directories it is in, which a file of that name can set.
  {.cast(gcsafe).}: inc overlap_checks
  let arena = addr ctx.arena

  # The loaders, by consumer id.
  var
    file_of = newSeq[string](ctx.consumer_names.len)
    wrote = newSeq[bool](ctx.consumer_names.len)
  for i, name in ctx.consumer_names:
    if name.startsWith(load_prefix): file_of[i] = name[load_prefix.len .. ^1]

  # The loaders that wrote a node's own value, in the order of the log, which
  # is the order the files were merged in. Most nodes have one: only the others
  # are kept in a list.
  var
    first = initTable[uint32, uint32]()
    more = initTable[uint32, seq[uint32]]()
  let log = arena[].tracking
  if log != nil:
    arena[].settle()
    for rec in log.accesses:
      if rec.kind != akWrite: continue
      let c = int(rec.consumerId)
      if c >= file_of.len or file_of[c] == "": continue
      wrote[c] = true
      if rec.edge != NoEdge: continue
      let node = uint32(rec.nodeId)
      let earlier = first.getOrDefault(node, InvalidConsumerId)
      if earlier == InvalidConsumerId: first[node] = rec.consumerId
      elif earlier != rec.consumerId:
        let others = addr more.mgetOrPut(node, @[])
        if rec.consumerId notin others[]: others[].add(rec.consumerId)

  for i, file in file_of:
    if file != "" and not wrote[i]: result.unseen.add(file)

  var overlaps: seq[ContentOverlap]

  proc writers(node: NodeId): seq[string] =
    let id = uint32(node)
    let c = first.getOrDefault(id, InvalidConsumerId)
    if c == InvalidConsumerId: return
    result.add(file_of[int(c)])
    for other in more.getOrDefault(id): result.add(file_of[int(other)])

  proc loaded_from(node: NodeId): string =
    ## The content file a node was made from, by its origin.
    let origin = arena[].getNodeOrigin(node)
    if origin == InvalidOriginId: return ""
    let o = arena[].getOrigin(origin)
    if o.format != sfYaml: return ""
    arena[].getSourcePath(o.sourceId)

  var segments: seq[string]

  proc sets(file: string): bool =
    ## Whether the value at `segments` is one the file sets.
    if file == "": return false
    let key = keys.getOrDefault(file)
    if key.len == 0: return file notin keys
    key.len <= segments.len and key == segments[0 ..< key.len]

  proc path(): string =
    for segment in segments:
      if result != "" and not segment.startsWith("["): result.add('.')
      result.add(segment)

  proc check(node: NodeId) =
    if arena[].replacedNode(node) == InvalidNodeId and uint32(node) notin more:
      return
    # The oldest value first, so that the files come in the order they were
    # merged; the value there now is made by the last of them.
    # Two nodes can name each other: `put_back` binds the old node back in
    # place of the new one before it binds the new one over it again. Each is
    # taken once.
    var chain: seq[NodeId]
    for value in arena[].valueHistory(node):
      if value in chain: break
      chain.add(value)
    var
      files, made_from: seq[string]
      winner = ""
    for i in countdown(chain.len - 1, 0):
      var made = loaded_from(chain[i])
      if not sets(made): made = ""
      var wrote = writers(chain[i])
      wrote.keepItIf(sets(it))
      files.add_once(made)
      made_from.add_once(made)
      for file in wrote: files.add_once(file)
      if wrote.len > 0: winner = wrote[^1]
      elif made != "": winner = made
    if files.len > 1:
      overlaps.add(ContentOverlap(path: path(), files: files, winner: winner,
                                   in_place: made_from.len < 2))

  proc walk(node: NodeId) =
    check(node)
    case arena[].kind(node)
    of nkObject:
      for key, child in arena[].objPairs(node):
        segments.add(key)
        walk(child)
        segments.setLen(segments.len - 1)
    of nkArray:
      var i = 0
      for child in arena[].arrItems(node):
        segments.add("[" & $i & "]")
        walk(child)
        segments.setLen(segments.len - 1)
        inc i
    else: discard

  ctx.untracked:
    walk(ctx.root)
  result.overlaps = overlaps

proc portable_file(path: string): string = path.replace('\\', '/')

proc site_relative*(file, root: string): string =
  ## A file as the site names it: relative to its root, written with `/`,
  ## whichever separator the path and the root were written with.
  result = file.portable_file
  var prefix = root.portable_file
  if not prefix.endsWith("/"): prefix.add('/')
  if result.startsWith(prefix): result = result[prefix.len .. ^1]

proc describe*(overlap: ContentOverlap, root: string): string =
  ## `content/shop.yaml and content/shop/list.yaml both set shop.list.title;
  ## the value from content/shop/list.yaml is used`
  var names: seq[string]
  for file in overlap.files: names.add(file.site_relative(root))
  let listed =
    if names.len == 2: names[0] & " and " & names[1] & " both"
    else: names[0 ..< ^1].join(", ") & " and " & names[^1] & " all"
  listed & " set " & overlap.path & "; the value from " &
    overlap.winner.site_relative(root) & " is used"
