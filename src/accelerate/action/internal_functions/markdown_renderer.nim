## `@markdown`: replace the values its tests match with the HTML their
## Markdown gives. It does not look for them: it declares its test before
## the build (`declare_tests`), and whatever stores values into the context
## runs the test on them (see types/value_tests.nim). The step takes the
## list that leaves.
##
## Each value is replaced where it is, an entry of a list as a key's value,
## and its slot is removed from every list, so that no later `@markdown`
## step of the build converts it again. The HTML is bound over the value it
## replaced, which its origin keeps: `ContextStore.converted_from` gives the
## Markdown back.

import std/[json, strutils]
import ../../logger
import ../../state as state_module
import ../../config
import markdown
import arena_context_store
import ./plain_headings

proc getExtraConfigStr(step: Step, key: string, default: string): string =
  if step.extraConfig != nil and step.extraConfig.hasKey(key):
    return step.extraConfig[key].getStr
  return default

proc path_test(step: Step): proc (path: string): bool {.closure.} =
  let
    test_value = step.getExtraConfigStr("path_contains", "-markdown.")
    allow_any = test_value == "*"
    not_empty = not test_value.isEmptyOrWhitespace
  result = proc (path: string): bool =
    allow_any or (not_empty and path.contains(test_value))

proc content_test(step: Step): proc (content: string): bool {.closure.} =
  let test_value = step.getExtraConfigStr("content_starts_with", "[//]:")
  result = proc (content: string): bool =
    if test_value == "*": true
    elif test_value.isEmptyOrWhitespace: false
    else: content.startsWith(test_value)

proc test_name(step: Step): string =
  ## Steps with the same options find the same values, and share a list.
  "@markdown path_contains=" & step.getExtraConfigStr("path_contains", "-markdown.") &
    " content_starts_with=" & step.getExtraConfigStr("content_starts_with", "[//]:")

proc declare_tests*(state: state_module.State) =
  ## Declare the test of each `@markdown` step, before anything is stored.
  for workflow in state.config.workflows:
    for step in workflow.steps:
      if step.module.strip == "@markdown":
        state.context.value_tests.declare(step.test_name,
          ValueTest(path: step.path_test, content: step.content_test))

proc run*(step: Step, state: state_module.State) =
  let
    markdown_config = plainHeadingConfig()
    ctx = state.context
    slots = ctx.value_tests.slots(step.test_name)

  # The values it writes carry a computed origin. Rebinding a value that
  # already has one chains the origins, and the HTML's origin keeps the node
  # it replaced, so the Markdown stays readable behind it (`converted_from`).
  let origin = ctx.arena.registerOrigin(sfComputed, converter_name)
  ctx.arena.pushOrigin(origin)
  var converted = 0
  try:
    for slot in slots:
      let (container, node) = ctx.arena.resolve(ctx.root, slot.segments)
      # Replaced or removed since it was tested.
      if node != slot.node: continue
      let html = ctx.arena.newStr(markdown(ctx.arena.leaf_text(node), markdown_config))
      if ctx.arena.kind(container) == nkArray:
        ctx.arena.arrSet(container, slot.segments[^1].index, html)
      else:
        ctx.arena.objSet(container, slot.segments[^1].key, html)
      # Converted once: no later step converts it again.
      ctx.value_tests.converted(slot.segments)
      inc converted
  finally:
    ctx.arena.popOrigin()
  notice {event: "step_result", module: "markdown", values: converted}
