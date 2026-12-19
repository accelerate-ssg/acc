## A rendered page, held as a flat array of spans so post-processing can
## work on structure without paying for a tree.
##
## The shape: a token is a kind plus an offset and a length into a
## buffer. An attribute is two more such spans. Nothing here copies page
## text. A pass that drops an attribute or rewrites a URL leaves a mark and
## a line in its part's edit log; serialization copies the source between
## the logged edits in whole runs, so what no pass touched comes out
## exactly as it went in and costs a `copyMem`.
##
## Why not a tree: a DOM allocates an object per element, a child list
## per parent and a string table per attribute set, and Nim's own
## htmlparser cannot round-trip a page anyway. It drops the doctype,
## reorders attributes and HTML-escapes the contents of script, which
## breaks the JavaScript. A flat array gives ancestor queries as integer
## hops through contiguous memory and serializes byte for byte.
##
## Why after rendering rather than in the template: a template's literal
## chunks are arbitrary slices between its own tags, so a single element
## routinely spans several of them and none is parseable HTML on its own.
##
## ## Parts
##
## A pass that adds markup adds a **part**: the markup, tokenized once
## when it was handed over, hung off the token it was inserted at. The
## page is part 0 and every insertion is a part of its own, so a document
## is a small forest that reads as one page.
##
## That costs a parse of the new text and buys the thing text insertion
## could not give: a later pass sees what an earlier one added. The URL
## hasher rewrites a `srcset` that another pass wrote a moment ago; a
## selector matches `picture > source` across the seam, because a part's
## roots know which element they stand under. Passes compose in any
## order, which is the whole argument.
##
## Nothing a pass does moves an index. A `Node` — a part and a position
## in it — stays good for the life of the document, however much is
## inserted before or after it.
##
## See the tag and attribute vocabularies alongside: classifying a name
## once at parse time is what makes the sets, the skips and a correct
## parent chain possible. `selector.nim` is how a pass says which
## elements it is about.

import std/[algorithm, options, strutils, tables]
{.push warning[Deprecated]: off.}
from std/htmlparser import entity_to_utf8
{.pop.}

import types/html/tags
import types/html/attrs

type
  TokenKind* = enum
    tkText,      ## character data
    tkRaw,       ## contents of script or style, never interpreted
    tkComment,
    tkDoctype,   ## doctype and other bang or question constructs
    tkOpen,      ## <tag ...> or <tag ... />
    tkClose      ## </tag>

  Attr* = object
    attr*: AttrKind               ## resolved once, at parse time
    name_start*, name_len*: int32
    val_start*, val_len*: int32   ## val_len < 0: the attribute had no value
    quote*: char
    dropped: bool                 ## set through drop_attributes, which logs it
    replacement: int32            ## 1-based into the part's replacements, 0: none

  Token* = object
    kind*: TokenKind
    tag*: TagKind                 ## resolved once, at parse time
    start*, len*: int32           ## span into the part's src
    name_len*: int32              ## still needed to emit a custom name
    self_closing*: bool
    parent*: int32                ## enclosing tkOpen in this part, -1 at its top
    attrs_at*, attrs_len*: int32  ## slice into the part's attrs
    dropped: bool                 ## set through drop_token, which logs it

  InsertAt* = enum
    insBefore, insAfter

  Node* = object
    ## Where a token is. An index alone stopped being enough once a
    ## document could hold more than one token array.
    part*: int32
    index*: int32

  Part* = object
    ## One token array over one buffer. Part 0 is the page as it was
    ## rendered; the rest are what passes added, each parsed once.
    src*: string
    tokens*: seq[Token]
    attrs*: seq[Attr]
    ## Values passes have written. Beside the attrs rather than in them,
    ## so an Attr stays small and holds nothing that needs destroying.
    replacements: seq[string]
    ## How much of `src` is page. What follows it is the names of
    ## attributes passes have added, put there so that a name is a span
    ## into `src` whoever wrote it.
    page_len: int32
    ## The edit log: what `serialize` has to do something about. Kept in
    ## the order the edits were made, and sorted when written out.
    edited_attrs: seq[int32]
    dropped_tokens: seq[int32]
    ## Where this part hangs, and on which side of it. Meaningless for
    ## part 0, which hangs nowhere.
    anchor*: Node
    where*: InsertAt

  Document* = object
    parts*: seq[Part]
    ## What the page actually contains, the inserted parts included.
    ## Free to maintain, and it lets a pass that does not apply cost
    ## nothing at all rather than scanning to discover it has no work.
    tags_present*: set[TagKind]
    attrs_present*: set[AttrKind]

proc page*(doc: Document): lent Part {.inline.} =
  ## The page's own part, which is what most things mean by "the
  ## document" — everything else in it was put there by a pass.
  doc.parts[0]

proc token*(doc: Document, n: Node): Token {.inline.} =
  doc.parts[n.part].tokens[n.index]

proc node*(index: int): Node {.inline.} =
  ## A token of the page itself, for a caller that has an index in hand
  ## rather than something `select` handed it.
  Node(part: 0, index: index.int32)

proc dropped*(a: Attr): bool {.inline.} = a.dropped
proc dropped*(t: Token): bool {.inline.} = t.dropped

proc replaced*(a: Attr): bool {.inline.} =
  ## Whether a pass has written this attribute a new value.
  a.replacement > 0

proc replacement*(doc: Document, part: int32, a: Attr): lent string {.inline.} =
  ## The value a pass wrote. Only for an attribute that is `replaced`.
  doc.parts[part].replacements[a.replacement - 1]

template add_span(dst: var string, source: string, start, length: int) =
  if length > 0:
    let at = dst.len
    dst.setLen(at + length)
    copyMem(addr dst[at], unsafeAddr source[start], length)

# ------------------------------------------------------------------- parse

# Parsing reads every byte of every page, and the bounds and overflow
# checks are a good part of what that costs, so a release build leaves
# them out here and in the name lookups. Every other build keeps them,
# which is what makes the malformed pages in the tests below worth
# running: a bad index there is an error rather than a stray read.
{.push checks: not (defined(release) or defined(danger)).}

proc find_raw_close(src: string, start: int, name: string): int =
  ## Where a raw text element's own end tag begins, or -1 for a page that
  ## never closes it. Matched without regard to case, like every other
  ## name: a lowercase-only search walks straight past `</SCRIPT>` and
  ## takes the rest of the page for script. The name also has to end
  ## where a tag name may end, so `</scriptish>` inside a string does not
  ## close the script that holds it.
  var i = start
  while true:
    let lt = src.find('<', i)
    if lt < 0: return -1
    let after = lt + 2 + name.len
    if lt + 1 < src.len and src[lt + 1] == '/' and after <= src.len and
       span_eq_ci(src, lt + 2, name.len, name) and
       (after == src.len or src[after] in Whitespace or src[after] in {'>', '/'}):
      return lt
    i = lt + 1

proc tokenize*(src: string): Document =
  ## One pass over the rendered buffer. Allocates two sequences and no
  ## page text.
  ##
  ## Spans are int32, and with the checks off nothing else would notice a
  ## page that does not fit in one.
  doAssert src.len < int32.high.int, "page too large to post-process"
  var
    tokens = newSeqOfCap[Token](src.len div 24)
    attrs = newSeqOfCap[Attr](src.len div 48)
    i = 0
    stack: seq[int32] = @[]

  template parent_now(): int32 =
    (if stack.len == 0: -1'i32 else: stack[^1])

  while i < src.len:
    let lt = src.find('<', i)
    if lt < 0:
      tokens.add Token(kind: tkText, start: i.int32,
        len: (src.len - i).int32, parent: parent_now(), attrs_at: -1)
      break
    if lt > i:
      tokens.add Token(kind: tkText, start: i.int32,
        len: (lt - i).int32, parent: parent_now(), attrs_at: -1)
    i = lt

    if src.continuesWith("<!--", i):
      let stop = src.find("-->", i)
      let fin = if stop < 0: src.len else: stop + 3
      tokens.add Token(kind: tkComment, start: i.int32,
        len: (fin - i).int32, parent: parent_now(), attrs_at: -1)
      i = fin
      continue

    if i + 1 < src.len and src[i + 1] in {'!', '?'}:
      let gt = src.find('>', i)
      let fin = if gt < 0: src.len else: gt + 1
      tokens.add Token(kind: tkDoctype, start: i.int32,
        len: (fin - i).int32, parent: parent_now(), attrs_at: -1)
      i = fin
      continue

    if i + 1 < src.len and src[i + 1] == '/':
      var j = i + 2
      while j < src.len and src[j] != '>': inc j
      let
        fin = min(j + 1, src.len)
        closing = tag_of(src, i + 2, j - i - 2)
      # Pop to the matching open element rather than popping one blindly,
      # so an unclosed optional end tag cannot desynchronise the stack.
      var depth = stack.len - 1
      while depth >= 0 and tokens[stack[depth]].tag != closing: dec depth
      if depth >= 0: stack.setLen(depth)
      tokens.add Token(kind: tkClose, tag: closing, start: i.int32,
        len: (fin - i).int32, name_len: (j - i - 2).int32,
        parent: parent_now(), attrs_at: -1)
      i = fin
      continue

    if i + 1 >= src.len or src[i + 1] notin {'a'..'z', 'A'..'Z'}:
      # A stray '<' in character data.
      tokens.add Token(kind: tkText, start: i.int32, len: 1,
        parent: parent_now(), attrs_at: -1)
      inc i
      continue

    var j = i + 1
    while j < src.len and src[j] notin Whitespace and src[j] notin {'>', '/'}: inc j
    let
      name_at = i + 1
      name_len = j - i - 1
      tag = tag_of(src, name_at, name_len)
    result.tags_present.incl tag
    var tok = Token(kind: tkOpen, tag: tag, start: i.int32,
      name_len: name_len.int32, parent: parent_now(),
      attrs_at: attrs.len.int32, attrs_len: 0)

    while j < src.len:
      while j < src.len and src[j] in Whitespace: inc j
      if j >= src.len or src[j] in {'>', '/'}: break
      let n_start = j
      while j < src.len and src[j] notin Whitespace and
            src[j] notin {'=', '>', '/'}: inc j
      let kind = attr_of(src, n_start, j - n_start)
      result.attrs_present.incl kind
      var a = Attr(attr: kind, name_start: n_start.int32,
        name_len: (j - n_start).int32, val_start: 0, val_len: -1, quote: '"')
      var k = j
      while k < src.len and src[k] in Whitespace: inc k
      if k < src.len and src[k] == '=':
        inc k
        while k < src.len and src[k] in Whitespace: inc k
        if k < src.len and src[k] in {'\'', '"'}:
          let q = src[k]
          let stop = src.find(q, k + 1)
          if stop < 0:
            j = src.len
            break
          a.quote = q
          a.val_start = (k + 1).int32
          a.val_len = (stop - k - 1).int32
          j = stop + 1
        else:
          let v = k
          while k < src.len and src[k] notin Whitespace and src[k] != '>': inc k
          a.val_start = v.int32
          a.val_len = (k - v).int32
          j = k
      attrs.add a
      inc tok.attrs_len

    if j < src.len and src[j] == '/':
      tok.self_closing = true
      inc j
    if j < src.len and src[j] == '>': inc j
    tok.len = (j - tok.start).int32
    let index = tokens.len.int32
    tokens.add tok
    i = j

    if tag in RawTextTags:
      let
        close = find_raw_close(src, i, tag_name_of[tag])
        stop = if close < 0: src.len else: close
      if stop > i:
        tokens.add Token(kind: tkRaw, start: i.int32,
          len: (stop - i).int32, parent: index, attrs_at: -1)
      i = stop
      continue

    # A void element has no end tag, so it must never become a parent.
    if not tok.self_closing and tag notin VoidTags:
      stack.add index

  result.parts = @[Part(src: src, tokens: move(tokens), attrs: move(attrs),
                        page_len: src.len.int32)]

{.pop.}

# -------------------------------------------------------------- traversal

proc anchor_key(n: Node, where: InsertAt): uint64 {.inline.} =
  (n.part.uint64 shl 33) or (n.index.uint64 shl 1) or ord(where).uint64

proc walk_part(doc: Document, part: int32,
               hung: Table[uint64, seq[int32]], into: var seq[Node]) =
  for index in 0 ..< doc.parts[part].tokens.len:
    let here = Node(part: part, index: index.int32)
    for child in hung.getOrDefault(anchor_key(here, insBefore)):
      walk_part(doc, child, hung, into)
    into.add here
    for child in hung.getOrDefault(anchor_key(here, insAfter)):
      walk_part(doc, child, hung, into)

proc ordered*(doc: Document): seq[Node] =
  ## Every token of the page and of everything inserted into it, in the
  ## order they will be written out. One definition of document order,
  ## which both serializing and selecting read from — two definitions is
  ## how a page comes out in an order nothing matched in.
  if doc.parts.len == 1:
    result = newSeqOfCap[Node](doc.parts[0].tokens.len)
    for index in 0 ..< doc.parts[0].tokens.len:
      result.add Node(part: 0, index: index.int32)
    return

  var hung = initTable[uint64, seq[int32]]()
  for part in 1 ..< doc.parts.len:
    hung.mgetOrPut(anchor_key(doc.parts[part].anchor, doc.parts[part].where),
                   @[]).add part.int32

  result = newSeqOfCap[Node](doc.parts[0].tokens.len + doc.parts.len)
  walk_part(doc, 0, hung, result)

iterator nodes*(doc: Document): Node =
  ## Document order, allocating nothing at all while the page is still
  ## the only part — which is every page until a pass adds to one.
  if doc.parts.len == 1:
    for index in 0 ..< doc.parts[0].tokens.len:
      yield Node(part: 0, index: index.int32)
  else:
    for n in doc.ordered: yield n

# ----------------------------------------------------------------- queries

proc name*(doc: Document, n: Node): string =
  ## The element's name as written, which is what a custom element needs.
  let t = doc.token(n)
  let at = t.start + (if t.kind == tkClose: 2 else: 1)
  doc.parts[n.part].src[at ..< at + t.name_len]

proc attr_name*(doc: Document, part: int32, a: Attr): string =
  doc.parts[part].src[a.name_start ..< a.name_start + a.name_len]

proc attr_value*(doc: Document, part: int32, a: Attr): string =
  ## The value as it will be serialized, so a value a pass wrote
  ## is what comes back. A reader and the output never disagree.
  if a.replaced: doc.replacement(part, a)
  elif a.val_len <= 0: ""
  else: doc.parts[part].src[a.val_start ..< a.val_start + a.val_len]

proc find_attr*(doc: Document, n: Node, kind: AttrKind): int =
  ## Where one of an element's attributes sits in its own part's attrs,
  ## or -1. A dropped one is not found, because it is not going to be
  ## there.
  ##
  ## For a kind that stands for a family — `attrDataPrefix` and the rest
  ## — this finds the first of the family and the caller still has to
  ## look at the name. For an exact kind like `attrSrc` there is nothing
  ## more to ask.
  let t = doc.token(n)
  for ai in t.attrs_at ..< t.attrs_at + t.attrs_len:
    if not doc.parts[n.part].attrs[ai].dropped and
       doc.parts[n.part].attrs[ai].attr == kind: return ai
  -1

proc value_of*(doc: Document, n: Node, kind: AttrKind): string =
  ## The value of one of an element's attributes, empty when it has none.
  ## Where "absent" and "present but empty" differ, ask `find_attr`.
  let at = doc.find_attr(n, kind)
  if at < 0: "" else: doc.attr_value(n.part, doc.parts[n.part].attrs[at])

proc parent_of*(doc: Document, n: Node): Node =
  ## The element above, across a part boundary when there is one. Nothing
  ## above comes back with an index of -1.
  ##
  ## This is what makes an inserted element a real part of the page: a
  ## part's roots stand exactly where the part was hung, so a selector
  ## reaches through the seam to the element the markup was put inside.
  let t = doc.token(n)
  if t.parent >= 0: return Node(part: n.part, index: t.parent)
  if n.part == 0: return Node(part: 0, index: -1)

  let
    anchor = doc.parts[n.part].anchor
    anchored = doc.token(anchor)
  # After an open tag is the start of that element's contents; every
  # other side of every other token is beside it, not inside it.
  if doc.parts[n.part].where == insAfter and anchored.kind == tkOpen and
     not anchored.self_closing and anchored.tag notin VoidTags:
    return anchor
  doc.parent_of(anchor)

proc has_ancestor*(doc: Document, n: Node, tag: TagKind): bool =
  ## Walks parent indices. Integer hops through one contiguous array
  ## until a part boundary, and only correct because void elements never
  ## joined the stack.
  var p = doc.parent_of(n)
  while p.index >= 0:
    if doc.token(p).tag == tag: return true
    p = doc.parent_of(p)
  false

proc find_tag*(doc: Document, tag: TagKind): seq[Node] =
  ## Every open token for `tag`. Returns immediately when the page has
  ## none, which is the common case for most passes.
  if tag notin doc.tags_present: return
  for n in doc.nodes:
    let t = doc.token(n)
    if t.kind == tkOpen and t.tag == tag: result.add n

# ------------------------------------------------------------------ passes

proc insert*(doc: var Document, at: Node, where: InsertAt, markup: string) =
  ## Put markup beside a token. It is parsed here, once, and becomes a
  ## part of the document: a later pass sees it, a selector matches it,
  ## and an attribute in it can be dropped or rewritten like any other.
  ##
  ## The markup is tokenized on its own, so it cannot change the
  ## structure of anything around it — an unbalanced fragment is
  ## contained rather than corrupting. It is emitted exactly as given,
  ## so whatever builds it owns the escaping.
  ##
  ## Two insertions at the same place come out in the order they were
  ## added, and an insertion stands whether or not the token it is
  ## anchored to was dropped: it marks a position, not an owner.
  if markup.len == 0: return
  var parsed = tokenize(markup)
  doc.tags_present = doc.tags_present + parsed.tags_present
  doc.attrs_present = doc.attrs_present + parsed.attrs_present
  var part = move(parsed.parts[0])
  part.anchor = at
  part.where = where
  doc.parts.add move(part)

proc insert_before*(doc: var Document, at: Node, markup: string) =
  doc.insert(at, insBefore, markup)

proc insert_after*(doc: var Document, at: Node, markup: string) =
  ## Note that an element's end tag is a token of its own, so "after the
  ## element" is after its `tkClose`, while after its `tkOpen` is the
  ## start of its contents — and what is put there is *inside* it, as
  ## `parent_of` will tell anything that asks.
  doc.insert(at, insAfter, markup)

proc set_value(part: var Part, ai: int, value: sink string) =
  ## Give an attribute a new value, and log it the first time.
  if part.attrs[ai].replaced:
    part.replacements[part.attrs[ai].replacement - 1] = value
  else:
    part.replacements.add value
    part.attrs[ai].replacement = part.replacements.len.int32
    part.edited_attrs.add ai.int32

proc is_quoted(part: Part, a: Attr): bool =
  ## Whether the value was written in quotes, which its span leaves out.
  a.val_len >= 0 and part.src[a.val_start - 1] == a.quote

proc decoded*(value: string): string =
  ## An attribute value as text: `a&amp;b` is `a&b`. A reference needs its
  ## semicolon, so the `&copy=1` of a query string is left alone.
  if '&' notin value: return value
  var i = 0
  while i < value.len:
    if value[i] == '&':
      let stop = value.find(';', i + 1)
      if stop > i + 1 and stop - i <= 32:
        let text = entity_to_utf8(value[i + 1 ..< stop])
        if text.len > 0:
          result.add text
          i = stop + 1
          continue
    result.add value[i]
    inc i

proc encoded(value: string, quote: char): string =
  ## Text as an attribute value between these quotes.
  for c in value:
    if c == '&': result.add "&amp;"
    elif c == quote: result.add(if c == '"': "&quot;" else: "&#39;")
    else: result.add c

proc find_attr*(doc: Document, n: Node, name: string): int =
  ## By name, whatever kind it resolves to, or -1.
  let t = doc.token(n)
  for ai in t.attrs_at ..< t.attrs_at + t.attrs_len:
    let a = doc.parts[n.part].attrs[ai]
    if not a.dropped and a.name_len == name.len and
       cmp_ignore_case(doc.attr_name(n.part, a), name) == 0: return ai
  -1

proc require_element(doc: Document, n: Node) =
  if doc.token(n).kind != tkOpen:
    raise newException(ValueError, "only an element has attributes")

proc attribute*(doc: Document, n: Node, name: string): Option[string] =
  ## An attribute as text, or none when the element does not have it.
  doc.require_element(n)
  let ai = doc.find_attr(n, name)
  if ai >= 0: result = some(doc.attr_value(n.part, doc.parts[n.part].attrs[ai]).decoded)

proc source_end(part: Part, a: Attr): int32 =
  ## Where an attribute the page wrote ends, closing quote included.
  if a.val_len < 0: a.name_start + a.name_len
  else: a.val_start + a.val_len + part.is_quoted(a).int32

proc place_for_new(part: Part, t: Token): int32 =
  ## Where an added attribute is written: behind the last one the page
  ## wrote, or right behind the tag's name. The latter also when that last
  ## one reads `a=` with nothing after it, which would take the new
  ## attribute for its value.
  result = t.start + 1 + t.name_len
  for ai in countdown(t.attrs_at + t.attrs_len - 1, t.attrs_at):
    let a = part.attrs[ai]
    if a.name_start >= part.page_len: continue      # added, like this one
    if a.val_len != 0 or part.is_quoted(a): result = part.source_end(a)
    break

proc add_attr(part: var Part, token: int32, kind: AttrKind,
              name: string, value: sink string) =
  ## An element's attributes are one run in `attrs`, so a run that is not
  ## the last is copied to the end to grow. That leaves everything that
  ## reads attributes as it was. The old copies are blanked, and the edit
  ## log is told about the new ones.
  let
    t = part.tokens[token]
    place = part.place_for_new(t)
    name_at = part.src.len.int32
  part.src.add name
  if t.attrs_at + t.attrs_len != part.attrs.len:
    part.tokens[token].attrs_at = part.attrs.len.int32
    for ai in t.attrs_at ..< t.attrs_at + t.attrs_len:
      let a = part.attrs[ai]
      if a.dropped or a.replaced: part.edited_attrs.add part.attrs.len.int32
      part.attrs.add a
      part.attrs[ai] = Attr(attr: attrUnknown)
  part.attrs.add Attr(attr: kind, name_start: name_at,
    name_len: name.len.int32, val_start: place, val_len: -1, quote: '"')
  inc part.tokens[token].attrs_len
  part.set_value(part.attrs.high, value)

proc set_attribute*(doc: var Document, n: Node, name, value: string) =
  ## Give an element an attribute, adding it when it is not there. `value`
  ## is text and is escaped here. Setting what is already so changes
  ## nothing.
  doc.require_element(n)
  if name.len == 0 or name.contains(Whitespace + {'"', '\'', '>', '/', '=', '\0'}):
    raise newException(ValueError, "not an attribute name: \"" & name & "\"")
  let ai = doc.find_attr(n, name)
  if ai >= 0:
    let a = doc.parts[n.part].attrs[ai]
    if doc.attr_value(n.part, a).decoded != value:
      doc.parts[n.part].set_value(ai, value.encoded(a.quote))
  else:
    let kind = attr_of(name, 0, name.len)
    doc.parts[n.part].add_attr(n.index, kind, name, value.encoded('"'))
    doc.attrs_present.incl kind

proc remove_attribute*(doc: var Document, n: Node, name: string) =
  ## Take an attribute off one element. All of them, should it be written
  ## twice: the second would otherwise come into force.
  doc.require_element(n)
  while true:
    let ai = doc.find_attr(n, name)
    if ai < 0: break
    doc.parts[n.part].attrs[ai].dropped = true
    doc.parts[n.part].edited_attrs.add ai.int32

proc insert_after_element*(doc: var Document, n: Node, markup: string) =
  ## Put markup beside a whole element, behind its end tag. One whose end
  ## tag is left out ends where something outside it begins.
  doc.require_element(n)
  let t = doc.token(n)
  if t.self_closing or t.tag in VoidTags:
    doc.insert(n, insAfter, markup)
    return
  template tokens: untyped = doc.parts[n.part].tokens
  for k in n.index + 1 ..< tokens.len.int32:
    if tokens[k].parent >= n.index: continue
    let closes = tokens[k].kind == tkClose and tokens[k].tag == t.tag
    doc.insert(Node(part: n.part, index: k),
               if closes: insAfter else: insBefore, markup)
    return
  doc.insert(Node(part: n.part, index: tokens.high.int32), insAfter, markup)

proc drop_token*(doc: var Document, n: Node) =
  ## Leave one token out of the page. That token alone: an open tag goes
  ## and its contents stay.
  if doc.token(n).dropped: return
  doc.parts[n.part].tokens[n.index].dropped = true
  doc.parts[n.part].dropped_tokens.add n.index

proc drop_attributes*(doc: var Document, which: set[AttrKind]) =
  ## Mark attributes for removal. One bit test each, no bytes examined.
  ## Everything in the document, the inserted parts included: a pass says
  ## what it is about, not where it will look.
  if which * doc.attrs_present == {}: return
  for part in doc.parts.mitems:
    for ai in 0 ..< part.attrs.len:
      if part.attrs[ai].attr in which and not part.attrs[ai].dropped:
        part.attrs[ai].dropped = true
        part.edited_attrs.add ai.int32

proc rewrite_url_list(doc: Document, part: int32, value: string,
                      hashes: Table[string, string]): string

iterator url_candidates*(value: string): tuple[url, descriptor: string] =
  ## A srcset is `url descriptor, url descriptor, ...`, and the whole
  ## value is never a URL — which is how a naive hasher silently does
  ## nothing to every srcset on a page. The descriptor comes back with
  ## the whitespace that introduced it, so a candidate is `url &
  ## descriptor` again.
  ##
  ## Public because a pass that *writes* a srcset has to agree with the
  ## one that rewrites it about what the syntax is.
  for candidate in value.split(','):
    let trimmed = candidate.strip
    if trimmed.len == 0: continue
    let cut = trimmed.find(Whitespace)
    if cut < 0: yield (trimmed, "")
    else: yield (trimmed[0 ..< cut], trimmed[cut .. ^1])

proc rewrite_url_list(doc: Document, part: int32, value: string,
                      hashes: Table[string, string]): string =
  var parts: seq[string] = @[]
  for (url, descriptor) in url_candidates(value):
    parts.add hashes.getOrDefault(url, url) & descriptor
  parts.join(", ")

proc lists_known_url(src: string, start, stop: int,
                     hashes: Table[string, string], key: var string): bool =
  ## Whether any candidate of a srcset is in the table, read where it
  ## sits. Most are not, and those need no splitting and no rebuilding.
  const separators = Whitespace + {','}
  var i = start
  while i < stop:
    while i < stop and src[i] in separators: inc i
    let url_at = i
    while i < stop and src[i] notin separators: inc i
    if i > url_at:
      key.setLen(0)
      key.add_span(src, url_at, i - url_at)
      if key in hashes: return true
    while i < stop and src[i] != ',': inc i       # the descriptor
  false

proc rewrite_urls*(doc: var Document, hashes: Table[string, string]) =
  ## Replace URLs with their content-hashed names. The table is produced
  ## by whatever copies the assets; this pass is a lookup, not a hasher,
  ## because the hash of a file belongs to the step that wrote it.
  ##
  ## Inserted parts are rewritten too, which is the point of their being
  ## parts: a pass that added a `srcset` a moment ago does not have to
  ## know what this one is going to do about it.
  if UrlAttrs * doc.attrs_present == {}: return
  var key = newStringOfCap(256)     # one buffer for every lookup
  for index in 0 ..< doc.parts.len:
    let part = index.int32
    for ai in 0 ..< doc.parts[index].attrs.len:
      if doc.parts[index].attrs[ai].attr notin UrlAttrs: continue
      let a = doc.parts[index].attrs[ai]
      if a.dropped or (not a.replaced and a.val_len <= 0): continue

      if a.attr in UrlListAttrs:
        if not a.replaced and not lists_known_url(doc.parts[index].src,
            a.val_start, a.val_start + a.val_len, hashes, key): continue
        let
          value = doc.attr_value(part, a)
          rewritten = doc.rewrite_url_list(part, value, hashes)
        if rewritten != value: doc.parts[index].set_value(ai, rewritten)
        continue

      if a.replaced: key = doc.replacement(part, a)
      else:
        key.setLen(0)
        key.add_span(doc.parts[index].src, a.val_start, a.val_len)
      let hashed = hashes.getOrDefault(key)
      if hashed.len > 0: doc.parts[index].set_value(ai, hashed)

# --------------------------------------------------------------- serialize

type
  EditKind = enum
    ## In the order edits at one offset are written: what hangs after a
    ## token comes before what hangs in front of the next one.
    ## A value put on a bare attribute goes before one added behind it,
    ## and a removal comes last since it moves past the offset.
    editInsertAfter, editInsertBefore, editValue, editAttribute, editRemove

  Edit = object
    ## A range of a part's source and what becomes of it.
    start, stop: int32
    kind: EditKind
    index: int32      ## the part to insert, or the attr it is about

proc attr_edit(part: Part, ai: int32): Edit =
  let
    a = part.attrs[ai]
    name_stop = a.name_start + a.name_len
  if a.dropped:
    # The whitespace in front goes too, or every drop leaves a gap.
    result = Edit(start: a.name_start, stop: name_stop, kind: editRemove)
    while part.src[result.start - 1] in Whitespace: dec result.start
    result.stop = part.source_end(a)
  elif a.name_start >= part.page_len:
    result = Edit(start: a.val_start, stop: a.val_start, kind: editAttribute,
                  index: ai)
  elif a.val_len < 0:
    result = Edit(start: name_stop, stop: name_stop, kind: editValue, index: ai)
  else:
    result = Edit(start: a.val_start, stop: a.val_start + a.val_len,
                  kind: editValue, index: ai)

proc edits_of(doc: Document, index: int32, hung: seq[int32]): seq[Edit] =
  ## Everything that happens to one part, in source order.
  let part {.cursor.} = doc.parts[index]
  for child in hung:
    let
      t = part.tokens[doc.parts[child].anchor.index]
      before = doc.parts[child].where == insBefore
      at = if before: t.start else: t.start + t.len
    result.add Edit(start: at, stop: at, index: child,
                    kind: if before: editInsertBefore else: editInsertAfter)
  for ti in part.dropped_tokens:
    let t = part.tokens[ti]
    result.add Edit(start: t.start, stop: t.start + t.len, kind: editRemove)
  for ai in part.edited_attrs:
    let a = part.attrs[ai]
    if a.attr == attrUnknown: continue        # moved: the copy is logged too
    if a.dropped and a.name_start >= part.page_len: continue  # came and went
    result.add part.attr_edit(ai)

  # Stable, so insertions at one place keep the order they were made in.
  proc by_place(x, y: Edit): int =
    result = cmp(x.start, y.start)
    if result == 0: result = cmp(x.kind, y.kind)
  if not result.isSorted(by_place): result.sort(by_place)

proc splice_part(doc: Document, index: int32, hung: seq[seq[int32]],
                 out_buf: var string) =
  ## One part: its source copied in runs, with each edit made on the way.
  let part {.cursor.} = doc.parts[index]
  var at = 0'i32
  for edit in doc.edits_of(index, hung[index]):
    # An attribute of a tag that was dropped has already gone with it.
    if edit.start < at: continue
    out_buf.add_span(part.src, at, edit.start - at)
    at = edit.stop
    case edit.kind
    of editInsertBefore, editInsertAfter:
      doc.splice_part(edit.index, hung, out_buf)
    of editRemove: discard
    of editAttribute:
      let a = part.attrs[edit.index]
      out_buf.add ' '
      out_buf.add_span(part.src, a.name_start, a.name_len)
      out_buf.add "=\""
      out_buf.add doc.replacement(index, a)
      out_buf.add '"'
    of editValue:
      let
        a = part.attrs[edit.index]
        bare = not part.is_quoted(a)
      if a.val_len < 0: out_buf.add '='
      if bare: out_buf.add a.quote
      out_buf.add doc.replacement(index, a)
      if bare: out_buf.add a.quote
  out_buf.add_span(part.src, at, part.page_len - at)

proc splice(doc: Document): string =
  ## The page with its edits made and every other byte as it was.
  var
    hung = newSeq[seq[int32]](doc.parts.len)
    size = 0
  for index, part in doc.parts:
    if index > 0: hung[part.anchor.part].add index.int32
    size += part.src.len
    for value in part.replacements: size += value.len
  result = newStringOfCap(size)
  doc.splice_part(0, hung, result)

proc emit_tag(doc: Document, n: Node, out_buf: var string) =
  let t = doc.token(n)
  out_buf.add_span(doc.parts[n.part].src, t.start, 1 + t.name_len)
  for ai in t.attrs_at ..< t.attrs_at + t.attrs_len:
    let a = doc.parts[n.part].attrs[ai]
    if a.dropped: continue
    out_buf.add ' '
    out_buf.add_span(doc.parts[n.part].src, a.name_start, a.name_len)
    if a.val_len >= 0 or a.replaced:
      out_buf.add '='
      out_buf.add a.quote
      if a.replaced: out_buf.add doc.replacement(n.part, a)
      else: out_buf.add_span(doc.parts[n.part].src, a.val_start, a.val_len)
      out_buf.add a.quote
  if t.self_closing: out_buf.add '/'
  out_buf.add '>'

proc serialize*(doc: Document, minify: bool = false): string =
  ## The source with the logged edits made: no token is visited, and a
  ## byte no pass asked to change is the byte that went in.
  ##
  ## `minify` is the exception. It has something to say about every text
  ## token, so it walks the document in the order `ordered` gives and
  ## writes each tag afresh. It saves little once the response is
  ## compressed, so it is off by default.
  if not minify: return doc.splice
  let order = doc.ordered
  result = newStringOfCap(doc.parts[0].src.len)
  var in_preserve = 0

  proc neighbour_is_inline(at: int, forward: bool): bool =
    ## Across parts, not merely within one: what stands beside an
    ## inserted element is whatever the page has there.
    var k = if forward: at + 1 else: at - 1
    while k >= 0 and k < order.len:
      let t = doc.token(order[k])
      case t.kind
      of tkComment:
        if forward: inc k else: dec k
      of tkOpen, tkClose: return t.tag in InlineTags
      else: return true
    false

  for at, n in order:
    let t = doc.token(n)
    if t.dropped: continue
    case t.kind
    of tkOpen:
      if t.tag in PreserveTags: inc in_preserve
      doc.emit_tag(n, result)
    of tkClose:
      if t.tag in PreserveTags and in_preserve > 0: dec in_preserve
      result.add_span(doc.parts[n.part].src, t.start, t.len)
    of tkComment:
      discard
    of tkDoctype, tkRaw:
      result.add_span(doc.parts[n.part].src, t.start, t.len)
    of tkText:
      if in_preserve > 0:
        result.add_span(doc.parts[n.part].src, t.start, t.len)
        continue
      let src = doc.parts[n.part].src
      var all_ws = true
      for k in t.start ..< t.start + t.len:
        if src[k] notin Whitespace:
          all_ws = false
          break
      if all_ws:
        # Load-bearing only where it separates two inline boxes.
        if neighbour_is_inline(at, false) and neighbour_is_inline(at, true):
          result.add ' '
        continue
      var prev_ws = false
      for k in t.start ..< t.start + t.len:
        let c = src[k]
        if c in Whitespace:
          if not prev_ws: result.add ' '
          prev_ws = true
        else:
          result.add c
          prev_ws = false

when isMainModule:
  import std/[sequtils, unittest]

  suite "tokenize":
    test "an untouched page round-trips byte for byte":
      let src = "<!doctype html>\n<html lang=\"en\"><head><meta charset=\"utf-8\">" &
                "<title>T</title></head>\n<body><p>Hi &amp; bye</p></body></html>\n"
      check tokenize(src).serialize == src

    test "a custom element keeps its own name":
      let src = "<acc-hero data-accelerate-field=\"x\" class=\"k\">hi</acc-hero>"
      var doc = tokenize(src)
      check doc.page.tokens[0].tag == tagCustom
      check doc.name(node(0)) == "acc-hero"
      doc.drop_attributes(AccelerateAttrs)
      check doc.serialize == "<acc-hero class=\"k\">hi</acc-hero>"

    test "uppercase tags resolve but keep their original spelling":
      let doc = tokenize("<DIV><IMG src=\"/a.png\"></DIV>")
      check doc.page.tokens[0].tag == tagDiv
      check doc.page.tokens[1].tag == tagImg
      check doc.serialize == "<DIV><IMG src=\"/a.png\"></DIV>"

    test "void elements do not become parents":
      let doc = tokenize("<p><br><span>after</span></p>")
      check doc.page.tokens[2].tag == tagSpan
      check doc.token(doc.parent_of(node(2))).tag == tagP

    test "an unclosed optional end tag does not desynchronise the stack":
      let doc = tokenize("<ul><li>a<li>b</ul><p>after</p>")
      var p_index = -1
      for i, t in doc.page.tokens:
        if t.kind == tkOpen and t.tag == tagP: p_index = i
      check p_index >= 0
      check doc.page.tokens[p_index].parent == -1

    test "an uppercase end tag still closes a raw text element":
      # A name resolves without regard to case everywhere else, so a
      # lowercase-only search for the close was the one place that did
      # not: it found nothing and the rest of the page became script.
      let src = "<SCRIPT>x = 1;</SCRIPT><p>after</p>"
      let doc = tokenize(src)
      check doc.page.tokens[1].kind == tkRaw
      check doc.page.tokens[2].kind == tkClose
      check doc.page.tokens[2].tag == tagScript
      check doc.find_tag(tagP).len == 1
      check doc.serialize == src

    test "a longer name that merely starts the same is not the end tag":
      let src = "<script>var s = \"</scriptish>\";</script><p>after</p>"
      let doc = tokenize(src)
      check doc.page.tokens[1].kind == tkRaw
      check doc.find_tag(tagP).len == 1
      check doc.serialize == src

    test "a raw text element nobody closed ends at the end of the page":
      let doc = tokenize("<p>a</p><style>.k { color: red }")
      check doc.page.tokens[^1].kind == tkRaw
      check doc.serialize == "<p>a</p><style>.k { color: red }"

    test "script content is not markup":
      let src = "<script>if (1 < 2) { x('<b>'); }</script>"
      let doc = tokenize(src)
      check doc.page.tokens[1].kind == tkRaw
      check doc.serialize == src

  suite "only what a pass touched changes":
    setup:
      let hashes = {"/a.jpg": "/a.9f.jpg", "/b.jpg": "/b.7c.jpg"}.toTable

    test "odd but legal formatting round-trips byte for byte":
      let src = "<meta charset=\"UTF-8\" />\n<svg\n   class='x'\n\tfill = none >" &
                "<input disabled value=a  ></svg ><p title=\"a\"b>x < y</p>"
      check tokenize(src).serialize == src

    test "an edit leaves the rest of its own tag alone":
      var doc = tokenize("<img\n  alt=''\n  src=\"/a.jpg\"\n  data-accelerate=\"x\"\n/>")
      doc.rewrite_urls(hashes)
      doc.drop_attributes(AccelerateAttrs)
      check doc.serialize == "<img\n  alt=''\n  src=\"/a.9f.jpg\"\n/>"

    test "dropping takes the attribute however it was written":
      var doc = tokenize("<p data-accelerate data-accelerate-field=x " &
                         "data-accelerate-item='y' id=z>a</p>")
      doc.drop_attributes(AccelerateAttrs)
      check doc.serialize == "<p id=z>a</p>"

    test "a new value gains quotes where there were none":
      var doc = tokenize("<img src=/a.jpg alt=x><img src='/b.jpg'>")
      doc.rewrite_urls(hashes)
      check doc.serialize == "<img src=\"/a.9f.jpg\" alt=x><img src='/b.7c.jpg'>"

    test "a srcset with nothing known in it keeps its spacing":
      let src = "<img srcset=\"/x.jpg 1x,\n  /y.jpg 2x\">"
      var doc = tokenize(src)
      doc.rewrite_urls(hashes)
      check doc.serialize == src

    test "rewritten, then dropped, is dropped":
      var doc = tokenize("<img src=\"/a.jpg\" alt=\"\">")
      doc.rewrite_urls(hashes)
      doc.drop_attributes({attrSrc})
      check doc.serialize == "<img alt=\"\">"

    test "a dropped token takes its edited attributes with it":
      var doc = tokenize("<p><img src=\"/a.jpg\">x</p>")
      doc.rewrite_urls(hashes)
      doc.insert_before(node(1), "<i>1</i>")
      doc.insert_after(node(1), "<i>2</i>")
      doc.drop_token(node(1))
      check doc.serialize == "<p><i>1</i><i>2</i>x</p>"

    test "edits made out of order land in order":
      var doc = tokenize("<img src=\"/a.jpg\"><img src=\"/b.jpg\">")
      doc.insert_before(node(1), "<hr>")
      doc.insert_after(node(0), "<br>")
      doc.rewrite_urls(hashes)
      check doc.serialize ==
        "<img src=\"/a.9f.jpg\"><br><hr><img src=\"/b.7c.jpg\">"

  suite "setting attributes":
    proc with(src: string, edit: proc (doc: var Document)): string =
      var doc = tokenize(src)
      edit(doc)
      result = doc.serialize
      # Minifying writes tags its own way, so compare them as it would.
      check tokenize(result).serialize(minify = true) == doc.serialize(minify = true)

    test "one that is not there is added, behind the others":
      check with("<img src='/a.jpg'\n  alt />", proc (d: var Document) =
        d.set_attribute(node(0), "loading", "lazy")
        d.set_attribute(node(0), "width", "10")) ==
          "<img src='/a.jpg'\n  alt loading=\"lazy\" width=\"10\" />"

    test "an element with none gets its first":
      check with("<p>a</p><br>", proc (d: var Document) =
        d.set_attribute(node(0), "class", "k")
        d.set_attribute(node(3), "id", "x")) == "<p class=\"k\">a</p><br id=\"x\">"

    test "one that is there is changed where it stands":
      check with("<img alt src=/a.jpg class='k'>", proc (d: var Document) =
        d.set_attribute(node(0), "class", "it's")
        d.set_attribute(node(0), "src", "/b.jpg")
        d.set_attribute(node(0), "alt", "x")) ==
          "<img alt=\"x\" src=\"/b.jpg\" class='it&#39;s'>"

    test "a bare attribute given a value after another was added":
      check with("<img alt>", proc (d: var Document) =
        d.set_attribute(node(0), "loading", "lazy")
        d.set_attribute(node(0), "alt", "x")) == "<img alt=\"x\" loading=\"lazy\">"

    test "an attribute with nothing after its = does not swallow the new one":
      var doc = tokenize("<p a=>x</p>")
      doc.set_attribute(node(0), "id", "k")
      let again = tokenize(doc.serialize)
      check again.attribute(node(0), "id") == some("k")
      check again.attribute(node(0), "a") == some("")

    test "added, changed and removed again leaves no trace":
      let src = "<img src=\"/a.jpg\"><p id=x>y</p>"
      check with(src, proc (d: var Document) =
        d.set_attribute(node(0), "loading", "lazy")
        d.set_attribute(node(0), "loading", "eager")
        d.remove_attribute(node(0), "loading")) == src

    test "removing the first and adding to an element with one attribute":
      check with("<p id=\"x\">y</p><b id=z>", proc (d: var Document) =
        d.remove_attribute(node(0), "ID")
        d.set_attribute(node(0), "class", "k")) == "<p class=\"k\">y</p><b id=z>"

    test "setting what is already so changes nothing":
      let src = "<a href='/?a=1&amp;b=2&copy=3' hidden>x</a>"
      check with(src, proc (d: var Document) =
        check d.attribute(node(0), "href") == some("/?a=1&b=2&copy=3")
        d.set_attribute(node(0), "href", "/?a=1&b=2&copy=3")
        d.set_attribute(node(0), "hidden", "")) == src

    test "an edit made before the element's attributes moved still holds":
      check with("<img src=\"/a.jpg\" id=\"i\"><p id=x>y</p>", proc (d: var Document) =
        d.set_attribute(node(0), "src", "/b.jpg")
        d.drop_attributes({attrId})
        d.set_attribute(node(0), "loading", "lazy")
        d.set_attribute(node(0), "src", "/c.jpg")) ==
          "<img src=\"/c.jpg\" loading=\"lazy\"><p>y</p>"

    test "an added attribute is an attribute to every later pass":
      var doc = tokenize("<img><p id=x>y</p>")
      doc.set_attribute(node(0), "src", "/a.jpg")
      doc.set_attribute(node(0), "data-accelerate-field", "f")
      doc.rewrite_urls({"/a.jpg": "/a.9f.jpg"}.toTable)
      doc.drop_attributes(AccelerateAttrs)
      check doc.serialize == "<img src=\"/a.9f.jpg\"><p id=x>y</p>"

    test "in an inserted part as in the page":
      var doc = tokenize("<div></div>")
      doc.insert_after(node(0), "<img><img>")
      doc.set_attribute(doc.find_tag(tagImg)[1], "alt", "å")
      check doc.serialize == "<div><img><img alt=\"å\"></div>"

    test "a name that is not one, and a node that is not an element":
      var doc = tokenize("<p>a</p>")
      for name in ["", "a b", "a=", "a>", "a\"", "/"]:
        expect ValueError: doc.set_attribute(node(0), name, "x")
      expect ValueError: doc.set_attribute(node(1), "id", "x")

  suite "beside a whole element":
    test "after its own end tag, past what it contains":
      for (src, expected) in {
        "<div><div>a</div></div><p>": "<div><div>a</div></div>|<p>",
        "<img src=x>b": "<img src=x>|b",
        "<ul><li>a<li>b</ul>": "<ul><li>a<li>b</ul>|",
        "<script>a</script>b": "<script>a</script>|b",
        "<p>never closed": "<p>never closed|"}:
        var doc = tokenize(src)
        doc.insert_after_element(node(0), "|")
        check doc.serialize == expected
      var doc = tokenize("<ul><li>a<b>c</b></ul>")
      doc.insert_after_element(node(1), "<li>z")
      check doc.serialize == "<ul><li>a<b>c</b><li>z</ul>"

  suite "malformed pages":
    const nasty = "<!doctype html><!-- c --><?x y?><DIV a=1 b='2' c=\"3\" d " &
      "e = f data-accelerate-slot=\"s\"/><p =x \"q\" / ><img src=\"/a.jpg\" " &
      "srcset=\"/a.jpg 1x,, /b.jpg 2x\"><br/></nope></ p><a b=\"1\"c='2'>" &
      "\xC3\xA5 < 3 <<b></b</a><script>\"</scr\" </scriptish></SCRIPT >" &
      "<style>.k{}</style><x-y hidden>&</x-y></div><!-- open"
    let hashes = {"/a.jpg": "/a.9f.jpg"}.toTable

    proc problem(src: string): string =
      ## What is wrong with how a page was parsed, or nothing. The tokens
      ## have to cover the source exactly, in order, with every attribute
      ## inside its own tag and every parent before its child.
      var doc = tokenize(src)
      var at = 0
      for i, t in doc.page.tokens:
        if t.start != at or t.len <= 0: return "gap at " & $at
        at += t.len
        if t.parent >= i or t.parent < -1: return "parent of token " & $i
        if t.kind != tkOpen: continue
        for ai in t.attrs_at ..< t.attrs_at + t.attrs_len:
          let a = doc.page.attrs[ai]
          if a.name_start < t.start or a.name_start + a.name_len > at or
             (a.val_len >= 0 and (a.val_start <= t.start or
                                  a.val_start + a.val_len > at)):
            return "attribute " & $ai
      if at != src.len: return "stopped at " & $at
      if doc.serialize != src: return "does not round-trip"
      # And nothing a pass does to it may go out of bounds either.
      doc.rewrite_urls(hashes)
      doc.drop_attributes({AttrKind.low .. AttrKind.high} - {attrSrc})
      discard doc.serialize
      for i, t in doc.page.tokens:
        if t.kind != tkOpen: continue
        doc.set_attribute(node(i), "loading", "lazy")
        doc.set_attribute(node(i), "title", "a\"b")
        doc.insert_after_element(node(i), "<i></i>")
        if doc.attribute(node(i), "title") != some("a\"b"): return "lost a value"
      # What was set is what a fresh reading of the page finds. A tag the
      # page never finished has nowhere to put it.
      let written = doc.serialize
      if src.ends_with('>') and "title=\"a&quot;b\"" notin written and
         doc.page.tokens.any_it(it.kind == tkOpen): return "not written"
      discard doc.serialize(minify = true)

    test "cut off at every byte":
      for stop in 0 .. nasty.len:
        let src = nasty[0 ..< stop]
        let found = problem(src)
        checkpoint src
        check found == ""

    test "starting at every byte":
      for start in 0 .. nasty.len:
        let src = nasty[start .. ^1]
        let found = problem(src)
        checkpoint src
        check found == ""

    test "with any byte turned into one that means something":
      for at in 0 ..< nasty.len:
        for c in "<>/=\"'!-? \0\xFF":
          var src = nasty
          src[at] = c
          let found = problem(src)
          if found != "":
            checkpoint src
            check found == ""

  suite "queries":
    test "ancestors are found through the parent chain":
      let doc = tokenize("<picture><source srcset=\"/a.webp\"><img src=\"/a.jpg\"></picture>")
      let img = doc.find_tag(tagImg)
      check img.len == 1
      check doc.has_ancestor(img[0], tagPicture)
      check not doc.has_ancestor(img[0], tagFigure)

    test "a bare image has no picture above it":
      let doc = tokenize("<div><img src=\"/a.jpg\"></div>")
      check not doc.has_ancestor(node(1), tagPicture)

    test "find_tag returns every match":
      let doc = tokenize("<picture>a</picture><p>x</p><picture>b</picture>")
      check doc.find_tag(tagPicture).len == 2

    test "find_tag skips a page that has none":
      let doc = tokenize("<p>x</p>")
      check tagPicture notin doc.tags_present
      check doc.find_tag(tagPicture).len == 0

  suite "passes":
    setup:
      var hashes = initTable[string, string]()
      hashes["/img/a.jpg"] = "/img/a.9f3a1c.jpg"
      hashes["/img/a2.jpg"] = "/img/a2.7c2b11.jpg"
      hashes["/css/site.css"] = "/css/site.4d8e02.css"

    test "editor attributes are dropped, others are left alone":
      var doc = tokenize("<div data-accelerate-field=\"t\" data-turbo=\"1\" " &
                         "aria-label=\"l\" class=\"k\">hi</div>")
      doc.drop_attributes(AccelerateAttrs)
      check doc.serialize ==
        "<div data-turbo=\"1\" aria-label=\"l\" class=\"k\">hi</div>"

    test "an editor attribute added later is still dropped":
      var doc = tokenize("<div data-accelerate-future=\"x\" class=\"k\">hi</div>")
      check doc.page.attrs[0].attr == attrAccelerateOther
      doc.drop_attributes(AccelerateAttrs)
      check doc.serialize == "<div class=\"k\">hi</div>"

    test "a plain src is rewritten":
      var doc = tokenize("<img src=\"/img/a.jpg\">")
      doc.rewrite_urls(hashes)
      check doc.serialize == "<img src=\"/img/a.9f3a1c.jpg\">"

    test "a srcset candidate list is rewritten, descriptors kept":
      var doc = tokenize("<img srcset=\"/img/a.jpg 1x, /img/a2.jpg 2x\">")
      doc.rewrite_urls(hashes)
      check doc.serialize ==
        "<img srcset=\"/img/a.9f3a1c.jpg 1x, /img/a2.7c2b11.jpg 2x\">"

    test "URL attributes beyond src and href are covered":
      for markup, expected in {
        "<video poster=\"/img/a.jpg\"></video>":
          "<video poster=\"/img/a.9f3a1c.jpg\"></video>",
        "<form action=\"/img/a.jpg\"></form>":
          "<form action=\"/img/a.9f3a1c.jpg\"></form>",
        "<blockquote cite=\"/img/a.jpg\"></blockquote>":
          "<blockquote cite=\"/img/a.9f3a1c.jpg\"></blockquote>",
        "<object data=\"/img/a.jpg\"></object>":
          "<object data=\"/img/a.9f3a1c.jpg\"></object>",
      }.toTable.pairs:
        var doc = tokenize(markup)
        doc.rewrite_urls(hashes)
        check doc.serialize == expected

    test "an unknown URL is left exactly as written":
      var doc = tokenize("<a href=\"/not/hashed\">x</a>")
      doc.rewrite_urls(hashes)
      check doc.serialize == "<a href=\"/not/hashed\">x</a>"

    test "passes compose and the page still round-trips":
      var doc = tokenize("<main data-accelerate-slot=\"blocks\">" &
                         "<img data-accelerate-field=\"hero\" src=\"/img/a.jpg\">" &
                         "</main>")
      doc.drop_attributes(AccelerateAttrs)
      doc.rewrite_urls(hashes)
      check doc.serialize == "<main><img src=\"/img/a.9f3a1c.jpg\"></main>"

  suite "inserting markup":
    test "before and after a token, in the order they were added":
      var doc = tokenize("<p>x</p>")
      doc.insert_before(node(0), "<!--a-->")
      doc.insert_before(node(0), "<!--b-->")
      doc.insert_after(node(2), "<!--c-->")
      check doc.serialize == "<!--a--><!--b--><p>x</p><!--c-->"

    test "an insertion is anchored to a place, not to a token":
      # The element goes; what a pass put in its place stays.
      var doc = tokenize("<p>a</p><p>b</p>")
      doc.insert_before(node(0), "<hr>")
      doc.drop_token(node(0))
      check doc.serialize == "<hr>a</p><p>b</p>"

    test "indices survive any number of insertions":
      var doc = tokenize("<ul><li>a</li><li>b</li></ul>")
      let before = doc.page.tokens.len
      for index in 0 ..< before:
        doc.insert_before(node(index), "<!---->")
      check doc.page.tokens.len == before
      check doc.token(node(1)).tag == tagLi

    test "insertions compose with the other passes":
      var doc = tokenize("<div data-accelerate-slot=\"s\"><img src=\"/img/a.jpg\"></div>")
      var hashes = initTable[string, string]()
      hashes["/img/a.jpg"] = "/img/a.9f3a1c.jpg"
      doc.drop_attributes(AccelerateAttrs)
      doc.rewrite_urls(hashes)
      doc.insert_before(node(1), "<span>ahead</span>")
      check doc.serialize ==
        "<div><span>ahead</span><img src=\"/img/a.9f3a1c.jpg\"></div>"

    test "a page nobody added to is not copied twice":
      let src = "<p>x</p>"
      check tokenize(src).serialize == src

  suite "an inserted part is part of the page":
    test "a later pass reaches into what an earlier one wrote":
      # The whole argument for parsing an insertion rather than holding
      # it as text: the hasher rewrites a srcset another pass just added.
      var doc = tokenize("<picture><img src=\"/img/a.jpg\"></picture>")
      doc.insert_before(node(1), "<source srcset=\"/img/a.avif\">")

      var hashes = initTable[string, string]()
      hashes["/img/a.avif"] = "/img/a.4d8e02.avif"
      hashes["/img/a.jpg"] = "/img/a.9f3a1c.jpg"
      doc.rewrite_urls(hashes)

      check doc.serialize ==
        "<picture><source srcset=\"/img/a.4d8e02.avif\">" &
        "<img src=\"/img/a.9f3a1c.jpg\"></picture>"

    test "an attribute in an inserted part can be dropped":
      var doc = tokenize("<div></div>")
      doc.insert_after(node(0), "<p data-accelerate-field=\"t\" class=\"k\">x</p>")
      doc.drop_attributes(AccelerateAttrs)
      check doc.serialize == "<div><p class=\"k\">x</p></div>"

    test "what a part knows about where it stands":
      var doc = tokenize("<picture><img src=\"/a.jpg\"></picture>")
      doc.insert_before(node(1), "<source srcset=\"/a.avif\">")
      let inserted = doc.find_tag(tagSource)
      check inserted.len == 1
      check inserted[0].part == 1
      # Its parent is the picture in the page, across the seam.
      check doc.has_ancestor(inserted[0], tagPicture)

    test "after an open tag is inside it, after a close tag is beside it":
      var doc = tokenize("<div><p>x</p></div>")
      doc.insert_after(node(0), "<b>in</b>")        # after <div>
      doc.insert_after(node(3), "<i>out</i>")       # after </p>
      let bold = doc.find_tag(tagB)
      let italic = doc.find_tag(tagI)
      check doc.has_ancestor(bold[0], tagDiv)
      check doc.has_ancestor(italic[0], tagDiv)
      check not doc.has_ancestor(italic[0], tagP)
      check doc.serialize == "<div><b>in</b><p>x</p><i>out</i></div>"

    test "a part can have something inserted into it":
      var doc = tokenize("<div></div>")
      doc.insert_after(node(0), "<ul></ul>")
      let list = doc.find_tag(tagUl)
      doc.insert_after(list[0], "<li>one</li>")
      check doc.serialize == "<div><ul><li>one</li></ul></div>"
      check doc.has_ancestor(doc.find_tag(tagLi)[0], tagDiv)

    test "an unbalanced fragment is contained, not contagious":
      var doc = tokenize("<div><p>a</p></div><section>b</section>")
      doc.insert_before(node(1), "</span><em>odd")
      # The section still hangs where it did; nothing above moved.
      let section = doc.find_tag(tagSection)
      check doc.parent_of(section[0]).index == -1

    test "the presence sets grow with what was inserted":
      var doc = tokenize("<p>x</p>")
      check tagSource notin doc.tags_present
      doc.insert_before(node(0), "<source srcset=\"/a.avif\">")
      # Or every bail-out would skip the page before reaching the part.
      check tagSource in doc.tags_present
      check attrSrcset in doc.attrs_present
      check doc.find_tag(tagSource).len == 1

  suite "srcset candidates":
    test "a value splits into urls and their descriptors":
      var found: seq[(string, string)] = @[]
      for candidate in url_candidates("/a.jpg 1x,  /b.jpg 2x , /c.jpg"):
        found.add candidate
      check found == @[("/a.jpg", " 1x"), ("/b.jpg", " 2x"), ("/c.jpg", "")]

    test "an empty value yields nothing":
      var count = 0
      for _ in url_candidates(""): inc count
      check count == 0

  suite "reading a value back":
    test "an override is what the reader sees":
      var doc = tokenize("<img src=\"/img/a.jpg\" alt=\"\">")
      var hashes = initTable[string, string]()
      hashes["/img/a.jpg"] = "/img/a.9f3a1c.jpg"
      check doc.value_of(node(0), attrSrc) == "/img/a.jpg"
      doc.rewrite_urls(hashes)
      check doc.value_of(node(0), attrSrc) == "/img/a.9f3a1c.jpg"

    test "absent and empty are told apart by find_attr":
      let doc = tokenize("<img alt=\"\">")
      check doc.value_of(node(0), attrAlt) == ""
      check doc.value_of(node(0), attrSrc) == ""
      check doc.find_attr(node(0), attrAlt) >= 0
      check doc.find_attr(node(0), attrSrc) == -1

    test "a dropped attribute cannot be read":
      var doc = tokenize("<div data-accelerate-field=\"t\"></div>")
      doc.drop_attributes(AccelerateAttrs)
      check doc.find_attr(node(0), attrAccelerateField) == -1

  suite "serialize with minify":
    test "whitespace between blocks goes, between inline stays":
      let doc = tokenize("<ul>\n  <li>a</li>\n  <li>b</li>\n</ul>")
      check doc.serialize(minify = true) == "<ul><li>a</li><li>b</li></ul>"
      let inline = tokenize("<p><em>a</em>\n  <em>b</em></p>")
      check inline.serialize(minify = true) == "<p><em>a</em> <em>b</em></p>"

    test "pre and script are left exactly alone":
      let src = "<pre>  keep   this\n    exactly  </pre>" &
                "<script>if (1 < 2) { x('  '); }</script>"
      let out_min = tokenize(src).serialize(minify = true)
      check "<pre>  keep   this\n    exactly  </pre>" in out_min
      check "if (1 < 2) { x('  '); }" in out_min

    test "comments go only when minifying":
      let src = "<p>a</p><!-- note --><p>b</p>"
      check tokenize(src).serialize == src
      check tokenize(src).serialize(minify = true) == "<p>a</p><p>b</p>"

    test "the space beside an inserted element is judged across the seam":
      # Token 4 is the whitespace between the two <em>s. What is inserted
      # before it stands between </em> and the space, so the space is
      # still between two inline boxes — and still load-bearing.
      var doc = tokenize("<p><em>a</em>\n  <em>b</em></p>")
      doc.insert_before(node(4), "<b>x</b>")
      check doc.serialize(minify = true) == "<p><em>a</em><b>x</b> <em>b</em></p>"

    test "an inserted block takes the space away, as a written one would":
      var doc = tokenize("<p><em>a</em>\n  <em>b</em></p>")
      doc.insert_after(node(4), "<div>x</div>")
      check doc.serialize(minify = true) == "<p><em>a</em><div>x</div><em>b</em></p>"
