## Putting content into a test's context the way a build does: parsed into an
## arena of its own, then merged into the context from there.

import std/json
import arena_context_store
import accelerate/types/context_store
import accelerate/action/internal_functions/yaml_loader

proc load*(ctx: ContextStore, keys: openArray[string], value: JsonNode) =
  ## `value` as the content of a .json file loaded at `keys`.
  let (src, root) = loadContent("fixture.json", $value)
  ctx.mergePath(keys, src, root)

proc load_file*(arena: var Arena, data, path: string): NodeId =
  ## A content file parsed as a build parses it, copied into `arena` as a
  ## fresh subtree with every node tagged with the file's origin, as
  ## `mergePath` copies what the context does not have yet.
  let (content, root) = loadContent(path, data)
  let origin = arena.registerOrigin(sfYaml, path)
  arena.pushOrigin(origin)
  try: result = arena.copySubtree(content, root)
  finally: arena.popOrigin()

proc read*(ctx: ContextStore, keys: openArray[string]): JsonNode =
  ## A copy of what is at a plain key path, reading it as the active consumer:
  ## null for a miss, a null, or a key below a scalar.
  var node = ctx.root
  for key in keys:
    if ctx.arena.kind(node) != nkObject: return newJNull()
    let child = ctx.arena.objGet(node, key)
    if child == InvalidNodeId or ctx.arena.kind(child) == nkNull: return newJNull()
    node = child
  ctx.arena.toJson(node)
