## Headings without an id, as CommonMark has them.
##
## The markdown package gives every <h1> and <h2> an id built from the
## heading's HTML, so `# **Hello**` gets `id="<strong>hello</strong>"`, and has
## no option to leave it out. This wraps its heading parsers so that they yield
## a token that renders without one. Delete it if the package gets an option.

import markdown

# The markdown package matches with std/re, which loads libpcre when the
# program starts, except for the fork acc.nimble requires with
# features.markdown.regex defined (src/nim.cfg, test/nim.cfg). So a build that
# would need pcre stops here. "cannot open file: markdownpkg/regexcompat"
# means that the compiler found another markdown package first: with two of
# the same version in the Nimble directory it takes the one it lists first.
when not defined(features.markdown.regex):
  {.error: "define features.markdown.regex, or the markdown package needs libpcre".}
import markdownpkg/regexcompat as markdown_regex
type MarkdownRegex {.used.} = markdown_regex.Regex

type
  PlainHeading = ref object of Heading
  PlainHeadingParser = ref object of Parser
    inner: Parser

method `$`(token: PlainHeading): string =
  let tag = "h" & $token.level
  "<" & tag & ">" & token.render("") & "</" & tag & ">"

method parse(this: PlainHeadingParser, doc: string, start: int): ParseResult =
  result = this.inner.parse(doc, start)
  if result.token of Heading:
    let heading = Heading(result.token)
    result.token = PlainHeading(doc: heading.doc, level: heading.level)

proc plainHeadingConfig*(): MarkdownConfig =
  ## The package's CommonMark configuration, with plain headings.
  result = initCommonmarkConfig()
  for parser in result.blockParsers.mitems:
    if parser of AtxHeadingParser or parser of SetextHeadingParser:
      parser = PlainHeadingParser(inner: parser)

when isMainModule:
  import std/unittest

  proc html(source: string): string =
    markdown(source, plainHeadingConfig())

  suite "plain headings":
    test "headings have no id":
      check html("# One\n\n## Two\n\n### Three") ==
        "<h1>One</h1>\n<h2>Two</h2>\n<h3>Three</h3>\n"

    test "formatting inside a heading is kept":
      check html("# **Hello** [there](/x)") ==
        "<h1><strong>Hello</strong> <a href=\"/x\">there</a></h1>\n"

    test "underlined headings":
      check html("One\n===\n\nTwo\n---") == "<h1>One</h1>\n<h2>Two</h2>\n"

    test "headings inside blockquotes and lists":
      check html("> ## Quoted") == "<blockquote>\n<h2>Quoted</h2>\n</blockquote>\n"
      check html("- # Item") == "<ul>\n<li>\n<h1>Item</h1>\n</li>\n</ul>\n"

    test "an id written as HTML is left alone":
      check html("<h2 id=\"contact\">Contact</h2>") ==
        "<h2 id=\"contact\">Contact</h2>\n"
