## The document as a script sees it: `script/types.PageHost` over a
## `Document`. The engine on the other side knows none of these types, so
## what crosses is numbers and text, and every number is checked before it
## is used as an index.

import std/[options, tables]

import script/types
import types/html/[document, selector]

const index_bits = 32

proc handle*(n: Node): NodeHandle {.inline.} =
  ## Part and index in one number. JavaScript keeps 53 bits exactly, which
  ## leaves 21 for the part: two million insertions into one page.
  (n.part.int64 shl index_bits) or n.index.int64

proc node_of(doc: Document, handle: NodeHandle): Node =
  let
    part = handle shr index_bits
    index = handle and 0xffff_ffff'i64
  if handle < 0 or part >= doc.parts.len or
     index >= doc.parts[part.int].tokens.len:
    raise newException(ValueError, "no such element in this page")
  Node(part: part.int32, index: index.int32)

proc new_page_host*(doc: ref Document): PageHost =
  ## A host over whatever `doc` holds at the time of each call, so one
  ## serves every page of a step. Selectors are compiled the first time
  ## they are seen and kept as long as the host is.
  var selectors = initTable[string, Selector]()

  proc compiled(text: string): lent Selector =
    if text notin selectors: selectors[text] = compile(text)
    selectors[text]

  new result
  result.select = proc (selector: string): seq[NodeHandle] =
    for n in doc[].select(compiled(selector)): result.add n.handle
  result.matches = proc (node: NodeHandle, selector: string): bool =
    doc[].matches(doc[].node_of(node), compiled(selector))
  result.parent = proc (node: NodeHandle): NodeHandle =
    let above = doc[].parent_of(doc[].node_of(node))
    if above.index < 0: NoNode else: above.handle
  result.name = proc (node: NodeHandle): string =
    doc[].name(doc[].node_of(node))
  result.get_attribute = proc (node: NodeHandle, name: string,
                              value: var string): bool =
    let found = doc[].attribute(doc[].node_of(node), name)
    if found.is_some: value = found.get
    found.is_some
  result.set_attribute = proc (node: NodeHandle, name, value: string) =
    doc[].set_attribute(doc[].node_of(node), name, value)
  result.remove_attribute = proc (node: NodeHandle, name: string) =
    doc[].remove_attribute(doc[].node_of(node), name)
  result.insert_before = proc (node: NodeHandle, markup: string) =
    doc[].insert_before(doc[].node_of(node), markup)
  result.insert_after = proc (node: NodeHandle, markup: string) =
    doc[].insert_after_element(doc[].node_of(node), markup)

when isMainModule:
  import std/unittest

  suite "the page a script sees":
    setup:
      let doc = new Document
      doc[] = tokenize("<ul class=\"k\"><li>a</li></ul><img src=\"/a?b&amp;c\">")
      let host = new_page_host(doc)
      var value = ""

    test "reads":
      let items = host.select("ul > li")
      check items.len == 1
      check host.name(items[0]) == "li"
      let list = host.parent(items[0])
      check host.matches(list, ".k")
      check host.parent(list) == NoNode
      check host.get_attribute(host.select("img")[0], "src", value)
      check value == "/a?b&c"
      check not host.get_attribute(list, "id", value)

    test "writes":
      let img = host.select("img")[0]
      host.set_attribute(img, "loading", "lazy")
      host.remove_attribute(img, "src")
      host.insert_after(host.select("ul")[0], "<hr>")
      host.insert_before(host.select("hr")[0], "<br>")
      check doc[].serialize ==
        "<ul class=\"k\"><li>a</li></ul><br><hr><img loading=\"lazy\">"

    test "serves the next page too":
      discard host.select("img")
      doc[] = tokenize("<p><img></p>")
      check host.name(host.parent(host.select("img")[0])) == "p"

    test "refuses what is not an element of the page":
      for bad in [NoNode, 999'i64, 5'i64 shl 32, int64.high]:
        expect ValueError: discard host.name(bad)
      expect SelectorError: discard host.select("img:hover")
