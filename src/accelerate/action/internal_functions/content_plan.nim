## What the steps that load content load in a build, over content sources:
## which to load again, what to set aside first, and binding each one. It knows
## sources and keys only, not where they come from: no file, glob or time is
## looked at here. The file loaders of `@yaml` and `@json` (yaml_loader.nim)
## are the one kind of loader so far; test/content_plan.nim drives it with
## sources of its own.

import std/[algorithm, options, sequtils, sets, strutils, tables]
import ../../logger
import ../../state as state_module
import ../../config
import arena_context_store
import ./[step_helpers, key_stack]
import ../../page_context
import ../../plugins/registry
import ../../types/value_tests

proc can_load_changes_only*(state: State): bool =
  ## Whether the context holds the content as the loader steps and `@markdown`
  ## left it, so that only what changed since has to be loaded. The sources of
  ## every loader step are chosen together, before the first of them loads.
  if state.render_filter.all or not state.has_previous_build or
     state.content_stamp.isNone or state.command_ran:
    return false
  var total = 0
  for workflow in state.config.built_workflows:
    total += workflow.steps.countIt(it.stepKind == "module" and it.loads_content)
  var
    loaders = 0
    scripts = false
    pages = false
    rendered = false
  for workflow in state.config.built_workflows:
    # Routes are worked out when a workflow starts, before any step of it.
    if workflow.works_on_pages: pages = true
    for step in workflow.steps:
      case step.stepKind
      of "script":
        # What scripts change is compared when the last one is done. Before the
        # content is loaded or after a page has used it is another matter. One
        # between two loader steps may write content the later one loads, after
        # the sources to load were chosen.
        if loaders < total or pages: return false
        scripts = true
      of "command":
        # The same: it may write content a later loader step loads.
        if loaders < total: return false
      of "module":
        if step.loads_content:
          # The values pages read are brought up to date before the first page
          # step. What a loader after one set aside would never be.
          if rendered: return false
          inc loaders
        # A script before this one has to find the Markdown, not the HTML.
        if step.module in ["@markdown", "markdown"] and scripts: return false
        if step.works_on_pages: rendered = true
      else: discard
  loaders > 0

proc set_script_keys_aside(state: State, keys: seq[seq[string]]): HashSet[int] =
  ## Give the scripts of this build the content as it is in its sources, at the
  ## keys where those of the last build changed it. Returns the sources that
  ## takes.
  let written = state.context.script_keys
  state.context.script_keys = @[]
  state.context.sets_aside = true
  for key in written:
    var from_sources = false
    for i, other in keys:
      if other[0] == key:
        result.incl(i)
        from_sources = true
    if from_sources: state.context.set_aside(@[key], state.context.arena.newObj())
    elif state.context.lookupPath([key]) != InvalidNodeId:
      state.context.hidden.incl(key)

proc choose_sources*(state: State, plan: var seq[LoaderShare],
                     changed_keys: seq[seq[string]]): seq[string] =
  ## Mark in each share of the plan the sources to load: all of them, unless
  ## `state.loads_changes_only`. Otherwise those that changed or are new, and
  ## those that share a key with one that did or with one of `changed_keys`,
  ## the keys of what is gone; `a` replaces everything at `a`, also what `a.b`
  ## had put there, whichever steps they belong to. What they replace is set
  ## aside, before any of them loads. Returns the ids of the sources chosen
  ## only for a key they share: what they put back is new to the pages that
  ## read it.
  if not state.loads_changes_only:
    state.context.script_keys = @[]
    for share in plan.mitems:
      for i in 0 ..< share.sources.len: share.load.incl(i)
    return

  # One list of every step's sources, in the order of the steps.
  var
    keys: seq[seq[string]]
    owner: seq[(int, int)]
  for s, share in plan:
    for i, source in share.sources:
      keys.add(source.key)
      owner.add((s, i))
  var
    selected: HashSet[int]
    pending = changed_keys
  state.context.untracked:
    for n, (s, i) in owner:
      let source = plan[s].sources[i]
      if not state.context.known_consumer("@load " & source.id) or
         state.context.lookupPath(source.key) == InvalidNodeId or
         source.changed():
        selected.incl(n)
        pending.add(source.key)
  while pending.len > 0:
    let key = pending.pop
    for n, other in keys:
      if n notin selected and other.overlaps(key):
        selected.incl(n)
        pending.add(other)
        let (s, i) = owner[n]
        result.add(plan[s].sources[i].id)
  let for_scripts = state.set_script_keys_aside(keys)
  # A source is compared with what it was when its Markdown is converted, not
  # before. The outermost key of those that overlap is the one to set aside.
  for n in toSeq(selected).sortedByIt(keys[it].len):
    state.context.untracked:
      if state.context.lookupPath(keys[n]) != InvalidNodeId:
        state.context.set_aside(keys[n], state.context.arena.newObj())
  for n in selected + for_scripts:
    let (s, i) = owner[n]
    plan[s].load.incl(i)

proc bind_source*(state: State, source: ContentSource) =
  ## Load the source into an arena of its own and merge it into the context at
  ## its key, under its `@load` consumer and with an origin of its own.
  let key = source.key
  state.loaded_keys.add(key)
  # The render pass binds these keys per page, so a source loaded at one of
  # them is shadowed in every template. Loading it anyway keeps the build
  # working for anything reading it by a longer path, but the source is not
  # reachable under its own name.
  if key.len == 1 and key[0] in RESERVED_CONTEXT_KEYS:
    warn "Content file ", source.name, " binds the reserved context key '",
      key[0], "'; templates will see the value the render pass ",
      "sets there instead. Rename the file or nest it under a directory."
  # One that does not load leaves the context as it was. The values are
  # tested as they are parsed, if any step declared a test.
  let testing = state.context.value_tests.any
  var visitor: LoadVisitor
  if testing:
    var existing: bool
    state.context.untracked:
      existing = state.context.lookupPath(key) != InvalidNodeId
    visitor = init_load_visitor(state.context.value_tests, key, existing)
  let content = source.load(visitor, testing)
  # One consumer per source: its write set is what a change to it
  # invalidates. Loading merges into any subtree already bound at the
  # path, so on a reload only the nodes that actually changed in the
  # source register as written — one edited post implicates one post's
  # readers, not the whole file's.
  discard state.context.track("@load " & source.id)
  let origin = state.context.arena.registerOrigin(sfYaml, source.id)
  state.context.arena.pushOrigin(origin)
  try:
    state.context.mergePath(key, content.arena, content.root)
    # Where it was bound, read back by `loaded_content`, `unload` and the
    # plan: a source's key is not worked out again from its id.
    let at = addr state.context.loaded_at.mgetOrPut(source.id, @[])
    if key notin at[]: at[].add(key)
  except CatchableError as e:
    # Such as a key inside one that holds a scalar.
    fatal "Error merging file ", source.id, " at ", key.join("."), ": ", e.msg
    e.msg = "Could not merge " & source.id & " at " & key.join(".") & ": " & e.msg
    raise
  finally:
    state.context.arena.popOrigin()
    state.context.untrack()
  # Only now that it is merged are its values where the steps that declared a
  # test find them.
  if testing:
    state.context.untracked:
      visitor.record(content.arena, content.root, state.context.arena,
                     state.context.root)

proc load_share*(state: State, share: LoaderShare) =
  ## Bind the sources the plan chose for this share, in their order.
  for i, source in share.sources:
    if i notin share.load: continue
    notice "Parsing: ", source.name
    state.bind_source(source)
    # These went to nodes that no page has read yet. `settle_context` finds
    # what is different about them. A source that another step binds at a key
    # that is not aside keeps what it wrote there.
    if state.loads_changes_only and
       state.context.loaded_at.getOrDefault(source.id).allIt(state.context.is_aside(it)):
        state.context.arena.clearTracking(state.context.consumer("@load " & source.id))
