import std/[json, strutils]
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

proc for_each_matching_member(node: JsonNode, step: Step, callback: proc, current_dotted_path: string = "") =

  proc callback_if_matches(path: string, content: string) =
    if step.matches(path, content):
      callback(path, content)

  if node.kind == JObject:
    for key, content in node.pairs:
      content.for_each_matching_member(step, callback_if_matches, current_dotted_path & "." & key)
  elif node.kind == JArray:
    for index, content in node.elems.pairs:
      content.for_each_matching_member(step, callback_if_matches, current_dotted_path & "[" & $index & "]")
  else:
    var content: string
    case node.kind:
      of JString: content = node.getStr
      of JInt: content = $node.getInt
      of JBool: content = $node.getBool
      of JFloat: content = $node.getFloat
      else: content = $node
    callback_if_matches(current_dotted_path, content)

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

    if state.loads_changes_only:
      for key in state.changed_parts:
        state.context.getPath(key).for_each_matching_member(step, convert,
                                                            "." & key.join("."))
    else:
      state.context.toJson.for_each_matching_member(step, convert)
  finally:
    state.context.arena.popOrigin()
