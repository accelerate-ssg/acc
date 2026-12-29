import std/[algorithm, json, options, os, sequtils, sets, strutils, tables, times]
import yaml/[data, hints, native, parser, stream, tojson]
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
  ## No longer how content is loaded, see `contentToArena`; kept as what the
  ## direct loaders are tested against.
  if path.toLowerAscii.endsWith(".json"): jsonToJson(data) else: yamlToJson(data)

# ─── Loading straight into an arena ─────────────────────────────────────
#
# The loaders below build arena nodes from the parser's output, with no
# JsonNode in between, and give the tree `fromJson(contentToJson(...))`
# gives. Each container is created when it closes, at its exact size, so
# its children have lower ids than it does and a repeated key leaves the
# value it replaced behind, unreachable. That is why content is parsed into
# an arena of its own (`loadContent`) and only then copied or merged into
# the context.

proc scalar_node(arena: var Arena, content: string, tag: Tag): NodeId =
  ## NimYAML's `jsonFromScalar`, building an arena node: the tag decides the
  ## type, and a plain scalar's type is guessed from its content.
  var mapped: TypeHint
  case tag
  of yTagQuestionMark: mapped = guessType(content)
  of yTagExclamationMark, yTagString: mapped = yTypeUnknown
  of yTagBoolean:
    case guessType(content)
    of yTypeBoolTrue: mapped = yTypeBoolTrue
    of yTypeBoolFalse: mapped = yTypeBoolFalse
    else:
      raise newException(YamlConstructionError, "Invalid boolean value: " & content)
  of yTagInteger: mapped = yTypeInteger
  of yTagNull: mapped = yTypeNull
  of yTagFloat:
    case guessType(content)
    of yTypeFloat: mapped = yTypeFloat
    of yTypeFloatInf: mapped = yTypeFloatInf
    of yTypeFloatNaN: mapped = yTypeFloatNaN
    else:
      raise newException(YamlConstructionError, "Invalid float value: " & content)
  else: mapped = yTypeUnknown

  try:
    case mapped
    of yTypeInteger: arena.newInt(parseBiggestInt(content))
    of yTypeFloat: arena.newFloat(parseFloat(content))
    of yTypeFloatInf: arena.newFloat(if content[0] == '-': NegInf else: Inf)
    of yTypeFloatNaN: arena.newFloat(NaN)
    of yTypeBoolTrue: arena.newBool(true)
    of yTypeBoolFalse: arena.newBool(false)
    of yTypeNull: arena.newNull()
    else: arena.newStr(content)
  except ValueError as ve:
    var e = newException(YamlConstructionError, "Cannot parse numeric value")
    e.parent = ve
    raise e

type
  YamlLevel = object
    ## A sequence or mapping that has not ended yet.
    map: bool
    first: int        ## where its values start in YamlBuild.values
    first_key: int    ## where its keys start in YamlBuild.keys (mappings)
    expect_key: bool  ## a mapping's next scalar is a key
    anchor: int       ## its slot in YamlBuild.targets, or -1

  YamlBuild = object
    levels: seq[YamlLevel]
    values: seq[NodeId]
      ## The values of the open containers, innermost last.
    keys: seq[string]
      ## The keys of the open mappings, innermost last: the path to the value
      ## being read, for anything that wants to look at keys while loading.
    anchors: Table[Anchor, int]
      ## The slot in `targets` an anchor stands for. As in `constructJson`, an
      ## anchor is known from where its container starts, and for the rest of
      ## the stream, also in the documents after it.
    targets: seq[NodeId]
      ## InvalidNodeId while its container is still open.

proc anchor(b: var YamlBuild, anchor: Anchor, node: NodeId): int =
  if anchor == yAnchorNone: return -1
  result = b.targets.len
  b.targets.add(node)
  b.anchors[anchor] = result

proc add_value(b: var YamlBuild, node: NodeId, what: string) =
  ## Put a finished node in the container it is in.
  let top = b.levels.high
  if b.levels[top].map:
    if b.levels[top].expect_key:
      raise newException(YamlConstructionError, what)
    b.levels[top].expect_key = true
  b.values.add(node)

proc yamlToArena*(arena: var Arena, data: string): NodeId =
  ## Parse YAML into a new subtree of the arena, from NimYAML's event stream,
  ## and return its root: the tree `fromJson(yamlToJson(data))` gives, and
  ## the same exceptions for what that rejects. A stream of several documents,
  ## or of none, is an array of them.
  ##
  ## Three inputs give `yamlToJson` a tree with a nil or a cycle in it, which
  ## `fromJson` crashes on: an alias of an anchor that was never defined, an
  ## alias inside the container its anchor is on, and an alias of an anchor
  ## on a whole document that is a scalar (`constructJson` does not record
  ## that one). They raise YamlConstructionError here.
  var
    parser: YamlParser
    b: YamlBuild
    root = InvalidNodeId
    docs: seq[NodeId]
  parser.init()
  var events = parser.parse(data)
  try:
    while true:
      var event = events.next()
      case event.kind
      of yamlStartStream, yamlStartDoc: discard
      of yamlEndStream: break
      of yamlEndDoc:
        docs.add(root)
        root = InvalidNodeId
      of yamlStartSeq, yamlStartMap:
        let properties =
          if event.kind == yamlStartSeq: event.seqProperties else: event.mapProperties
        b.levels.add(YamlLevel(map: event.kind == yamlStartMap, first: b.values.len,
                               first_key: b.keys.len, expect_key: true,
                               anchor: b.anchor(properties.anchor, InvalidNodeId)))
      of yamlEndSeq, yamlEndMap:
        let level = b.levels.pop()
        let count = b.values.len - level.first
        var node: NodeId
        if level.map:
          node = arena.newObj(initialCap = count)
          # objSet keeps a repeated key where it was first, with the last
          # value, as the JsonNode's table does.
          for i in 0 ..< count:
            arena.objSet(node, b.keys[level.first_key + i], b.values[level.first + i])
          b.keys.setLen(level.first_key)
        else:
          node = arena.newArr(initialCap = count)
          for i in 0 ..< count:
            arena.arrPush(node, b.values[level.first + i])
        b.values.setLen(level.first)
        if level.anchor >= 0: b.targets[level.anchor] = node
        if b.levels.len == 0: root = node
        else: b.add_value(node, "non-scalar as key not allowed in JSON")
      of yamlScalar:
        let properties = event.scalarProperties
        if b.levels.len == 0:
          root = arena.scalar_node(event.scalarContent, properties.tag)
        elif b.levels[^1].map and b.levels[^1].expect_key:
          # Keys are taken as they are written, whatever their type.
          b.levels[^1].expect_key = false
          b.keys.add(move event.scalarContent)
          if properties.anchor != yAnchorNone:
            raise newException(YamlConstructionError,
                               "scalar keys may not have anchors in JSON")
        else:
          let node = arena.scalar_node(event.scalarContent, properties.tag)
          b.add_value(node, "")
          discard b.anchor(properties.anchor, node)
      of yamlAlias:
        let slot = b.anchors.getOrDefault(event.aliasTarget, -1)
        if slot < 0:
          raise newException(YamlConstructionError,
                             "alias of an unknown anchor: " & $event.aliasTarget)
        if b.targets[slot] == InvalidNodeId:
          raise newException(YamlConstructionError,
                             "alias inside the node it refers to: " & $event.aliasTarget)
        if b.levels.len == 0:
          raise newException(YamlConstructionError, "alias as a whole document")
        # The same node twice: copying it out of this arena makes two.
        b.add_value(b.targets[slot], "cannot use alias node as key in JSON")
  except YamlStreamError as e:
    # As loadToJson does: what the parser raised, not its wrapper.
    if e.parent of YamlParserError: raise (ref YamlParserError)(e.parent)
    raise
  if docs.len == 1:
    docs[0]
  else:
    let all = arena.newArr(initialCap = docs.len)
    for doc in docs: arena.arrPush(all, doc)
    all

proc jsonToArena*(arena: var Arena, data: string): NodeId =
  ## `jsonToJson` into an arena: the arena's JSON parser, and an empty or
  ## whitespace-only file as an empty array.
  if data.strip.len == 0:
    return arena.newArr(initialCap = 0)
  arena.loadJson(data)

proc contentToArena*(arena: var Arena, path, data: string): NodeId =
  ## Route by extension, as `contentToJson` does.
  if path.toLowerAscii.endsWith(".json"): arena.jsonToArena(data)
  else: arena.yamlToArena(data)

proc loadContent*(path, data: string): tuple[arena: Arena, root: NodeId] =
  ## Parse a content file into an arena of its own, which records nothing.
  ## Copy or merge it into the context from there: what fails to parse then
  ## leaves the context as it was.
  result.arena = initArena()
  result.arena.tracking = nil
  result.root = result.arena.contentToArena(path, data)

proc yamlLoad*(arena: var Arena, data: string, path: string): NodeId =
  ## Arena LoadProc for YAML content: a fresh subtree, every created node
  ## tagged with the file's origin. The nodes and their records are those
  ## `fromJson(contentToJson(path, data))` makes.
  let (content, root) = loadContent(path, data)
  let oid = arena.registerOrigin(sfYaml, path)
  arena.pushOrigin(oid)
  try:
    result = arena.copySubtree(content, root)
  finally:
    arena.popOrigin()

proc registerContentLoaders*(state: State) =
  ## Register the content loaders on the context's arena, so changed
  ## files can later be reloaded by extension without going through a
  ## step. One registration covers all three extensions; yamlLoad routes
  ## .json to the arena's JSON parser internally via contentToArena.
  state.context.arena.registerLoader("yaml", @[".yml", ".yaml", ".json"], yamlLoad)

proc parse(state: State, stack: var KeyStack, absolute_path, relative_path: string) =
  stack.mark()
  stack.add_file_path(relative_path)
  let key = stack.atoms
  stack.clear()
  state.loaded_keys.add(key)
  # The render pass binds these keys per page, so a file loaded at one of
  # them is shadowed in every template. Loading it anyway keeps the build
  # working for anything reading it by a longer path, but the file is not
  # reachable under its own name.
  if key.len == 1 and key[0] in RESERVED_CONTEXT_KEYS:
    warn "Content file ", relative_path, " binds the reserved context key '",
      key[0], "'; templates will see the value the render pass ",
      "sets there instead. Rename the file or nest it under a directory."
  # The file is parsed into an arena of its own first, so one that does not
  # parse leaves the context as it was.
  var content: tuple[arena: Arena, root: NodeId]
  try:
    content = loadContent(absolute_path, state.read_source(absolute_path))
    state.note_markdown_sources(content.arena, content.root, key)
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
  # One consumer per file: its write set is what a change to this file
  # invalidates. Loading merges into any subtree already bound at the
  # path, so on a reload only the nodes that actually changed in the
  # file register as written — one edited post implicates one post's
  # readers, not the whole file's.
  discard state.context.track("@load " & absolute_path)
  let origin = state.context.arena.registerOrigin(sfYaml, absolute_path)
  state.context.arena.pushOrigin(origin)
  try:
    state.context.mergePath(key, content.arena, content.root)
  except CatchableError:
    # Such as a key inside one that holds a scalar.
    fatal "Unknown exception!"
    raise
  finally:
    state.context.arena.popOrigin()
    state.context.untrack()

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
