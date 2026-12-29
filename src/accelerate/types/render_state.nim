import arena_context_store
import ./render_state/content_lookup

export content_lookup

type
  Path* = string

  RenderStateItem* = ref object
    source_path*: Path
    output_path*: Path
    item_nodes*: seq[NodeId]
      ## The context nodes behind the page's `item`: none renders as null, one
      ## is the item itself, several are a merged group. The engines render
      ## from them, and they tie the page's consumer to the data that
      ## produced it.
    items_nodes*: seq[NodeId]
      ## The context nodes behind the page's `items`.
    content*: ContentLookup
      ## For a static template outside any dynamic directory, where its own
      ## content is. The engines look it up again while they track the page,
      ## so the page depends on whether it is there. Inactive for other pages.

  RenderState* = seq[RenderStateItem]

proc init_render_state_item*(
  source_path: Path,
  output_path: Path,
  item_nodes: seq[NodeId] = @[],
  items_nodes: seq[NodeId] = @[],
  content: ContentLookup = ContentLookup()
): RenderStateItem =
  RenderStateItem(
    source_path: source_path,
    output_path: output_path,
    item_nodes: item_nodes,
    items_nodes: items_nodes,
    content: content
  )
