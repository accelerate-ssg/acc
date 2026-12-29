## Routing a JSON context in a test: the context goes into an arena of its
## own, and the pages come back with the store that holds their nodes.
##
## `item` and `items` read a page's nodes back as JSON, by the rule the router
## once used to copy them: no item node is null, one is that node, several are
## the merged group as an array; `items` is always an array.

import json

import accelerate/types/render_state
import accelerate/types/render_state/file_router
import accelerate/types/context_store
import accelerate/output_name
import arena_context_store

export render_state

type
  Routed* = object
    store*: ContextStore
    pages*: seq[RenderStateItem]

  Page* = object
    store*: ContextStore
    page*: RenderStateItem

proc calculate_render_state_items_for*(
  context: JsonNode,
  source_path: string,
  output_name: OutputNamer = default_output_name
): Routed =
  result.store = newContextStore()
  if not context.isNil:
    result.store.root = result.store.arena.fromJson(context)
  result.pages = result.store.calculate_render_state_items_for(source_path,
    output_name = output_name)

proc len*(routed: Routed): int = routed.pages.len

proc `[]`*(routed: Routed, index: int): Page =
  Page(store: routed.store, page: routed.pages[index])

iterator items*(routed: Routed): Page =
  for page in routed.pages:
    yield Page(store: routed.store, page: page)

proc paths*(routed: Routed): seq[string] =
  for page in routed.pages: result.add(page.output_path)

proc byPath*(routed: Routed, wanted: string): Page =
  ## Never a page without fields. A missing page is a placeholder, so the
  ## assertions that follow fail with a useful message instead of aborting
  ## the run.
  for page in routed.pages:
    if page.output_path == wanted:
      return Page(store: routed.store, page: page)
  Page(store: routed.store, page: init_render_state_item(
    source_path = "", output_path = "<no page at " & wanted & ">"))

proc output_path*(page: Page): string = page.page.output_path
proc source_path*(page: Page): string = page.page.source_path
proc content*(page: Page): ContentLookup = page.page.content
proc item_nodes*(page: Page): seq[NodeId] = page.page.item_nodes
proc items_nodes*(page: Page): seq[NodeId] = page.page.items_nodes

proc item*(page: Page): JsonNode =
  let nodes = page.page.item_nodes
  case nodes.len
  of 0: newJNull()
  of 1: page.store.arena.toJson(nodes[0])
  else:
    var group = newJArray()
    for node in nodes: group.add(page.store.arena.toJson(node))
    group

proc items*(page: Page): JsonNode =
  result = newJArray()
  for node in page.page.items_nodes:
    result.add(page.store.arena.toJson(node))
