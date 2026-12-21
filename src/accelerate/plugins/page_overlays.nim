## The per-page values both template engines bind over the arena context:
## `item`, `items` and `page` (see page_context.nim). `item` and `items` are
## arena nodes, so a page's reads of them are tracked like any other context
## read; `page` is derived from the page's own route and is not a read.

import std/tables
import arena_context_store
import pitchfork/bytecode
import pitchfork/lazy_values
import ../page_context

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

proc page_overlays*(arena: Arena, item_nodes, items_nodes: seq[NodeId],
                    output_path: string): Table[string, VMValue] =
  result = initTable[string, VMValue]()
  result["item"] = overlay_for(arena, item_nodes)
  var items = VMValue(kind: vmArray)
  for node in items_nodes:
    items.arrayVal.add(wrap_arena_node(arena, node))
  result["items"] = items
  var page = VMValue(kind: vmObject, objectVal: initOrderedTable[string, VMValue]())
  page.objectVal["path"] = VMValue(kind: vmString, stringVal: url_path(output_path))
  result["page"] = page
