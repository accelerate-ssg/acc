## The per-page values both template engines bind over the arena context:
## `item`, `items` and `page` (see page_context.nim). `item` and `items` are
## arena nodes, so a page's reads of them are tracked like any other context
## read; `page` is derived from the page's own route and is not a read.

import std/tables
import arena_context_store
import pitchfork/bytecode
import pitchfork/lazy_values
import ../page_context
import ../types/render_state
import ../types/context_store

proc overlay_for(arena: Arena, nodes: seq[NodeId]): VMValue =
  ## The routing convention: no nodes renders as null, one node is the
  ## value itself, several are a merged group.
  case nodes.len
  of 0:
    VMValue(kind: vmNull)
  of 1:
    wrap_arena_node(arena, nodes[0])
  else:
    var group = VMValue(kind: vmArray)
    for node in nodes:
      group.arrayVal.add(wrap_arena_node(arena, node))
    group

proc is_mapping(ctx: ContextStore, keys: openArray[string]): bool =
  ## Asked without recording anything, so that a page with nothing at a path
  ## does not depend on the keys of the node where the path stops.
  ctx.untracked:
    let node = ctx.arena.content_node(ctx.root, keys)
    result = node != InvalidNodeId and ctx.arena.kind(node) == nkObject

proc page_overlays*(ctx: ContextStore,
                    render_item: RenderStateItem): Table[string, VMValue] =
  ## Called while the page is tracked. A static template's own content is
  ## looked up again here rather than taken from the route, so that the page
  ## records the lookup: found, it reads the path to the content like any
  ## other value, and its directory's entries for an index; not found, it
  ## reads an entry that a build writes when a mapping is there
  ## (`change_content_paths`).
  var
    item_nodes = render_item.item_nodes
    items_nodes = render_item.items_nodes
  let lookup = render_item.content
  if lookup.active:
    if ctx.is_mapping(lookup.keys):
      item_nodes = @[ctx.arena.content_item(ctx.root, lookup)]
    else:
      ctx.use_content_path(lookup.keys)
      item_nodes = @[ctx.root]
    items_nodes = @[]
    if lookup.index:
      let directory = lookup.keys[0 ..< ^1]
      if ctx.is_mapping(directory):
        items_nodes = ctx.arena.content_items(ctx.root, lookup)
      else:
        ctx.use_content_path(directory)

  result = initTable[string, VMValue]()
  result["item"] = overlay_for(ctx.arena, item_nodes)
  var items = VMValue(kind: vmArray)
  for node in items_nodes:
    items.arrayVal.add(wrap_arena_node(ctx.arena, node))
  result["items"] = items
  var page = VMValue(kind: vmObject, objectVal: initOrderedTable[string, VMValue]())
  page.objectVal["path"] = VMValue(kind: vmString, stringVal: url_path(render_item.output_path))
  result["page"] = page
