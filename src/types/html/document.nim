## A rendered page, held as a flat array of spans so post-processing can
## work on structure without paying for a tree.
##
## The shape: a token is a kind plus an offset and a length into the one
## rendered buffer. An attribute is two more such spans. Nothing here
## copies page text. A pass that drops an attribute sets a flag; a pass
## that rewrites a URL parks a replacement beside the span; serialization
## walks the tokens once and appends either the original slice or the
## override.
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
## See the tag and attribute vocabularies alongside: classifying a name
## once at parse time is what makes the sets, the skips and a correct
## parent chain possible.

import std/[strutils, tables]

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
    dropped*: bool
    override*: string             ## "": emit the original span

  Token* = object
    kind*: TokenKind
    tag*: TagKind                 ## resolved once, at parse time
    start*, len*: int32           ## span into Document.src
    name_len*: int32              ## still needed to emit a custom name
    self_closing*: bool
    parent*: int32                ## enclosing tkOpen, -1 at top level
    attrs_at*, attrs_len*: int32  ## slice into Document.attrs
    dropped*: bool

  Document* = object
    src*: string
    tokens*: seq[Token]
    attrs*: seq[Attr]
    ## What the page actually contains. Free to maintain while parsing,
    ## and it lets a pass that does not apply cost nothing at all rather
    ## than scanning the whole array to discover it has no work.
    tags_present*: set[TagKind]
    attrs_present*: set[AttrKind]

template add_span(dst: var string, source: string, start, length: int) =
  if length > 0:
    let at = dst.len
    dst.setLen(at + length)
    copyMem(addr dst[at], unsafeAddr source[start], length)

proc span_eq(source: string, start, length: int, lit: string): bool {.inline.} =
  length == lit.len and (length == 0 or
    equalMem(unsafeAddr source[start], unsafeAddr lit[0], length))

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

# ------------------------------------------------------------------- parse

proc tokenize*(src: string): Document =
  ## One pass over the rendered buffer. Allocates two sequences and no
  ## page text.
  result.src = src
  result.tokens = newSeqOfCap[Token](src.len div 24)
  result.attrs = newSeqOfCap[Attr](src.len div 48)
  var
    i = 0
    stack: seq[int32] = @[]

  template parent_now(): int32 =
    (if stack.len == 0: -1'i32 else: stack[^1])

  while i < src.len:
    let lt = src.find('<', i)
    if lt < 0:
      result.tokens.add Token(kind: tkText, start: i.int32,
        len: (src.len - i).int32, parent: parent_now(), attrs_at: -1)
      break
    if lt > i:
      result.tokens.add Token(kind: tkText, start: i.int32,
        len: (lt - i).int32, parent: parent_now(), attrs_at: -1)
    i = lt

    if src.continuesWith("<!--", i):
      let stop = src.find("-->", i)
      let fin = if stop < 0: src.len else: stop + 3
      result.tokens.add Token(kind: tkComment, start: i.int32,
        len: (fin - i).int32, parent: parent_now(), attrs_at: -1)
      i = fin
      continue

    if i + 1 < src.len and src[i + 1] in {'!', '?'}:
      let gt = src.find('>', i)
      let fin = if gt < 0: src.len else: gt + 1
      result.tokens.add Token(kind: tkDoctype, start: i.int32,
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
      while depth >= 0 and result.tokens[stack[depth]].tag != closing: dec depth
      if depth >= 0: stack.setLen(depth)
      result.tokens.add Token(kind: tkClose, tag: closing, start: i.int32,
        len: (fin - i).int32, name_len: (j - i - 2).int32,
        parent: parent_now(), attrs_at: -1)
      i = fin
      continue

    if i + 1 >= src.len or src[i + 1] notin {'a'..'z', 'A'..'Z'}:
      # A stray '<' in character data.
      result.tokens.add Token(kind: tkText, start: i.int32, len: 1,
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
      attrs_at: result.attrs.len.int32, attrs_len: 0)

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
      result.attrs.add a
      inc tok.attrs_len

    if j < src.len and src[j] == '/':
      tok.self_closing = true
      inc j
    if j < src.len and src[j] == '>': inc j
    tok.len = (j - tok.start).int32
    let index = result.tokens.len.int32
    result.tokens.add tok
    i = j

    if tag in RawTextTags:
      let
        close = find_raw_close(src, i, tag_name_of[tag])
        stop = if close < 0: src.len else: close
      if stop > i:
        result.tokens.add Token(kind: tkRaw, start: i.int32,
          len: (stop - i).int32, parent: index, attrs_at: -1)
      i = stop
      continue

    # A void element has no end tag, so it must never become a parent.
    if not tok.self_closing and tag notin VoidTags:
      stack.add index

# ----------------------------------------------------------------- queries

proc name*(doc: Document, t: Token): string =
  ## The element's name as written, which is what a custom element needs.
  let at = t.start + (if t.kind == tkClose: 2 else: 1)
  doc.src[at ..< at + t.name_len]

proc attr_name*(doc: Document, a: Attr): string =
  doc.src[a.name_start ..< a.name_start + a.name_len]

proc attr_value*(doc: Document, a: Attr): string =
  if a.val_len <= 0: "" else: doc.src[a.val_start ..< a.val_start + a.val_len]

proc has_ancestor*(doc: Document, index: int, tag: TagKind): bool =
  ## Walks parent indices. Integer hops through one contiguous array, and
  ## only correct because void elements never joined the stack.
  var p = doc.tokens[index].parent
  while p >= 0:
    if doc.tokens[p].tag == tag: return true
    p = doc.tokens[p].parent
  false

proc find_tag*(doc: Document, tag: TagKind): seq[int] =
  ## Every open token for `tag`. Returns immediately when the page has
  ## none, which is the common case for most passes.
  if tag notin doc.tags_present: return
  for i, t in doc.tokens:
    if t.kind == tkOpen and t.tag == tag: result.add i

# ------------------------------------------------------------------ passes

proc drop_attributes*(doc: var Document, which: set[AttrKind]) =
  ## Mark attributes for removal. One bit test each, no bytes examined.
  if which * doc.attrs_present == {}: return
  for a in doc.attrs.mitems:
    if a.attr in which: a.dropped = true

proc rewrite_url_list(value: string, hashes: Table[string, string]): string =
  ## A srcset is `url descriptor, url descriptor, ...`. Looking the whole
  ## value up in a table never matches, which is how a naive hasher
  ## silently does nothing to every srcset on the page.
  var parts: seq[string] = @[]
  for candidate in value.split(','):
    let trimmed = candidate.strip
    if trimmed.len == 0: continue
    let cut = trimmed.find(Whitespace)
    if cut < 0:
      parts.add hashes.getOrDefault(trimmed, trimmed)
    else:
      let url = trimmed[0 ..< cut]
      parts.add hashes.getOrDefault(url, url) & trimmed[cut .. ^1]
  parts.join(", ")

proc rewrite_urls*(doc: var Document, hashes: Table[string, string]) =
  ## Replace URLs with their content-hashed names. The table is produced
  ## by whatever copies the assets; this pass is a lookup, not a hasher,
  ## because the hash of a file belongs to the step that wrote it.
  if UrlAttrs * doc.attrs_present == {}: return
  for a in doc.attrs.mitems:
    if a.dropped or a.val_len <= 0 or a.attr notin UrlAttrs: continue
    let value = doc.src[a.val_start ..< a.val_start + a.val_len]
    if a.attr in UrlListAttrs:
      let rewritten = rewrite_url_list(value, hashes)
      if rewritten != value: a.override = rewritten
    elif value in hashes:
      a.override = hashes[value]

# --------------------------------------------------------------- serialize

proc emit_tag(doc: Document, t: Token, out_buf: var string) =
  out_buf.add_span(doc.src, t.start, 1 + t.name_len)
  for ai in t.attrs_at ..< t.attrs_at + t.attrs_len:
    let a = doc.attrs[ai]
    if a.dropped: continue
    out_buf.add ' '
    out_buf.add_span(doc.src, a.name_start, a.name_len)
    if a.val_len >= 0:
      out_buf.add '='
      out_buf.add a.quote
      if a.override.len > 0: out_buf.add a.override
      else: out_buf.add_span(doc.src, a.val_start, a.val_len)
      out_buf.add a.quote
  if t.self_closing: out_buf.add '/'
  out_buf.add '>'

proc serialize*(doc: Document, minify: bool = false): string =
  ## Walks the tokens once. With `minify`, whitespace policy is decided
  ## here rather than in a pass of its own, which is why it costs no
  ## extra traversal. It saves little once the response is compressed,
  ## so it is off by default.
  result = newStringOfCap(doc.src.len)
  var in_preserve = 0

  proc neighbour_is_inline(index: int, forward: bool): bool =
    var k = if forward: index + 1 else: index - 1
    while k >= 0 and k < doc.tokens.len:
      let t = doc.tokens[k]
      case t.kind
      of tkComment:
        if forward: inc k else: dec k
      of tkOpen, tkClose: return t.tag in InlineTags
      else: return true
    false

  for index, t in doc.tokens:
    if t.dropped: continue
    case t.kind
    of tkOpen:
      if t.tag in PreserveTags: inc in_preserve
      doc.emit_tag(t, result)
    of tkClose:
      if t.tag in PreserveTags and in_preserve > 0: dec in_preserve
      result.add_span(doc.src, t.start, t.len)
    of tkComment:
      if not minify: result.add_span(doc.src, t.start, t.len)
    of tkDoctype, tkRaw:
      result.add_span(doc.src, t.start, t.len)
    of tkText:
      if not minify or in_preserve > 0:
        result.add_span(doc.src, t.start, t.len)
        continue
      var all_ws = true
      for k in t.start ..< t.start + t.len:
        if doc.src[k] notin Whitespace:
          all_ws = false
          break
      if all_ws:
        # Load-bearing only where it separates two inline boxes.
        if neighbour_is_inline(index, false) and neighbour_is_inline(index, true):
          result.add ' '
        continue
      var prev_ws = false
      for k in t.start ..< t.start + t.len:
        let c = doc.src[k]
        if c in Whitespace:
          if not prev_ws: result.add ' '
          prev_ws = true
        else:
          result.add c
          prev_ws = false

when isMainModule:
  import std/unittest

  suite "tokenize":
    test "an untouched page round-trips byte for byte":
      let src = "<!doctype html>\n<html lang=\"en\"><head><meta charset=\"utf-8\">" &
                "<title>T</title></head>\n<body><p>Hi &amp; bye</p></body></html>\n"
      check tokenize(src).serialize == src

    test "a custom element keeps its own name":
      let src = "<acc-hero data-accelerate-field=\"x\" class=\"k\">hi</acc-hero>"
      var doc = tokenize(src)
      check doc.tokens[0].tag == tagCustom
      check doc.name(doc.tokens[0]) == "acc-hero"
      doc.drop_attributes(AccelerateAttrs)
      check doc.serialize == "<acc-hero class=\"k\">hi</acc-hero>"

    test "uppercase tags resolve but keep their original spelling":
      let doc = tokenize("<DIV><IMG src=\"/a.png\"></DIV>")
      check doc.tokens[0].tag == tagDiv
      check doc.tokens[1].tag == tagImg
      check doc.serialize == "<DIV><IMG src=\"/a.png\"></DIV>"

    test "void elements do not become parents":
      let doc = tokenize("<p><br><span>after</span></p>")
      check doc.tokens[2].tag == tagSpan
      check doc.tokens[doc.tokens[2].parent].tag == tagP

    test "an unclosed optional end tag does not desynchronise the stack":
      let doc = tokenize("<ul><li>a<li>b</ul><p>after</p>")
      var p_index = -1
      for i, t in doc.tokens:
        if t.kind == tkOpen and t.tag == tagP: p_index = i
      check p_index >= 0
      check doc.tokens[p_index].parent == -1

    test "an uppercase end tag still closes a raw text element":
      # A name resolves without regard to case everywhere else, so a
      # lowercase-only search for the close was the one place that did
      # not: it found nothing and the rest of the page became script.
      let src = "<SCRIPT>x = 1;</SCRIPT><p>after</p>"
      let doc = tokenize(src)
      check doc.tokens[1].kind == tkRaw
      check doc.tokens[2].kind == tkClose
      check doc.tokens[2].tag == tagScript
      check doc.find_tag(tagP).len == 1
      check doc.serialize == src

    test "a longer name that merely starts the same is not the end tag":
      let src = "<script>var s = \"</scriptish>\";</script><p>after</p>"
      let doc = tokenize(src)
      check doc.tokens[1].kind == tkRaw
      check doc.find_tag(tagP).len == 1
      check doc.serialize == src

    test "a raw text element nobody closed ends at the end of the page":
      let doc = tokenize("<p>a</p><style>.k { color: red }")
      check doc.tokens[^1].kind == tkRaw
      check doc.serialize == "<p>a</p><style>.k { color: red }"

    test "script content is not markup":
      let src = "<script>if (1 < 2) { x('<b>'); }</script>"
      let doc = tokenize(src)
      check doc.tokens[1].kind == tkRaw
      check doc.serialize == src

  suite "queries":
    test "ancestors are found through the parent chain":
      let doc = tokenize("<picture><source srcset=\"/a.webp\"><img src=\"/a.jpg\"></picture>")
      var img = -1
      for i, t in doc.tokens:
        if t.tag == tagImg: img = i
      check img >= 0
      check doc.has_ancestor(img, tagPicture)
      check not doc.has_ancestor(img, tagFigure)

    test "a bare image has no picture above it":
      let doc = tokenize("<div><img src=\"/a.jpg\"></div>")
      check not doc.has_ancestor(1, tagPicture)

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
      check doc.attrs[0].attr == attrAccelerateOther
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
