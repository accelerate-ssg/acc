## Give every `<picture>` the formats the site also ships.
##
## A template writes the picture it means:
##
##   <picture><img src="/img/hero.jpg" alt="A hero"></picture>
##
## and this puts the alternatives in front of the `img`, from what the
## image step rendered beside it:
##
##   <picture>
##     <source type="image/avif" srcset="/img/hero.avif">
##     <source type="image/webp" srcset="/img/hero.webp">
##     <img src="/img/hero.jpg" alt="A hero">
##   </picture>
##
## The point of doing it here rather than in the template: the template
## says what the picture *is*, once, and what formats the site happens to
## ship this month is a build concern that changes without any page
## having to be touched.
##
## This is also the worked example of a pass. The shape is always the
## same three moves:
##
##   1. a selector, compiled once at module load, run per page
##   2. read what is there, through `value_of`, which answers with what
##      the page will actually carry
##   3. leave something for `serialize` — a flag, an override, or here an
##      insertion, none of which move an index
##
## What it deliberately does not do: touch the `img`. The img is the
## fallback and stays exactly as written, which is what keeps this safe
## to run on a page whose derived files never turned up.

import std/strutils

import types/html/document
import types/html/tags
import types/html/attrs
import types/html/selector

type
  Format* = object
    ## One alternative rendering of the same picture.
    media_type*: string
      ## What goes in `type`, so a browser can skip what it cannot
      ## decode without fetching it: "image/avif", "image/webp".
    pattern*: string
      ## Where the derived file is, written from the original's parts:
      ## `{dir}`, `{name}`, `{ext}`, and `{w}` for a width. Both a
      ## format and a path change are the same substitution, so
      ## "{dir}/{name}.avif" and "{dir}/avif/{name}-{w}.avif" are
      ## equally ordinary.
    widths*: seq[int]
      ## The widths the image step rendered, which become a candidate
      ## list with `w` descriptors. Empty means follow whatever the img
      ## itself offers, one candidate for one.

const
  ## Worth deriving from. A vector has nothing to gain, an animation
  ## loses its frames, and a data URI has nowhere to go.
  Convertible = [".jpg", ".jpeg", ".png", ".webp", ".avif"]

let picture_img = compile("picture > img[src]")
  ## Compiled at module load and run per page — see `html-selectors.md`.
  ## A page with no `<picture>` in it costs two bit tests.

proc parts*(url: string): tuple[dir, name, ext: string] =
  ## A URL split the way the pattern names its pieces. Its own splitting
  ## rather than `os.splitFile`, because this is a URL: the separator is
  ## a forward slash on every platform, and a path with a backslash in it
  ## is a file name that happens to contain one.
  let slash = url.rfind('/')
  let file = if slash < 0: url else: url[slash + 1 .. ^1]
  result.dir = if slash < 0: "" else: url[0 ..< slash]

  let dot = file.rfind('.')
  if dot <= 0:
    result.name = file
  else:
    result.name = file[0 ..< dot]
    result.ext = file[dot .. ^1].toLowerAscii

proc derived(url, pattern: string, width: int): string =
  let (dir, name, ext) = url.parts
  result = pattern.multiReplace(("{dir}", dir), ("{name}", name), ("{ext}", ext))
  if width > 0: result = result.replace("{w}", $width)

proc escaped(value: string): string =
  ## On its way back into an attribute value, where two characters would
  ## end it early. Whatever builds markup owns its own escaping —
  ## `insert_before` emits what it is given.
  value.multiReplace(("&", "&amp;"), ("\"", "&quot;"))

proc convertible(url: string): bool =
  url.len > 0 and url.parts.ext in Convertible and
    "://" notin url and not url.startsWith("data:")

proc candidates_for(doc: Document, img: Node,
                    format: Format): seq[tuple[url, descriptor: string]] =
  ## What one `<source>` would offer, before anything is asked about
  ## whether the files are there.
  let src = doc.value_of(img, attrSrc)
  if not src.convertible: return

  if format.widths.len > 0:
    # The site knows which widths it rendered, so it says so, and the
    # descriptors follow from the widths rather than from the img.
    for width in format.widths:
      result.add (derived(src, format.pattern, width), " " & $width & "w")
    return

  let srcset = doc.value_of(img, attrSrcset)
  if srcset.len > 0:
    # Follow the img's own candidates one for one, descriptors kept.
    # Parsed by the document's own srcset reader, so this and the URL
    # hasher cannot disagree about the syntax.
    for (url, descriptor) in url_candidates(srcset):
      if url.convertible: result.add (derived(url, format.pattern, 0), descriptor)
    return

  result.add (derived(src, format.pattern, 0), "")

proc picture_sources*(doc: var Document, formats: openArray[Format],
                      available: proc (url: string): bool = nil) =
  ## Add a `<source>` per format to every `<picture>` that has an `img`.
  ##
  ## `available` is how the caller says which derived files actually
  ## exist — the image step knows, and nothing else does. A candidate it
  ## refuses is dropped, a format left with no candidates is not written
  ## at all, and a nil `available` takes every derivation on trust, which
  ## is what a test or a site that renders every format wants.
  ##
  ## The sources go immediately in front of the `img`, which puts them
  ## after any the template wrote itself. A browser takes the first
  ## source it can use, so an author's own art direction keeps winning.
  if tagPicture notin doc.tags_present: return

  for img in doc.select_all(picture_img):
    let
      sizes = doc.value_of(img, attrSizes)
      src = doc.value_of(img, attrSrc)
    var markup = ""

    for format in formats:
      var offered: seq[string] = @[]
      for (url, descriptor) in candidates_for(doc, img, format):
        # A derivation that lands back on the original says nothing —
        # which is how a format the picture already is takes itself out.
        if url == src: continue
        if available != nil and not available(url): continue
        offered.add url.escaped & descriptor

      if offered.len == 0: continue

      markup.add "<source type=\"" & format.media_type.escaped &
                 "\" srcset=\"" & offered.join(", ") & "\""
      # A srcset with widths in it is meaningless to a browser without
      # the sizes that say how wide the picture will be drawn, and the
      # img is where the template said that.
      if sizes.len > 0: markup.add " sizes=\"" & sizes.escaped & "\""
      markup.add ">"

    if markup.len > 0: doc.insert_before(img, markup)

when isMainModule:
  import std/[unittest, tables]

  const modern = [
    Format(media_type: "image/avif", pattern: "{dir}/{name}.avif"),
    Format(media_type: "image/webp", pattern: "{dir}/{name}.webp"),
  ]

  suite "picture sources":
    test "a plain picture gains one source per format":
      var doc = tokenize("<picture><img src=\"/img/hero.jpg\" alt=\"A hero\"></picture>")
      doc.picture_sources(modern)
      check doc.serialize ==
        "<picture>" &
        "<source type=\"image/avif\" srcset=\"/img/hero.avif\">" &
        "<source type=\"image/webp\" srcset=\"/img/hero.webp\">" &
        "<img src=\"/img/hero.jpg\" alt=\"A hero\"></picture>"

    test "the img is left exactly as the template wrote it":
      var doc = tokenize("<picture><img src=\"/img/hero.jpg\" alt=\"A hero\"></picture>")
      doc.picture_sources(modern)
      check "<img src=\"/img/hero.jpg\" alt=\"A hero\">" in doc.serialize

    test "a path change is the same substitution as a format change":
      var doc = tokenize("<picture><img src=\"/img/hero.jpg\"></picture>")
      doc.picture_sources([Format(media_type: "image/avif",
                                  pattern: "{dir}/avif/{name}.avif")])
      check "srcset=\"/img/avif/hero.avif\"" in doc.serialize

    test "widths become a candidate list, and sizes comes along":
      var doc = tokenize(
        "<picture><img src=\"/img/hero.jpg\" sizes=\"(min-width: 40em) 50vw, 100vw\"></picture>")
      doc.picture_sources([Format(media_type: "image/webp",
                                  pattern: "{dir}/{name}-{w}.webp",
                                  widths: @[480, 960])])
      check doc.serialize.contains(
        "srcset=\"/img/hero-480.webp 480w, /img/hero-960.webp 960w\"")
      check doc.serialize.contains("sizes=\"(min-width: 40em) 50vw, 100vw\"")

    test "the img's own candidates are followed one for one":
      var doc = tokenize(
        "<picture><img src=\"/img/a.jpg\" srcset=\"/img/a.jpg 1x, /img/a@2x.jpg 2x\"></picture>")
      doc.picture_sources([Format(media_type: "image/avif",
                                  pattern: "{dir}/{name}.avif")])
      check "srcset=\"/img/a.avif 1x, /img/a@2x.avif 2x\"" in doc.serialize

    test "what the caller says is missing is not offered":
      var doc = tokenize("<picture><img src=\"/img/hero.jpg\"></picture>")
      doc.picture_sources(modern, proc (url: string): bool = url.endsWith(".webp"))
      let out_html = doc.serialize
      check "image/webp" in out_html
      check "image/avif" notin out_html

    test "a format with nothing left to offer is not written":
      var doc = tokenize("<picture><img src=\"/img/hero.jpg\"></picture>")
      doc.picture_sources(modern, proc (url: string): bool = false)
      check doc.serialize == "<picture><img src=\"/img/hero.jpg\"></picture>"

    test "a derivation that lands on the original says nothing":
      var doc = tokenize("<picture><img src=\"/img/hero.avif\"></picture>")
      doc.picture_sources([Format(media_type: "image/avif",
                                  pattern: "{dir}/{name}.avif")])
      check doc.serialize == "<picture><img src=\"/img/hero.avif\"></picture>"

    test "an author's own source keeps winning":
      # Ours go in front of the img, which is behind theirs.
      var doc = tokenize(
        "<picture><source media=\"(max-width: 30em)\" srcset=\"/img/small.jpg\">" &
        "<img src=\"/img/hero.jpg\"></picture>")
      doc.picture_sources([Format(media_type: "image/avif",
                                  pattern: "{dir}/{name}.avif")])
      let out_html = doc.serialize
      check out_html.find("/img/small.jpg") < out_html.find("/img/hero.avif")
      check out_html.find("/img/hero.avif") < out_html.find("src=\"/img/hero.jpg\"")

  suite "what it leaves alone":
    test "an image no format improves on":
      for src in ["/img/logo.svg", "/img/spin.gif", "data:image/png;base64,AAA",
                  "https://elsewhere.example/a.jpg"]:
        var doc = tokenize("<picture><img src=\"" & src & "\"></picture>")
        doc.picture_sources(modern)
        check doc.serialize == "<picture><img src=\"" & src & "\"></picture>"

    test "an img outside a picture, and a picture with no img":
      var doc = tokenize("<img src=\"/img/a.jpg\"><picture>nothing</picture>")
      doc.picture_sources(modern)
      check doc.serialize == "<img src=\"/img/a.jpg\"><picture>nothing</picture>"

    test "a page with no picture at all":
      let src = "<!doctype html>\n<html><body><p>Hi</p></body></html>\n"
      var doc = tokenize(src)
      doc.picture_sources(modern)
      check doc.serialize == src

    test "an img that is a grandchild is not this picture's fallback":
      # `picture > img` is a child selector on purpose.
      var doc = tokenize("<picture><span><img src=\"/img/a.jpg\"></span></picture>")
      doc.picture_sources(modern)
      check "source" notin doc.serialize

  suite "the markup it writes":
    test "what goes into an attribute is escaped":
      var doc = tokenize("<picture><img src=\"/img/a&b.jpg\"></picture>")
      doc.picture_sources([Format(media_type: "image/avif",
                                  pattern: "{dir}/{name}.avif")])
      check "srcset=\"/img/a&amp;b.avif\"" in doc.serialize

    test "it composes with the passes that run beside it":
      var doc = tokenize(
        "<picture data-accelerate-field=\"hero\"><img src=\"/img/a.jpg\"></picture>")
      doc.picture_sources([Format(media_type: "image/avif",
                                  pattern: "{dir}/{name}.avif")])
      doc.drop_attributes(AccelerateAttrs)
      check doc.serialize ==
        "<picture><source type=\"image/avif\" srcset=\"/img/a.avif\">" &
        "<img src=\"/img/a.jpg\"></picture>"

    test "what it adds is markup the next pass can see":
      var doc = tokenize("<picture><img src=\"/img/a.jpg\"></picture>")
      doc.picture_sources(modern)
      check doc.select_count(compile("source")) == 2
      check doc.select_count(compile("picture > source[type=\"image/avif\"]")) == 1

    test "the url hasher rewrites what this pass just wrote":
      # The gap that made an insertion a part rather than a string: a
      # site on hashed filenames would otherwise ship sources pointing
      # at names that are not there.
      var doc = tokenize("<picture><img src=\"/img/a.jpg\"></picture>")
      doc.picture_sources(modern)

      var hashes = initTable[string, string]()
      hashes["/img/a.jpg"] = "/img/a.9f3a1c.jpg"
      hashes["/img/a.avif"] = "/img/a.4d8e02.avif"
      hashes["/img/a.webp"] = "/img/a.7c2b11.webp"
      doc.rewrite_urls(hashes)

      check doc.serialize ==
        "<picture>" &
        "<source type=\"image/avif\" srcset=\"/img/a.4d8e02.avif\">" &
        "<source type=\"image/webp\" srcset=\"/img/a.7c2b11.webp\">" &
        "<img src=\"/img/a.9f3a1c.jpg\"></picture>"

    test "it does not matter which order the two passes run in":
      var first = tokenize("<picture><img src=\"/img/a.jpg\"></picture>")
      var second = first
      var hashes = initTable[string, string]()
      hashes["/img/a.jpg"] = "/img/a.9f3a1c.jpg"

      # Hashing first means the pass derives from a hashed src, so the
      # derivations differ — but both are hashed, and neither pass had
      # to know about the other.
      first.picture_sources(modern)
      first.rewrite_urls(hashes)
      second.rewrite_urls(hashes)
      second.picture_sources(modern)

      check first.select_count(compile("source")) == 2
      check second.select_count(compile("source")) == 2
      check "/img/a.9f3a1c.jpg" in first.serialize
      check "/img/a.9f3a1c.jpg" in second.serialize

  suite "url parts":
    test "a url is split the way the pattern names it":
      check "/img/hero.jpg".parts == ("/img", "hero", ".jpg")
      check "hero.jpg".parts == ("", "hero", ".jpg")
      check "/img/hero".parts == ("/img", "hero", "")
      check "/img/.hidden".parts == ("/img", ".hidden", "")
      check "/img/a.b.jpg".parts == ("/img", "a.b", ".jpg")
      check "/img/HERO.JPG".parts == ("/img", "HERO", ".jpg")
