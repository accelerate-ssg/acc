## A static template's own content, found by its path.
##
## A template outside any dynamic directory, `hosting/seo.liquid`, has its
## content at the same path under `content`, `content/hosting/seo.yaml`, which
## loads as `hosting.seo`. The router looks that node up and makes it the
## page's `item`; an index page, `news/index.liquid`, also gets the entries of
## `news` as `items`. docs/routing.md describes both rules.
##
## The router looks once, to route, and the engine that renders the page looks
## again under the page's own consumer: what the page depends on includes
## whether there is content at its path, and which entries its directory has,
## so a content file that appears or goes away makes the page stale.

import std/[algorithm, strutils]

import arena_context_store

type ContentLookup* = object
  keys*: seq[string]
    ## The template's path as context keys: its directories, then its output
    ## name without the output's extension. Empty for a page that has no such
    ## lookup, which is every page inside a dynamic or grouped directory.
  index*: bool
    ## The template is an index below the root, so its `items` are the
    ## entries of its directory's node.

proc active*(lookup: ContentLookup): bool = lookup.keys.len > 0

proc content_lookup*(directories: seq[string], output_name: string): ContentLookup =
  ## The lookup for a static template in `directories` whose output is named
  ## `output_name`, as the engine named it (`seo.html`, `version-1.2.html`,
  ## `sitemap.xml`). Only the output's own extension goes: the name was given
  ## by the engine's rule, so whatever dots are left in front are the name's.
  var stem = output_name
  let dot = stem.rfind('.')
  if dot > 0: stem.setLen(dot)
  if stem.len == 0: return
  result.keys = directories & stem
  result.index = stem == "index" and directories.len > 0

proc content_node*(arena: Arena, root: NodeId, keys: openArray[string]): NodeId =
  ## The node at a path of keys, through mappings only, or InvalidNodeId.
  result = root
  for key in keys:
    if result == InvalidNodeId or arena.kind(result) != nkObject:
      return InvalidNodeId
    result = arena.objGet(result, key)

proc content_item*(arena: Arena, root: NodeId, lookup: ContentLookup): NodeId =
  ## The mapping at the template's path, or InvalidNodeId. A list or a scalar
  ## there is not the page's content.
  if not lookup.active: return InvalidNodeId
  let node = arena.content_node(root, lookup.keys)
  if node != InvalidNodeId and arena.kind(node) == nkObject: node
  else: InvalidNodeId

proc content_items*(arena: Arena, root: NodeId, lookup: ContentLookup): seq[NodeId] =
  ## An index page's entries: the mapping values of its directory's node, but
  ## the one under `index`, which is the index page's own content. Ordered by
  ## key: `@yaml` and `@json` load files in the order `walkDirRec` gives them, which is
  ## the file system's and not sorted, and a file
  ## that a selective build adds is bound after the others, where a full
  ## build would have put it in between.
  if not lookup.index: return
  let collection = arena.content_node(root, lookup.keys[0 ..< ^1])
  if collection == InvalidNodeId or arena.kind(collection) != nkObject: return
  var entries: seq[(string, NodeId)]
  for key, value in objPairs(arena, collection):
    if key != "index" and arena.kind(value) == nkObject:
      entries.add((key, value))
  entries.sort(proc(a, b: (string, NodeId)): int = cmp(a[0], b[0]))
  for (_, value) in entries: result.add(value)
