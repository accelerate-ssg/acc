## Expands a parsed template path into the pages it produces.
##
## The template is parsed once, up front, and then expanded. Expansion only ever
## produces values, never new template text, so a data value containing braces
## or parentheses is inert.
##
## Expansion reads the context arena directly and never writes it: scopes,
## elements and the chain `$parent` walks travel as NodeIds, so every read the
## router performs is visible to the access log when a consumer is pushed. A
## produced RenderStateItem carries the nodes behind its item and items, which
## the engines read when they render the page.
##
## Router behaviour is specified by test/path_router_spec.nim, which drives
## this implementation through test/routing.nim.

import json, strutils, sets, tables
import std/options

import ../../logger
import arena_context_store
import ../render_state
import ../context_store
import ./path_template
import ./content_lookup
import ../../output_name

type
  Frame = object
    ## Where a branch of the expansion currently stands.
    scope: seq[NodeId]
      ## What a . prefix resolves against, and what a literal template takes as
      ## its item. One element normally; several after a merged segment, because
      ## then the scope is the group rather than one element.
    elements: seq[NodeId]
      ## The elements the enclosing binding contributed.
    bound: seq[NodeId]
      ## What `$parent` reads in a deeper binding: the element the enclosing
      ## binding bound, then the one it was bound under, and so on outwards.
      ## Empty at the root, and empty again once a segment has merged several
      ## elements, because then there is no single parent.
    key: string


proc normalize(arena: Arena, id: NodeId): string =
  ## The single conversion used both to name a page and to compare in a filter,
  ## so a name and the filter that selects it can never disagree.
  case arena.kind(id)
  of nkNull: ""
  of nkString: arena.getStr(id).strip()
  of nkInt: ($arena.getInt(id)).strip()
  of nkFloat: ($arena.getFloat(id)).strip()
  of nkBool: ($arena.getBool(id)).strip()
  else: ($arena.toJson(id)).strip()

proc as_set(arena: Arena, id: NodeId): HashSet[string] =
  ## Both sides of a comparison become sets, a scalar being a set of one, so a
  ## foreign key holding "junkkari" or ["junkkari"] behaves the same way.
  result = initHashSet[string]()

  if id == InvalidNodeId:
    return

  case arena.kind(id)
  of nkArray:
    for element in arrItems(arena, id):
      if arena.kind(element) in {nkObject, nkArray}:
        warn "Ignoring a non scalar value in a comparison: ", value = $arena.toJson(element)
      else:
        let text = normalize(arena, element)
        if text.len > 0:
          result.incl(text)
  of nkObject:
    warn "An object cannot be compared: ", value = $arena.toJson(id)
  of nkNull:
    discard
  else:
    let text = normalize(arena, id)
    if text.len > 0:
      result.incl(text)

proc dig(arena: Arena, id: NodeId, path: seq[string]): NodeId =
  result = id
  for atom in path:
    if result == InvalidNodeId or arena.kind(result) != nkObject:
      return InvalidNodeId
    result = arena.objGet(result, atom)

proc dig_parent(arena: Arena, chain: seq[NodeId], path: seq[string]): NodeId =
  ## `$parent.a.b`: the path read from the first element of the chain. While
  ## the walk is still on the chain, the atom `parent` steps to the next
  ## element out, and so hides an attribute of that name; once an attribute
  ## has been read, or the chain has no element further out, `parent` is an
  ## attribute like any other.
  var level = 0
  result = chain[0]
  for atom in path:
    if result == InvalidNodeId or arena.kind(result) != nkObject:
      return InvalidNodeId
    if level >= 0 and atom == "parent" and level + 1 < chain.len:
      level.inc
      result = chain[level]
    else:
      level = -1
      result = arena.objGet(result, atom)

proc resolve_reference(arena: Arena, frame: Frame, reference: Reference,
                       source_path: string): HashSet[string] =
  case reference.kind
  of refKey:
    result = initHashSet[string]()
    let text = frame.key.strip()
    if text.len > 0: result.incl(text)
  of refParent:
    if frame.bound.len == 0:
      raise newException(ValueError,
        "$parent is not available in '" & source_path &
        "' because the enclosing segment merged several elements onto one page." &
        " Use $key, or bind a single element.")
    result = as_set(arena, dig_parent(arena, frame.bound, reference.path))

proc names_for(arena: Arena, element: NodeId, default_name: string,
               selector: Selector): seq[string] =
  result = @[]

  if selector.attribute.len == 0:
    return @[default_name]

  let value = dig(arena, element, selector.attribute)

  if value == InvalidNodeId:
    return @[]

  # An attribute names one page per scalar it holds, whether it holds one value
  # or a list of them. Naming has to tolerate shape the same way comparison
  # does, or a template breaks the day a customer's scalar arrives wrapped in an
  # array. The trailing [] stays available to say a list is expected, and warns
  # when it is not.
  if arena.kind(value) == nkArray:
    for entry in arrItems(arena, value):
      let text = normalize(arena, entry)
      if text.len > 0:
        result.add(text)
  else:
    if selector.flatten:
      warn "'", attribute = selector.attribute.join("."), "[]' expected a list but found ",
        value = $arena.toJson(value), ", naming it as a single value."

    let text = normalize(arena, value)
    if text.len > 0:
      result.add(text)

proc source_entries(arena: Arena, frame: Frame, root: NodeId,
                    binding: Binding): tuple[found: bool, entries: seq[(string, NodeId)]] =
  ## Resolves the binding's collection and lists its entries: the name an
  ## element takes when there is no selector, and the element. A merged scope
  ## with no collection path is the group itself.
  result = (false, @[])

  var source = InvalidNodeId
  if binding.scoped:
    if binding.collection.len == 0:
      # A selector names each element by one of its attributes, so the
      # collection is whatever the enclosing binding contributed — however
      # many that is. A group of one is still a group: letting the count
      # decide would make the route depend on how many rows happen to
      # share a grouping value, so adding a second product to a category
      # would make its sibling's page appear.
      if binding.selector.attribute.len > 0 and frame.elements.len > 0:
        result.found = true
        for index, element in frame.elements:
          result.entries.add(($index, element))
        return
      if frame.scope.len > 1:
        # The merged group acts as the collection.
        result.found = true
        for index, element in frame.scope:
          result.entries.add(($index, element))
        return
      source = frame.scope[0]
    else:
      # Digging into a merged scope finds nothing, as before: there is no
      # single object to resolve the path against.
      if frame.scope.len == 1:
        source = dig(arena, frame.scope[0], binding.collection)
  else:
    source = dig(arena, root, binding.collection)

  if source == InvalidNodeId:
    return

  case arena.kind(source)
  of nkObject:
    result.found = true
    for key, value in objPairs(arena, source):
      result.entries.add((key, value))
  of nkArray:
    result.found = true
    var index = 0
    for value in arrItems(arena, source):
      result.entries.add(($index, value))
      index.inc
  else:
    discard

proc group_elements(
  arena: Arena,
  frame: Frame,
  binding: Binding,
  entries: seq[(string, NodeId)],
  source_path: string
): OrderedTable[string, seq[NodeId]] =
  ## Filters, names, and groups. Elements landing on the same name merge, which
  ## is all that grouping is. Insertion order is kept so the output order
  ## follows the order of the data.
  result = initOrderedTable[string, seq[NodeId]]()

  for (default_name, element) in entries:
    if binding.filter.isSome:
      let
        filter = binding.filter.get()
        left = as_set(arena, dig(arena, element, filter.attribute))
        right = resolve_reference(arena, frame, filter.reference, source_path)

      if (left * right).len == 0:
        continue

    for name in names_for(arena, element, default_name, binding.selector):
      if result.hasKey(name):
        result[name].add(element)
      else:
        result[name] = @[element]

proc join_path(prefix, addition: string): string =
  if prefix.len > 0: prefix & "/" & addition
  else: addition

proc calculate_render_state_items_for*(
  store: ContextStore,
  source_path: string,
  output_name: OutputNamer = default_output_name
): seq[RenderStateItem] =
  ## `output_name` is the rule of the engine that renders the template, which
  ## names the page; the router only expands what it named.
  result = @[]

  let template_path = parse_path_template(source_path, output_name)

  if template_path.segments.len == 0:
    return

  var frontier = @[(
    "",
    Frame(
      scope: @[store.root],
      elements: @[],
      bound: @[],
      key: ""
    )
  )]

  for index, segment in template_path.segments:
    let is_last = index == template_path.segments.high
    var next: seq[(string, Frame)] = @[]

    for (path_so_far, frame) in frontier:

      if segment.binding.isNone:
        let joined = join_path(path_so_far, segment.prefix)

        if is_last:
          var
            item_nodes = frame.scope
            items_nodes = frame.elements
            lookup: ContentLookup
          if frame.scope == @[store.root] and frame.elements.len == 0:
            # Outside any dynamic directory, so every segment so far is a
            # directory, which is a key: the template's own content is at
            # its path. Without any there, the whole context, as before.
            let directories =
              if path_so_far.len > 0: path_so_far.split('/') else: @[]
            # Untracked: the engine looks again for the page, which is the
            # consumer that depends on the answer, and a miss here would make
            # the router depend on every key of the root.
            lookup = content_lookup(directories, segment.prefix)
            store.untracked:
              let own = store.arena.content_item(store.root, lookup)
              if own != InvalidNodeId: item_nodes = @[own]
              items_nodes = store.arena.content_items(store.root, lookup)

          result.add(init_render_state_item(
            source_path = source_path,
            output_path = joined,
            item_nodes = item_nodes,
            items_nodes = items_nodes,
            content = lookup
          ))
        else:
          next.add((joined, frame))

        continue

      let
        binding = segment.binding.get()
        (found, entries) = source_entries(store.arena, frame, store.root, binding)

      if not found:
        warn "Skipping '", `template` = source_path, "': no collection '",
          collection = binding.collection.join("."), "' to expand."
        continue

      for name, elements in group_elements(store.arena, frame, binding, entries, source_path):
        let
          joined = join_path(path_so_far, segment.prefix & name & segment.suffix)
          single = elements.len == 1

        if is_last:
          result.add(init_render_state_item(
            source_path = source_path,
            output_path = joined,
            item_nodes = if single: elements else: @[],
            items_nodes = elements
          ))
        else:
          next.add((joined, Frame(
            scope: elements,
            elements: elements,
            bound: if single: elements[0] & frame.bound else: @[],
            key: name
          )))

    frontier = next

when isMainModule:
  import std/[sequtils, unittest]

  proc liquid_name(file_name: string): string {.nimcall, raises: [].} =
    output_name(file_name, ".liquid")

  proc routed(ctx: JsonNode, file: string): seq[string] =
    let store = newContextStore()
    store.root = store.arena.fromJson(ctx)
    store.calculate_render_state_items_for(file, output_name = liquid_name)
      .mapIt(it.output_path)

  suite "file_router: output names":
    test "the engine's rule names the page":
      check (%* {}).routed("about.liquid") == @["about.html"]
      check (%* {}).routed("about.html.liquid") == @["about.html"]
      check (%* {}).routed("sitemap.xml.liquid") == @["sitemap.xml"]

    test "a value's dots are not an ending":
      let ctx = %* {"posts": [{"slug": "leaving-node.js"}]}
      check ctx.routed("{posts[slug]}.liquid") == @["leaving-node.js.html"]
