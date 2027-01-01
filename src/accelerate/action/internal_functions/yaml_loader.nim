from std/json import JsonParsingError
import std/[algorithm, options, os, sequtils, sets, strutils, tables, times]
import yaml/[data, hints, native, parser, stream]
import ../../logger
import ../../portable_path

import ../../state as state_module
import ../../config
import arena_context_store
import ./[step_helpers, key_stack]
import ../../page_context
import ../../plugins/registry
import ../../types/value_tests

# ─── Loading straight into an arena ─────────────────────────────────────
#
# The loaders below build arena nodes from the parser's output, with no
# JsonNode in between, and give the tree std/json and NimYAML's JSON
# construction gave before them (test/direct_loaders.frozen.txt). Each container is created when it closes, at its exact size, so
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

type NoVisitor = object
  ## The visitor the plain `yamlToArena` passes: every event is an empty
  ## inline proc, so the calls compile away.

proc enterKey(v: var NoVisitor, key: openArray[char]) {.inline.} = discard
proc enterIndex(v: var NoVisitor, index: int) {.inline.} = discard
proc leave(v: var NoVisitor) {.inline.} = discard
proc scalar(v: var NoVisitor, arena: var Arena, node: NodeId) {.inline.} = discard
proc aliased(v: var NoVisitor, arena: Arena, node: NodeId) {.inline.} = discard

proc yamlToArena*[V](arena: var Arena, data: string, visitor: var V,
                     documents: var int): NodeId =
  ## `yamlToArena(arena, data)`, telling `visitor` about each value while the
  ## stream is parsed, as the arena's `loadJson` does: `enterKey`,
  ## `enterIndex`, `leave` and `scalar` at the same points, found at compile
  ## time where this is called. The tree and node ids are the same.
  ##
  ## And one more, `aliased(v: var V, arena: Arena, node: NodeId)`, between
  ## the `enter…` and the `leave` of an alias: the node it stands for, which
  ## the visitor has seen at its anchor already, is at this path as well.
  ##
  ## The visitor sees each document's values at the paths they have in the
  ## document. `documents` is how many there were: for any other number
  ## than one the tree is an array of them, and the paths are not the ones
  ## the visitor saw.
  ##
  ## Three inputs gave `loadToJson` a tree with a nil or a cycle in it, which
  ## `fromJson` crashes on: an alias of an anchor that was never defined, an
  ## alias inside the container its anchor is on, and an alias of an anchor
  ## on a whole document that is a scalar (`constructJson` does not record
  ## that one). They raise YamlConstructionError here.
  mixin enterKey, enterIndex, leave, scalar, aliased
  template entering() =
    # A value starts: in a sequence, that is the next element. In a mapping
    # it is the value of the key read last, entered at the key.
    if b.levels.len > 0 and not b.levels[^1].map:
      enterIndex(visitor, b.values.len - b.levels[^1].first)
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
        entering()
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
        else:
          b.add_value(node, "non-scalar as key not allowed in JSON")
          leave(visitor)
      of yamlScalar:
        let properties = event.scalarProperties
        if b.levels.len == 0:
          root = arena.scalar_node(event.scalarContent, properties.tag)
          scalar(visitor, arena, root)
        elif b.levels[^1].map and b.levels[^1].expect_key:
          # Keys are taken as they are written, whatever their type.
          b.levels[^1].expect_key = false
          b.keys.add(move event.scalarContent)
          if properties.anchor != yAnchorNone:
            raise newException(YamlConstructionError,
                               "scalar keys may not have anchors in JSON")
          enterKey(visitor, b.keys[^1])
        else:
          entering()
          let node = arena.scalar_node(event.scalarContent, properties.tag)
          scalar(visitor, arena, node)
          b.add_value(node, "")
          discard b.anchor(properties.anchor, node)
          leave(visitor)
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
        entering()
        b.add_value(b.targets[slot], "cannot use alias node as key in JSON")
        aliased(visitor, arena, b.targets[slot])
        leave(visitor)
  except YamlStreamError as e:
    # As loadToJson does: what the parser raised, not its wrapper.
    if e.parent of YamlParserError: raise (ref YamlParserError)(e.parent)
    raise
  documents = docs.len
  if docs.len == 1:
    docs[0]
  else:
    let all = arena.newArr(initialCap = docs.len)
    for doc in docs: arena.arrPush(all, doc)
    all

proc yamlToArena*(arena: var Arena, data: string): NodeId =
  ## Parse YAML into a new subtree of the arena, from NimYAML's event stream,
  ## and return its root: the tree NimYAML's `loadToJson` gave, and the same
  ## exceptions for what that rejects. A stream of several documents,
  ## or of none, is an array of them.
  var
    visitor: NoVisitor
    documents: int
  arena.yamlToArena(data, visitor, documents)

proc jsonToArena*(arena: var Arena, data: string): NodeId =
  ## JSON into an arena with the arena's JSON parser, and an empty or
  ## whitespace-only file as an empty array, as an empty YAML stream is.
  if data.strip.len == 0:
    return arena.newArr(initialCap = 0)
  arena.loadJson(data)

proc contentToArena*(arena: var Arena, path, data: string): NodeId =
  ## Route by extension: .json takes the arena's JSON parser, everything
  ## else is YAML.
  if path.toLowerAscii.endsWith(".json"): arena.jsonToArena(data)
  else: arena.yamlToArena(data)

proc loadContent*(path, data: string): tuple[arena: Arena, root: NodeId] =
  ## Parse a content file into an arena of its own, which records nothing.
  ## Copy or merge it into the context from there: what fails to parse then
  ## leaves the context as it was.
  result.arena = initArena()
  result.arena.tracking = nil
  result.root = result.arena.contentToArena(path, data)

proc loadContent*(path, data: string, visitor: var LoadVisitor):
    tuple[arena: Arena, root: NodeId] =
  ## `loadContent`, with `visitor` testing the values as they are parsed.
  result.arena = initArena()
  result.arena.tracking = nil
  if not path.toLowerAscii.endsWith(".json"):
    var documents: int
    result.root = result.arena.yamlToArena(data, visitor, documents)
    if documents != 1: visitor.start_over(result.arena, result.root)
  elif data.strip.len == 0:
    result.root = result.arena.newArr(initialCap = 0)
  else:
    result.root = result.arena.loadJson(data, visitor)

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
  # The values are tested as they are parsed, if any step declared a test.
  let testing = state.context.value_tests.any
  var visitor: LoadVisitor
  if testing:
    var existing: bool
    state.context.untracked:
      existing = state.context.lookupPath(key) != InvalidNodeId
    visitor = init_load_visitor(state.context.value_tests, key, existing)
  var content: tuple[arena: Arena, root: NodeId]
  try:
    content =
      if testing: loadContent(absolute_path, state.read_source(absolute_path), visitor)
      else: loadContent(absolute_path, state.read_source(absolute_path))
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
  except JsonParsingError as e:
    fatal "Error parsing file ", absolute_path, ": ", e.msg
    e.msg = "Could not parse " & absolute_path & ": " & e.msg
    raise
  except CatchableError as e:
    fatal "Error loading file ", absolute_path, ": ", e.msg
    e.msg = "Could not load " & absolute_path & ": " & e.msg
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
    # Where it was bound, read back by `loaded_content`, `unload` and the plan.
    let at = addr state.context.loaded_at.mgetOrPut(absolute_path, @[])
    if key notin at[]: at[].add(key)
  except CatchableError as e:
    # Such as a key inside one that holds a scalar.
    fatal "Error merging file ", absolute_path, " at ", key.join("."), ": ", e.msg
    e.msg = "Could not merge " & absolute_path & " at " & key.join(".") & ": " & e.msg
    raise
  finally:
    state.context.arena.popOrigin()
    state.context.untrack()
  # Only now that the file is merged are its values where the steps that
  # declared a test find them.
  if testing:
    state.context.untracked:
      visitor.record(content.arena, content.root, state.context.arena,
                     state.context.root)

proc can_load_changes_only(state: State): bool =
  ## Whether the context holds the content as the loader steps and `@markdown`
  ## left it, so that only what changed since has to be loaded. The files of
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
        # between two loader steps may write a file the later one loads, after
        # the files to load were chosen.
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

proc content_id*(path: string): string =
  ## The id of a content file as a source: its absolute path, normalized, so
  ## that `content/../content/a.json`, a doubled separator or `/` against `\`
  ## on Windows name the file it was loaded as.
  path.normalizedPath

proc content_id(content_dir, file: string): string =
  content_id(content_dir / file)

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
    let path = content_id(content_dir, file)
    if path in changed: discard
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
        state.changed_content.add(content_id(content_dir, files[i]))

proc key_of(prefix, file: string): seq[string] =
  ## The key a content file, relative to `content`, is loaded at under this
  ## prefix.
  var stack = newKeyStack()
  stack.add_dotted_path(prefix)
  stack.add_file_path(file)
  stack.atoms

proc key_of(step: Step, file: string): seq[string] =
  ## The key a loader step loads a content file at, relative to `content`.
  key_of(step.context_path_prefix(""), file)

var content_glob_matches*: int
  ## How many content files the loader steps matched against their globs, for
  ## the test that a build does so once per file and step, when it lists them.

proc share_of(step: Step, workflow: string, content_dir: string): LoaderShare =
  ## The files the step loads, in the order of their paths, written with / and
  ## compared byte by byte, not in the order the filesystem lists them, so that
  ## every platform builds the same context. The order decides the order of a
  ## directory's entries in the context, and which file's values are merged last
  ## where two share a key: `a.yaml` comes before `a/b.yaml`, whose values win.
  result = LoaderShare(workflow: workflow, step: step)
  let glob = step.content_glob
  for native in walk_dir_rec(content_dir, relative = true):
    let file = native.portable
    {.cast(gcsafe).}: inc content_glob_matches
    if file.matches(glob): result.files.add(file)
  result.files.sort(system.cmp[string])
  for file in result.files: result.keys.add(step.key_of(file))

proc loaded_keys_of*(state: State, id: string): seq[seq[string]] =
  ## The keys the content source with this id, a file's absolute path, was
  ## bound at, as recorded when it was bound. Empty for one that is not loaded.
  state.context.loaded_at.getOrDefault(content_id(id))

proc loaded_key*(state: State, id: string): seq[string] =
  ## The key of a content source whose value is the one that counts: the last
  ## it was bound at, by the step that loads it last.
  let keys = state.loaded_keys_of(id)
  if keys.len > 0: keys[^1] else: @[]

proc plan_loads(state: State) =
  ## Choose, for every loader step of this build, which of its files to load,
  ## over all of them together, and set aside what they replace. Each step
  ## loads its share when it runs. Planned apart, a step would set aside a key
  ## an earlier one has just loaded below.
  state.load_planned = true
  let content_dir = state.config.directories.content
  for workflow in state.config.built_workflows:
    for step in workflow.steps:
      if step.stepKind == "module" and step.loads_content:
        state.load_plan.add(step.share_of(workflow.name, content_dir))

  state.loads_changes_only = state.can_load_changes_only
  if not state.loads_changes_only:
    state.context.script_keys = @[]
    for share in state.load_plan.mitems:
      for i in 0 ..< share.files.len: share.load.incl(i)
    return

  # One list of every step's files, in the order of the steps.
  var
    files: seq[string]
    keys: seq[seq[string]]
    owner: seq[(int, int)]
  for s, share in state.load_plan:
    for i, file in share.files:
      files.add(file)
      keys.add(share.keys[i])
      owner.add((s, i))
  # What the removed files were bound at: the files listed now are selected
  # by what they are.
  var selected: HashSet[int]
  state.context.untracked:
    selected = state.select_changes(files, keys, state.gone_keys)
  let for_scripts = state.set_script_keys_aside(keys)
  # A file is compared with what it was when its Markdown is converted, not
  # before. The outermost key of those that overlap is the one to set aside.
  for i in toSeq(selected).sortedByIt(keys[it].len):
    state.context.untracked:
      if state.context.lookupPath(keys[i]) != InvalidNodeId:
        state.context.set_aside(keys[i], state.context.arena.newObj())
  for i in selected + for_scripts:
    let (s, f) = owner[i]
    state.load_plan[s].load.incl(f)

proc run*(step: Step, state: State) =
  let content_dir = state.config.directories.content
  if not state.load_planned: state.plan_loads()

  # This step's share of the plan. A workflow that the build does not run as
  # such, as `acc run` runs one, loads all its files.
  var share: LoaderShare
  var planned = false
  let workflow = state.current_workflow.name
  for candidate in state.load_plan.mitems:
    if not candidate.ran and candidate.workflow == workflow and
       candidate.step == step:
      candidate.ran = true
      share = candidate
      planned = true
      break
  if not planned:
    share = step.share_of(workflow, content_dir)
    for i in 0 ..< share.files.len: share.load.incl(i)

  var stack = newKeyStack()
  stack.add_dotted_path(step.context_path_prefix(""))
  for i, file in share.files:
    if i notin share.load: continue
    notice "Parsing: ", file
    state.parse(stack, content_id(content_dir, file), file)
    # These went to nodes that no page has read yet. `settle_context` finds
    # what is different about them. A file that another step loads at a key
    # that is not aside keeps what it wrote there.
    let path = content_id(content_dir, file)
    if state.loads_changes_only and
       state.loaded_keys_of(path).allIt(state.context.is_aside(it)):
      state.context.arena.clearTracking(state.context.consumer("@load " & path))

proc loaded_content*(state: State): seq[string] =
  ## The content files bound in the context, as absolute paths: every file
  ## a build loaded that has not been unloaded since.
  for id, keys in state.context.loaded_at:
    if keys.anyIt(state.context.lookupPath(it) != InvalidNodeId):
      result.add(id)

proc unload*(state: State, removed: string) =
  ## A content file was removed: remove its keys, under its own loader
  ## consumer, so everything that read it or listed its siblings
  ## invalidates exactly like a change would, and a collection paged over
  ## no longer has an entry for it.
  let absolute_path = content_id(removed)
  let recorded = state.loaded_keys_of(absolute_path)
  state.gone_keys.add(recorded)
  state.context.loaded_at.del(absolute_path)
  let keys = recorded.filterIt(state.context.lookupPath(it) != InvalidNodeId)
  if keys.len == 0: return

  notice "Unloading removed content: ",
    absolute_path.relative_to(state.config.directories.content)
  discard state.context.track("@load " & absolute_path)
  try:
    for key in keys: state.context.unbindPath(key)
  finally:
    state.context.untrack()

type LoadApartError* = object of CatchableError
  file*: string  ## the file that could not be read or parsed

var loads_apart*: int
  ## How many files `load_apart` parsed, for the test that a build never does.

proc load_apart*(state: State, files: openArray[string]): ContextStore =
  ## These content files, given as absolute paths, loaded into a context of
  ## their own as a full build loads them: in the order of their paths, at their
  ## keys, each under its `@load` consumer and with an origin of its own. For
  ## `acc dev`, which looks there for what files merged over each other. Reads
  ## them from disk, and changes nothing of the state. Raises what parsing a
  ## file raises.
  let content_dir = state.config.directories.content
  var ordered: seq[(string, string)]
  for path in files: ordered.add((path.relative_to(content_dir).portable, path))
  ordered.sort(system.cmp)
  result = newContextStore()
  for (_, path) in ordered:
    {.cast(gcsafe).}: inc loads_apart
    let keys = state.loaded_keys_of(path)
    if keys.len == 0: continue
    var content: tuple[arena: Arena, root: NodeId]
    try: content = loadContent(path, readFile(path))
    except CatchableError as e:
      raise (ref LoadApartError)(msg: e.msg, file: path)
    discard result.track("@load " & path)
    result.arena.pushOrigin(result.arena.registerOrigin(sfYaml, path))
    try:
      for key in keys: result.mergePath(key, content.arena, content.root)
    finally:
      result.arena.popOrigin()
      result.untrack()
