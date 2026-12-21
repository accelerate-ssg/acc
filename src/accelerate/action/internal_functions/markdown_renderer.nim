import std/[json, strutils, tables]
import ../../state as state_module
import ../../config
import ../../logger
import markdown
import arena_context_store
import ./plain_headings
import ./key_stack

proc getExtraConfigStr(step: Step, key: string, default: string): string =
  if step.extraConfig != nil and step.extraConfig.hasKey(key):
    return step.extraConfig[key].getStr
  return default

proc path_contains(step: Step, path: string): bool =
  let
    test_value = step.getExtraConfigStr("path_contains", "-markdown.")
    allow_any = test_value == "*"
    not_empty = not test_value.isEmptyOrWhitespace
    path_match = path.contains(test_value)

  return allow_any or (not_empty and path_match)

proc content_starts_with(step: Step, content: string): bool =
  let test_value = step.getExtraConfigStr("content_starts_with", "[//]:")

  if test_value == "*":
    return true

  if test_value.is_empty_or_whitespace:
    return false

  return content.starts_with(test_value)

proc matches(step: Step, path, content: string): bool =
  return step.content_starts_with(content) or
         step.path_contains(path)

proc leaf_text(node: JsonNode): string =
  case node.kind:
    of JString: node.getStr
    of JInt: $node.getInt
    of JBool: $node.getBool
    of JFloat: $node.getFloat
    else: $node

proc for_each_leaf(node: JsonNode, callback: proc (path, content: string) {.closure.},
                   current_dotted_path: string = "") =
  if node.kind == JObject:
    for key, content in node.pairs:
      content.for_each_leaf(callback, current_dotted_path & "." & key)
  elif node.kind == JArray:
    for index, content in node.elems.pairs:
      content.for_each_leaf(callback, current_dotted_path & "[" & $index & "]")
  else:
    callback(current_dotted_path, node.leaf_text)

proc leaf_text(arena: Arena, node: NodeId): string =
  ## As for the JsonNode the leaf converts to.
  case arena.kind(node)
  of nkString: arena.getStr(node)
  of nkInt: $arena.getInt(node)
  of nkBool: $arena.getBool(node)
  of nkFloat: $arena.getFloat(node)
  else: $arena.toJson(node)

proc for_each_leaf(arena: Arena, node: NodeId, callback: proc (path, content: string) {.closure.},
                   current_dotted_path: string) =
  case arena.kind(node)
  of nkObject:
    for key, child in arena.objPairs(node):
      arena.for_each_leaf(child, callback, current_dotted_path & "." & key)
  of nkArray:
    var index = 0
    for child in arena.arrItems(node):
      arena.for_each_leaf(child, callback, current_dotted_path & "[" & $index & "]")
      inc index
  else:
    callback(current_dotted_path, arena.leaf_text(node))

proc for_each_matching_member(node: JsonNode, step: Step, callback: proc (path, content: string) {.closure.},
                              current_dotted_path: string = "") =
  proc callback_if_matches(path: string, content: string) =
    if step.matches(path, content):
      callback(path, content)
  node.for_each_leaf(callback_if_matches, current_dotted_path)

proc markdown_steps(state: state_module.State): seq[Step] =
  for workflow in state.config.workflows:
    for step in workflow.steps:
      if step.module.strip == "@markdown": result.add(step)

proc note_markdown_sources*(state: state_module.State, arena: Arena, node: NodeId,
                            key: seq[string]) =
  ## Called by `@yaml` with a file's content as it loads it at `key`: note the
  ## leaves some `@markdown` step will convert, so that step need not walk the
  ## whole context to find them. A later file loaded over the same path
  ## replaces the note, as it replaces the value.
  if not state.markdown_sources_complete: return
  let steps = state.markdown_steps
  if steps.len == 0: return
  proc note(path, content: string) =
    for step in steps:
      if step.matches(path, content):
        state.markdown_sources[path] = content
        return
  arena.for_each_leaf(node, note, "." & key.join("."))

proc noted_sources_hold(state: state_module.State, step: Step): bool =
  ## Whether the noted leaves are still there as they were loaded. A file that
  ## replaced a subtree another file had loaded leaves notes that do not.
  for path, content in state.markdown_sources:
    if step.matches(path, content):
      let node = state{path}
      if node.isNil or node.kind in {JObject, JArray} or node.leaf_text != content:
        return false
  true

proc changed_parts(state: state_module.State): seq[seq[string]] =
  ## The keys that this build has loaded again, without those inside another.
  ## The rest of the context was converted by an earlier build.
  for key in state.loaded_keys:
    var inside = key in result
    for other in state.loaded_keys:
      if other.len < key.len and other.overlaps(key): inside = true
    if not inside: result.add(key)

proc run*(step: Step, state: state_module.State) =
  let markdown_config = plainHeadingConfig()

  # Walk a snapshot: writes through state{path} replace nodes in the
  # arena, and the walk keeps visiting the pre-write values, exactly as
  # the live-tree walk did (replaced nodes were never revisited).
  #
  # The rewrites carry a computed origin. Rebinding a leaf that already
  # has one chains the origins, so a rendered node's history walks back
  # to the content file it was loaded from.
  let origin = state.context.arena.registerOrigin(sfComputed, "@markdown")
  state.context.arena.pushOrigin(origin)
  try:
    proc convert(path, content: string) =
      let html = markdown(content, markdown_config)
      state{path} = newJString(html)

    if state.markdown_sources_complete and state.noted_sources_hold(step):
      for path, content in state.markdown_sources:
        if step.matches(path, content): convert(path, content)
    elif state.loads_changes_only:
      for key in state.changed_parts:
        state.context.getPath(key).for_each_matching_member(step, convert,
                                                            "." & key.join("."))
    else:
      state.context.toJson.for_each_matching_member(step, convert)
  finally:
    state.context.arena.popOrigin()
    # What it converted is HTML now, which another step would read as it is.
    state.markdown_sources_complete = false
