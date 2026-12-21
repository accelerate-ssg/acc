## CSS selectors over the flat token array.
##
## A pass says which elements it is about in the language everyone
## already knows — `picture > img[src]`, `a[href^="http"]`,
## `main .card:not(.card--wide)` — instead of open-coding a walk per
## pass and getting the edge cases wrong once per pass.
##
## The flat array is a better host for this than a tree. Document order
## is array order, so finding every match is one linear scan; an ancestor
## is an integer hop through contiguous memory rather than a pointer
## chase; and a tag or attribute name was resolved to an enum at parse
## time, so most of matching is comparing two bytes.
##
## Matching is right to left, the way browsers do it. The rightmost
## compound of a selector is tested against the element in hand, and only
## when it holds does anything walk leftwards through the ancestors.
## Left to right would mean exploring whole subtrees that were never
## going to match.
##
## A selector is compiled once and run per page. `compile` is where a
## malformed selector is found — it raises, so a typo in configuration is
## an error at load rather than a pass that quietly matches nothing.
##
## What this understands — the whole of it:
##
##   tag   *   #id   .class   [attr]   [attr=v]   [attr~=v]   [attr|=v]
##   [attr^=v]   [attr$=v]   [attr*=v]   :not(...)
##   compounds (`div.card[data-x]`), grouping (`a, b`),
##   descendant (`a b`) and child (`a > b`)
##
## Sibling combinators and the structural pseudo-classes are deliberately
## absent: they need three more fields on a token, and nothing has wanted
## them yet. `html-selectors.md` says what adding them involves.

import std/strutils

import types/html/document
import types/html/tags
import types/html/attrs

type
  SelectorError* = object of ValueError

  MatchOp = enum
    opExists,      ## [attr]
    opEquals,      ## [attr=v]
    opIncludes,    ## [attr~=v]   one of the whitespace-separated words
    opDashMatch,   ## [attr|=v]   v, or v followed by a hyphen
    opPrefix,      ## [attr^=v]
    opSuffix,      ## [attr$=v]
    opSubstring    ## [attr*=v]

  AttrTest = object
    attr: AttrKind
    ## Only consulted for a kind that stands for a family of names, and
    ## held lower case: an attribute name is compared without regard to
    ## case, and `span_eq_ci` folds the page's side alone.
    name: string
    op: MatchOp
    value: string

  Compound = object
    ## One element's worth of conditions: everything between two
    ## combinators. `tagUnknown` means no type selector was written, and
    ## it is free to mean that because `tag_of` never returns it —
    ## a name it does not know comes back as `tagCustom`.
    tag: TagKind
    ## The name the type selector used, when it named something that is
    ## not a standard element. Lower case, for the reason `AttrTest.name`
    ## gives.
    tag_name: string
    tests: seq[AttrTest]
    negations: seq[Compound]

  Combinator = enum
    cmbDescendant, cmbChild

  Complex = object
    ## `steps` left to right; `joins[i]` is what stands between
    ## `steps[i]` and `steps[i+1]`.
    steps: seq[Compound]
    joins: seq[Combinator]
    ## What the page must contain for this to have any chance. Checked
    ## against the document's own sets before a single token is read, so
    ## a selector for an element the page does not have costs one bit
    ## test rather than a scan.
    needs_tags: set[TagKind]
    needs_attrs: set[AttrKind]

  Selector* = object
    source*: string
    complexes: seq[Complex]

const
  ## Attribute kinds that stand for a family of names rather than for one
  ## name. A test carrying one has to compare the name as written too, or
  ## `[data-turbo]` would match every other `data-` attribute on the page.
  NamedByFamily = {attrCustom, attrDataPrefix, attrAriaPrefix,
                   attrAccelerateOther}

  ident_chars = {'a'..'z', 'A'..'Z', '0'..'9', '-', '_'}

  ## For an attribute that is present with no value at all. In the DOM
  ## that is the empty string, so `[disabled=""]` matches `<input
  ## disabled>`, and this is what says so.
  no_chars: array[0, char] = []

# -------------------------------------------------------------------- parse

proc fail(text: string, at: int, why: string) {.noreturn.} =
  raise newException(SelectorError,
    why & " at character " & $(at + 1) & " of \"" & text & "\"")

proc is_ident_char(c: char): bool {.inline.} =
  ## Non-ASCII bytes are let through whole, so a UTF-8 class name works
  ## without this having to decode anything.
  c in ident_chars or c.byte >= 0x80'u8

proc skip_spaces(text: string, i: var int): bool {.discardable.} =
  ## Whether any whitespace was passed, which is the descendant
  ## combinator's entire spelling.
  let start = i
  while i < text.len and text[i] in Whitespace: inc i
  i > start

proc parse_ident(text: string, i: var int, what: string): string =
  let start = i
  while i < text.len and is_ident_char(text[i]): inc i
  if i == start: fail(text, i, "expected " & what)
  text[start ..< i]

proc parse_value(text: string, i: var int): string =
  ## A quoted string or a bare identifier. Escapes inside a quoted string
  ## are not understood; a selector that needs one is a selector this does
  ## not take.
  if i < text.len and text[i] in {'\'', '"'}:
    let quote = text[i]
    inc i
    let start = i
    while i < text.len and text[i] != quote: inc i
    if i >= text.len: fail(text, start, "unterminated string")
    result = text[start ..< i]
    inc i
  else:
    result = parse_ident(text, i, "an attribute value")

proc parse_attr_test(text: string, i: var int): AttrTest =
  inc i                                   # the '['
  skip_spaces(text, i)
  let name = parse_ident(text, i, "an attribute name")
  result = AttrTest(attr: attr_of(name, 0, name.len),
                    name: name.toLowerAscii, op: opExists)
  skip_spaces(text, i)

  if i < text.len and text[i] != ']':
    let op_at = i
    var op = opEquals
    case text[i]
    of '=': discard
    of '~': op = opIncludes
    of '|': op = opDashMatch
    of '^': op = opPrefix
    of '$': op = opSuffix
    of '*': op = opSubstring
    else: fail(text, op_at, "expected an attribute operator")
    if op != opEquals:
      inc i
      if i >= text.len or text[i] != '=':
        fail(text, op_at, "expected = after the attribute operator")
    inc i
    skip_spaces(text, i)
    result.op = op
    result.value = parse_value(text, i)
    skip_spaces(text, i)

  if i >= text.len or text[i] != ']':
    fail(text, i, "expected ] to close the attribute selector")
  inc i

proc parse_compound(text: string, i: var int): Compound =
  var found = false

  if i < text.len and text[i] == '*':
    inc i
    found = true
  elif i < text.len and is_ident_char(text[i]):
    let name = parse_ident(text, i, "an element name")
    result.tag = tag_of(name, 0, name.len)
    if result.tag == tagCustom: result.tag_name = name.toLowerAscii
    found = true

  while i < text.len:
    case text[i]
    of '#':
      inc i
      result.tests.add AttrTest(attr: attrId, name: "id", op: opEquals,
                                value: parse_ident(text, i, "an id"))
    of '.':
      inc i
      # A class attribute is a list of words, which is exactly what ~=
      # asks about — so a class selector is not a special case, it is one.
      result.tests.add AttrTest(attr: attrClass, name: "class",
                                op: opIncludes,
                                value: parse_ident(text, i, "a class name"))
    of '[':
      result.tests.add parse_attr_test(text, i)
    of ':':
      let at = i
      inc i
      let word = parse_ident(text, i, "a pseudo-class name")
      if word.toLowerAscii != "not":
        fail(text, at, ":" & word & " is not understood")
      if i >= text.len or text[i] != '(':
        fail(text, i, "expected ( after :not")
      inc i
      while true:
        skip_spaces(text, i)
        result.negations.add parse_compound(text, i)
        skip_spaces(text, i)
        if i < text.len and text[i] == ',':
          inc i
          continue
        break
      if i >= text.len or text[i] != ')':
        fail(text, i, "expected ) to close :not")
      inc i
    else:
      break
    found = true

  if not found:
    fail(text, i, "expected a selector")

proc parse_complex(text: string, i: var int): Complex =
  skip_spaces(text, i)
  result.steps.add parse_compound(text, i)

  while true:
    let spaced = skip_spaces(text, i)
    if i >= text.len or text[i] == ',': break
    if text[i] == '>':
      inc i
      skip_spaces(text, i)
      result.joins.add cmbChild
    elif spaced:
      result.joins.add cmbDescendant
    else:
      fail(text, i, "expected a combinator, a comma or the end")
    result.steps.add parse_compound(text, i)

  # What the page has to contain for any of this to match. A negation
  # asks for something *not* to be there, so it requires nothing.
  for step in result.steps:
    if step.tag != tagUnknown: result.needs_tags.incl step.tag
    for test in step.tests: result.needs_attrs.incl test.attr

proc compile*(text: string): Selector =
  ## Parse a selector list. Raises `SelectorError` on anything it does
  ## not understand, which is the point: compile at load, run per page.
  result.source = text
  var i = 0
  while true:
    result.complexes.add parse_complex(text, i)
    skip_spaces(text, i)
    if i >= text.len: break
    if text[i] != ',':
      fail(text, i, "expected a comma between selectors")
    inc i

# ------------------------------------------------------------------- match

proc chars_eq(value: openArray[char], wanted: string, at: int): bool {.inline.} =
  for k in 0 ..< wanted.len:
    if value[at + k] != wanted[k]: return false
  true

proc word_match(value: openArray[char], wanted: string): bool =
  ## One of the whitespace-separated words, compared where it sits. A
  ## wanted string holding whitespace can never be a word, and neither
  ## can an empty one, which is what the spec says of both.
  if wanted.len == 0: return false
  var i = 0
  while i < value.len:
    while i < value.len and value[i] in Whitespace: inc i
    let start = i
    while i < value.len and value[i] notin Whitespace: inc i
    if i - start == wanted.len and chars_eq(value, wanted, start): return true
  false

proc test_value(value: openArray[char], op: MatchOp, wanted: string): bool =
  case op
  of opExists:
    return true
  of opEquals:
    return value.len == wanted.len and chars_eq(value, wanted, 0)
  of opIncludes:
    return word_match(value, wanted)
  of opDashMatch:
    if wanted.len == 0 or value.len < wanted.len: return false
    if not chars_eq(value, wanted, 0): return false
    return value.len == wanted.len or value[wanted.len] == '-'
  of opPrefix:
    return wanted.len > 0 and value.len >= wanted.len and
           chars_eq(value, wanted, 0)
  of opSuffix:
    return wanted.len > 0 and value.len >= wanted.len and
           chars_eq(value, wanted, value.len - wanted.len)
  of opSubstring:
    if wanted.len == 0 or value.len < wanted.len: return false
    for at in 0 .. value.len - wanted.len:
      if chars_eq(value, wanted, at): return true
    return false

proc name_matches(doc: Document, n: Node, t: Token, c: Compound): bool {.inline.} =
  if c.tag == tagUnknown: return true
  if t.tag != c.tag: return false
  # Two custom elements share one kind, so they are told apart by the
  # name as written — case insensitively, like every other element name.
  if c.tag != tagCustom: return true
  span_eq_ci(doc.parts[n.part].src, t.start.int + 1, t.name_len.int, c.tag_name)

proc attr_matches(doc: Document, n: Node, t: Token, test: AttrTest): bool =
  ## What a selector sees is what the page will carry: a dropped
  ## attribute is gone, and one a pass has rewritten is compared at its
  ## new value. Otherwise a selector would disagree with `serialize`
  ## about what the document says.
  for ai in t.attrs_at ..< t.attrs_at + t.attrs_len:
    let a = doc.parts[n.part].attrs[ai]
    if a.dropped or a.attr != test.attr: continue
    if test.attr in NamedByFamily and
       not span_eq_ci(doc.parts[n.part].src, a.name_start.int, a.name_len.int,
                      test.name):
      continue
    if test.op == opExists: return true
    if a.replaced:
      if test_value(doc.replacement(n.part, a).toOpenArray(
                      0, doc.replacement(n.part, a).high),
                    test.op, test.value): return true
    elif a.val_len > 0:
      if test_value(doc.parts[n.part].src.toOpenArray(
                      a.val_start.int, a.val_start.int + a.val_len.int - 1),
                    test.op, test.value): return true
    elif test_value(no_chars, test.op, test.value):
      # Present with no value, or with an empty one: the empty string.
      return true
  false

proc matches_compound(doc: Document, n: Node, c: Compound): bool =
  let t = doc.token(n)
  if not name_matches(doc, n, t, c): return false
  for test in c.tests:
    if not attr_matches(doc, n, t, test): return false
  for negated in c.negations:
    if matches_compound(doc, n, negated): return false
  true

proc matches_from(doc: Document, n: Node, c: Complex, step: int): bool =
  ## Rightmost first, then leftwards through the ancestors. A descendant
  ## combinator tries every ancestor, because the first one that matches
  ## the next compound is not necessarily the one that lets the rest of
  ## the selector match.
  ##
  ## The walk is `parent_of`, so it crosses out of an inserted part into
  ## the page without noticing: an element a pass added matches
  ## `picture > source` exactly as one the template wrote does.
  if not matches_compound(doc, n, c.steps[step]): return false
  if step == 0: return true

  let parent = doc.parent_of(n)
  case c.joins[step - 1]
  of cmbChild:
    return parent.index >= 0 and matches_from(doc, parent, c, step - 1)
  of cmbDescendant:
    var p = parent
    while p.index >= 0:
      if matches_from(doc, p, c, step - 1): return true
      p = doc.parent_of(p)
    return false

proc viable(doc: Document, c: Complex): bool {.inline.} =
  c.needs_tags <= doc.tags_present and c.needs_attrs <= doc.attrs_present

proc matches*(doc: Document, n: Node, sel: Selector): bool =
  ## Whether one token is an element this selector is about.
  let t = doc.token(n)
  if t.kind != tkOpen or t.dropped: return false
  for c in sel.complexes:
    if doc.viable(c) and matches_from(doc, n, c, c.steps.high): return true
  false

iterator select*(doc: Document, sel: Selector): Node =
  ## Every matching element, in document order — the page's own tokens
  ## and everything passes have inserted into it, which `nodes` puts in
  ## one order. A pass may rewrite what it is handed as it goes: a
  ## new value, a dropped flag and an insertion all leave every node where
  ## it was.
  var live: seq[int] = @[]
  for at, c in sel.complexes:
    if doc.viable(c): live.add at

  if live.len > 0:
    for n in doc.nodes:
      let t = doc.token(n)
      if t.kind != tkOpen or t.dropped: continue
      for at in live:
        let c = sel.complexes[at]
        if matches_from(doc, n, c, c.steps.high):
          yield n
          break

proc select_all*(doc: Document, sel: Selector): seq[Node] =
  for n in doc.select(sel): result.add n

proc select_count*(doc: Document, sel: Selector): int =
  for _ in doc.select(sel): inc result

when isMainModule:
  import std/[unittest, tables, algorithm]

  suite "compile":
    test "reports where it gave up":
      expect SelectorError: discard compile("div >")
      expect SelectorError: discard compile("")
      expect SelectorError: discard compile("a,")
      expect SelectorError: discard compile("[href")
      expect SelectorError: discard compile("div:first-child")
      expect SelectorError: discard compile("a[href~]")

    test "the message names the selector and the place":
      try:
        discard compile("div:hover")
        check false
      except SelectorError as e:
        check "div:hover" in e.msg
        check ":hover is not understood" in e.msg

  suite "matching one element":
    setup:
      let doc = tokenize(
        "<main id=\"top\" class=\"page wide\" data-turbo=\"1\">" &
        "<p class=\"lede\">a</p>" &
        "<acc-hero data-accelerate=\"{}\">b</acc-hero>" &
        "</main>")

    test "a type selector":
      check doc.select_all(compile("p")).len == 1
      check doc.select_all(compile("span")).len == 0

    test "the universal selector takes every element and no text":
      # Three elements, four text nodes.
      check doc.select_all(compile("*")).len == 3

    test "an id and a class":
      check doc.select_all(compile("#top")).len == 1
      check doc.select_all(compile(".wide")).len == 1
      check doc.select_all(compile(".page.wide")).len == 1
      check doc.select_all(compile(".page.narrow")).len == 0

    test "a class is one word of the list, not a substring of it":
      check doc.select_all(compile(".wid")).len == 0
      check doc.select_all(compile(".page")).len == 1

    test "a compound is an and":
      check doc.select_all(compile("main#top.wide[data-turbo]")).len == 1
      check doc.select_all(compile("p#top")).len == 0

    test "a custom element is matched by the name as written":
      check doc.select_all(compile("acc-hero")).len == 1
      check doc.select_all(compile("acc-other")).len == 0

    test "element and attribute names are case insensitive":
      check doc.select_all(compile("MAIN[DATA-TURBO]")).len == 1
      check doc.select_all(compile("ACC-HERO")).len == 1

    test "class and id values are not":
      check doc.select_all(compile(".Wide")).len == 0
      check doc.select_all(compile("#Top")).len == 0

    test "a grouping matches either":
      check doc.select_all(compile("p, acc-hero")).len == 2

    test "not excludes":
      check doc.select_all(compile("*:not(main)")).len == 2
      check doc.select_all(compile("*:not(main, acc-hero)")).len == 1
      check doc.select_all(compile("main:not(.narrow)")).len == 1

  suite "attribute operators":
    setup:
      let doc = tokenize(
        "<a href=\"https://example.com/a.png\" hreflang=\"en-GB\" rel=\"me next\">x</a>" &
        "<input disabled type=\"\">")

    test "exists, equals and the word list":
      check doc.select_all(compile("[rel]")).len == 1
      check doc.select_all(compile("[rel=\"me next\"]")).len == 1
      check doc.select_all(compile("[rel~=next]")).len == 1
      check doc.select_all(compile("[rel~=nex]")).len == 0

    test "prefix, suffix and substring":
      check doc.select_all(compile("a[href^=\"https://\"]")).len == 1
      check doc.select_all(compile("a[href$=\".png\"]")).len == 1
      check doc.select_all(compile("a[href*=example]")).len == 1
      check doc.select_all(compile("a[href^=\"http://\"]")).len == 0

    test "the hyphen match is for language tags":
      check doc.select_all(compile("[hreflang|=en]")).len == 1
      check doc.select_all(compile("[hreflang|=e]")).len == 0

    test "an attribute with no value is the empty string":
      check doc.select_all(compile("[disabled]")).len == 1
      check doc.select_all(compile("[disabled=\"\"]")).len == 1
      check doc.select_all(compile("[type=\"\"]")).len == 1
      check doc.select_all(compile("[disabled=yes]")).len == 0

    test "an empty operand matches nothing, as the spec says":
      check doc.select_all(compile("[href^=\"\"]")).len == 0
      check doc.select_all(compile("[href*=\"\"]")).len == 0
      check doc.select_all(compile("[rel~=\"\"]")).len == 0

    test "a data attribute is told apart from its family":
      let page = tokenize("<div data-turbo=\"1\"></div><div data-other=\"1\"></div>")
      check page.select_all(compile("[data-turbo]")).len == 1
      check page.select_all(compile("[data-accelerate-field]")).len == 0

  suite "combinators":
    setup:
      let doc = tokenize(
        "<section><picture><img src=\"/a.jpg\"></picture></section>" &
        "<figure><img src=\"/b.jpg\"></figure>")

    test "child is the parent and nothing further":
      check doc.select_all(compile("picture > img")).len == 1
      check doc.select_all(compile("section > img")).len == 0

    test "descendant is any ancestor":
      check doc.select_all(compile("section img")).len == 1
      check doc.select_all(compile("section picture img")).len == 1
      check doc.select_all(compile("figure img")).len == 1
      check doc.select_all(compile("figure picture img")).len == 0

    test "a void element is never an ancestor":
      # It never joined the open-element stack, so nothing can be under it.
      check doc.select_all(compile("img *")).len == 0

    test "the two mix":
      check doc.select_all(compile("section > picture img[src]")).len == 1

  suite "what a pass sees":
    test "a dropped attribute is gone to a selector too":
      var doc = tokenize("<div data-accelerate-field=\"t\" class=\"k\">x</div>")
      check doc.select_all(compile("[data-accelerate-field]")).len == 1
      doc.drop_attributes(AccelerateAttrs)
      check doc.select_all(compile("[data-accelerate-field]")).len == 0
      check doc.select_all(compile(".k")).len == 1

    test "a rewritten value is compared at its new value":
      var doc = tokenize("<img src=\"/img/a.jpg\">")
      var hashes = initTable[string, string]()
      hashes["/img/a.jpg"] = "/img/a.9f3a1c.jpg"
      doc.rewrite_urls(hashes)
      check doc.select_all(compile("[src$=\"a.9f3a1c.jpg\"]")).len == 1
      check doc.select_all(compile("[src=\"/img/a.jpg\"]")).len == 0

    test "a dropped element does not match":
      var doc = tokenize("<p>a</p><p>b</p>")
      doc.drop_token(node(0))
      check doc.select_all(compile("p")).len == 1

    test "a selector for a tag the page lacks reads no tokens":
      let doc = tokenize("<p>x</p>")
      check tagPicture notin doc.tags_present
      check doc.select_all(compile("picture > img")).len == 0

    test "matches answers for one token":
      let doc = tokenize("<main><p class=\"k\">x</p></main>")
      let sel = compile("main > .k")
      let found = doc.find_tag(tagP)
      check doc.matches(found[0], sel)
      check not doc.matches(node(0), sel)

  suite "selecting is a scan in document order":
    test "matches come back in the order they appear":
      let doc = tokenize("<p id=\"a\">1</p><div><p id=\"b\">2</p></div><p id=\"c\">3</p>")
      let found = doc.select_all(compile("p"))
      check found.len == 3
      var ids: seq[string] = @[]
      for n in found: ids.add doc.value_of(n, attrId)
      check ids == @["a", "b", "c"]

    test "an inserted element takes its place in that order":
      var doc = tokenize("<p id=\"a\">1</p><p id=\"c\">3</p>")
      doc.insert_before(doc.find_tag(tagP)[1], "<p id=\"b\">2</p>")
      var ids: seq[string] = @[]
      for n in doc.select_all(compile("p")): ids.add doc.value_of(n, attrId)
      check ids == @["a", "b", "c"]

  suite "across a part boundary":
    test "an inserted element is matched like any other":
      var doc = tokenize("<picture><img src=\"/a.jpg\"></picture>")
      check doc.select_count(compile("source")) == 0
      doc.insert_before(doc.find_tag(tagImg)[0],
                        "<source type=\"image/avif\" srcset=\"/a.avif\">")
      check doc.select_count(compile("source")) == 1
      check doc.select_count(compile("[type=\"image/avif\"]")) == 1

    test "the combinators reach through the seam":
      var doc = tokenize("<main><picture><img src=\"/a.jpg\"></picture></main>")
      doc.insert_before(doc.find_tag(tagImg)[0], "<source srcset=\"/a.avif\">")
      # The part's roots stand where the part was hung, so the picture
      # above them is the picture the template wrote.
      check doc.select_count(compile("picture > source")) == 1
      check doc.select_count(compile("main source")) == 1
      check doc.select_count(compile("figure source")) == 0

    test "what is inserted inside an element is inside it":
      var doc = tokenize("<ul></ul><ol></ol>")
      doc.insert_after(doc.find_tag(tagUl)[0], "<li>in the ul</li>")
      check doc.select_count(compile("ul > li")) == 1
      check doc.select_count(compile("ol > li")) == 0

    test "a selector can find what a second pass inserted into the first":
      var doc = tokenize("<div></div>")
      doc.insert_after(node(0), "<ul></ul>")
      doc.insert_after(doc.find_tag(tagUl)[0], "<li class=\"k\">one</li>")
      check doc.select_count(compile("div > ul > .k")) == 1

    test "a node stays good across any number of insertions":
      var doc = tokenize("<main><p class=\"k\">x</p></main>")
      let p = doc.select_all(compile("p.k"))[0]
      for _ in 0 .. 4: doc.insert_before(node(0), "<hr>")
      check doc.matches(p, compile("main > p.k"))
      check doc.value_of(p, attrClass) == "k"
