import std/[algorithm, json, options, os, sequtils, sets, strutils, times]
import yaml/[tojson, native, parser]
import ../../logger
import ../../portable_path

import ../../state as state_module
import ../../config
import arena_context_store
import ./[step_helpers, key_stack, markdown_renderer]
import ../../page_context
import ../../plugins/registry

proc yamlToJson*(data: string): JsonNode =
  ## Parse YAML content. NimYAML parses a superset of JSON, so this also
  ## serves .json files matched by @yaml step globs, exactly as the
  ## pre-arena loader did. Multi-document files parse as an array.
  let json_nodes_seq = loadToJson(data)
  if json_nodes_seq.len == 1:
    json_nodes_seq[0]
  else:
    var docs = newJArray()
    for json_node in json_nodes_seq:
      docs.add(json_node)
    docs

proc jsonToJson*(data: string): JsonNode =
  ## Parse JSON content with std/json, which is about twice as fast as
  ## routing it through NimYAML. JSON is a YAML subset, so the trees agree:
  ## verified over every .json file in the hosted sites (519 files, 5.6 MB)
  ## with no difference, and over the edge cases the two parsers could
  ## disagree on — duplicate keys, int/float typing, exponents, unicode
  ## escapes, BOM, top-level scalars and arrays.
  ##
  ## Two cases do differ, and only one needs handling. An empty or
  ## whitespace-only file is an empty YAML stream, which yamlToJson renders
  ## as an empty array, while std/json raises; that is preserved below so a
  ## content file that loads today keeps loading. (The other: an integer too
  ## large for int64 raises in NimYAML and parses in std/json, which is the
  ## permissive direction and needs no special case.)
  if data.strip.len == 0:
    return newJArray()
  parseJson(data)

proc contentToJson*(path, data: string): JsonNode =
  ## Route by extension: .json takes the fast path, everything else is YAML.
  if path.toLowerAscii.endsWith(".json"): jsonToJson(data) else: yamlToJson(data)

proc yamlLoad*(arena: var Arena, data: string, path: string): NodeId =
  ## Arena LoadProc for YAML content: a fresh subtree, every created node
  ## tagged with the file's origin.
  let oid = arena.registerOrigin(sfYaml, path)
  arena.pushOrigin(oid)
  try:
    result = arena.fromJson(contentToJson(path, data))
  finally:
    arena.popOrigin()

proc registerContentLoaders*(state: State) =
  ## Register the content loaders on the context's arena, so changed
  ## files can later be reloaded by extension without going through a
  ## step. One registration covers all three extensions; yamlLoad routes
  ## .json to std/json internally via contentToJson.
  state.context.arena.registerLoader("yaml", @[".yml", ".yaml", ".json"], yamlLoad)

proc parse(state: State, stack: var KeyStack, absolute_path, relative_path: string) =
  stack.mark()
  stack.add_file_path(relative_path)
  state.loaded_keys.add(stack.atoms)
  # The render pass binds these keys per page, so a file loaded at one of
  # them is shadowed in every template. Loading it anyway keeps the build
  # working for anything reading it by a longer path, but the file is not
  # reachable under its own name.
  if stack.atoms.len == 1 and stack.atoms[0] in RESERVED_CONTEXT_KEYS:
    warn "Content file ", relative_path, " binds the reserved context key '",
      stack.atoms[0], "'; templates will see the value the render pass ",
      "sets there instead. Rename the file or nest it under a directory."
  # One consumer per file: its write set is what a change to this file
  # invalidates. Loading merges into any subtree already bound at the
  # path, so on a reload only the nodes that actually changed in the
  # file register as written — one edited post implicates one post's
  # readers, not the whole file's.
  discard state.context.track("@load " & absolute_path)
  let origin = state.context.arena.registerOrigin(sfYaml, absolute_path)
  state.context.arena.pushOrigin(origin)
  try:
    let content = state.read_source(absolute_path)
    let parsed = contentToJson(absolute_path, content)
    state.note_markdown_sources(parsed, stack.atoms)
    state.context.mergePath(stack.atoms, parsed)
  except IOError:
    fatal "Error reading file ", absolute_path
    raise
  except OSError:
    fatal "Error opening file ", absolute_path
    raise
  except YamlParserError:
    fatal "Error parsing file ", absolute_path
    raise
  except YamlConstructionError:
    fatal "Error constructing node tree ", absolute_path
    raise
  except CatchableError:
    fatal "Unknown exception!"
    raise
  finally:
    state.context.arena.popOrigin()
    state.context.untrack()
    stack.clear()

proc can_load_changes_only(state: State): bool =
  ## Whether the context holds the content as `@yaml` and `@markdown` left it,
  ## so that only what changed since has to be loaded.
  if state.render_filter.all or not state.has_previous_build or
     state.content_stamp.isNone or state.command_ran:
    return false
  if state.config.workflows.foldl(a + b.steps.countIt(it.module in ["@yaml", "yaml"]), 0) != 1:
    return false
  var
    loaders = 0
    scripts = false
    pages = false
  for workflow in state.config.built_workflows:
    # Routes are worked out when a workflow starts, before any step of it.
    if workflow.works_on_pages: pages = true
    for step in workflow.steps:
      case step.stepKind
      of "script":
        # What scripts change is compared when the last one is done. Before the
        # content is loaded or after a page has used it is another matter.
        if loaders == 0 or pages: return false
        scripts = true
      of "module":
        if step.module in ["@yaml", "yaml"]: inc loaders
        # A script before this one has to find the Markdown, not the HTML.
        if step.module in ["@markdown", "markdown"] and scripts: return false
      else: discard
  loaders == 1

proc set_script_keys_aside(state: State, keys: seq[seq[string]]): HashSet[int] =
  ## Give the scripts of this build the content as it is in the files, at the
  ## keys where those of the last build changed it. Returns the files that takes.
  let written = state.context.script_keys
  state.context.script_keys = @[]
  state.context.sets_aside = true
  for key in written:
    var from_files = false
    for i, other in keys:
      if other[0] == key:
        result.incl(i)
        from_files = true
    if from_files: state.context.set_aside(@[key], state.context.arena.newObj())
    elif state.context.lookupPath([key]) != InvalidNodeId:
      state.context.hidden.incl(key)

proc select_changes(state: State, files: seq[string], keys: seq[seq[string]],
                    changed_keys: seq[seq[string]]): HashSet[int] =
  ## Which of these content files to load: those that changed or are new, and
  ## those that share a key with one that did. `a.yaml` replaces everything at
  ## `a`, also what `a/b.yaml` had put there.
  let content_dir = state.config.directories.content
  var
    changed = initHashSet[string]()
    pending = changed_keys
  for path in state.changed_content: changed.incl(path.normalizedPath)
  for i, file in files:
    let path = content_dir / file
    if path.normalizedPath in changed: discard
    elif not state.context.known_consumer("@load " & path) or
         state.context.lookupPath(keys[i]) == InvalidNodeId: discard
    elif path.getLastModificationTime >= state.content_stamp.get:
      # Whoever listed the changes has missed it.
      state.changed_content.add(path)
    else: continue
    result.incl(i)
    pending.add(keys[i])
  while pending.len > 0:
    let key = pending.pop
    for i, other in keys:
      if i notin result and other.overlaps(key):
        result.incl(i)
        pending.add(other)
        # What it puts back is new to the pages that read it.
        state.changed_content.add(content_dir / files[i])

proc run*(step: Step, state: State) =
  let
    content_dir = state.config.directories.content
    glob = step.glob(content_dir / "**/*.{yml,yaml}")
    context_path_prefix = step.context_path_prefix("")

  # The stack is local to this run, so a configured prefix lives exactly
  # as long as the run — a second build in the same process (dev server
  # rebuilds) starts from a fresh stack instead of stacking the prefix
  # twice.
  var stack = newKeyStack()
  stack.add_dotted_path(context_path_prefix)

  var
    files: seq[string]
    keys: seq[seq[string]]
  for native in walk_dir_rec(content_dir, relative = true):
    let file = native.portable
    if file.matches(glob):
      files.add(file)
      stack.mark()
      stack.add_file_path(file)
      keys.add(stack.atoms)
      stack.clear()

  state.loads_changes_only = state.can_load_changes_only
  var selected, for_scripts: HashSet[int]
  if state.loads_changes_only:
    var changed_keys: seq[seq[string]]
    for path in state.changed_content:
      if path.isRelativeTo(content_dir):
        stack.mark()
        stack.add_file_path(path.relative_to(content_dir))
        changed_keys.add(stack.atoms)
        stack.clear()
    state.context.untracked:
      selected = state.select_changes(files, keys, changed_keys)
    for_scripts = state.set_script_keys_aside(keys)
    # A file is compared with what it was when its Markdown is converted, not
    # before. The outermost key of those that overlap is the one to set aside.
    for i in toSeq(selected).sortedByIt(keys[it].len):
      state.context.untracked:
        if state.context.lookupPath(keys[i]) != InvalidNodeId:
          state.context.set_aside(keys[i], state.context.arena.newObj())
  else:
    state.context.script_keys = @[]

  for i, file in files:
    if not state.loads_changes_only or i in selected or i in for_scripts:
      notice "Parsing: ", file
      state.parse(stack, content_dir / file, file)
      # These went to nodes that no page has read yet. `settle_context` finds
      # what is different about them.
      if state.loads_changes_only and state.context.is_aside(keys[i]):
        state.context.arena.clearTracking(
          state.context.consumer("@load " & content_dir / file))

proc loaded_key(state: State, absolute_path: string): seq[string] =
  ## The key a content file is loaded at, resolved the way run() loads it,
  ## including any configured context_path_prefix. Empty for a path outside
  ## the content directory.
  let content_dir = state.config.directories.content
  if content_dir == "" or not absolute_path.isRelativeTo(content_dir):
    return

  var prefix = ""
  for workflow in state.config.workflows:
    for step in workflow.steps:
      if step.module in ["@yaml", "yaml"]:
        prefix = step.context_path_prefix("")

  var stack = newKeyStack()
  stack.add_dotted_path(prefix)
  stack.add_file_path(absolute_path.relative_to(content_dir))
  stack.atoms

proc loaded_content*(state: State): seq[string] =
  ## The content files bound in the context, as absolute paths: every file
  ## a build loaded that has not been unloaded since.
  for label in state.context.consumer_names:
    if label.startsWith("@load "):
      let key = state.loaded_key(label[6 .. ^1])
      if key.len > 0 and state.context.lookupPath(key) != InvalidNodeId:
        result.add(label[6 .. ^1])

proc unload*(state: State, absolute_path: string) =
  ## A content file was removed: remove its key, under its own loader
  ## consumer, so everything that read it or listed its siblings
  ## invalidates exactly like a change would, and a collection paged over
  ## no longer has an entry for it.
  let key = state.loaded_key(absolute_path)
  if key.len == 0 or state.context.lookupPath(key) == InvalidNodeId:
    return

  notice "Unloading removed content: ",
    absolute_path.relative_to(state.config.directories.content)
  discard state.context.track("@load " & absolute_path)
  try:
    state.context.unbindPath(key)
  finally:
    state.context.untrack()
