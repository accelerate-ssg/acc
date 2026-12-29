## What a rendered template's output file is called.
##
## The engine that renders a template names its output, through
## `TemplateEnginePlugin.output_name`; `output_name` is the rule both built-in
## engines use. A file no engine claims, such as an asset a @copy glob pulls
## in, keeps the old rule, `default_output_name`: its route is never written,
## and must not take the path of a real file.
##
## The rule reads the template's own file name, as written, before bindings
## expand: drop the engine's extension, keep what is left when it ends in an
## extension acc knows as an output, and add `.html` otherwise. So
## `about.liquid` builds `about.html`, `about.html.liquid` builds `about.html`
## and `sitemap.xml.liquid` builds `sitemap.xml`, while a page named by a
## binding, `{posts[slug]}.liquid`, builds `<slug>.html` whatever dots the
## value has.

import std/strutils

type OutputNamer* = proc(file_name: string): string {.nimcall, raises: [].}
  ## Names the output of a template file (its name, no directory).

const output_extensions* = [
  "html", "htm", "xml", "css", "js", "mjs", "json", "txt", "svg",
  "webmanifest", "md", "yaml"]
  ## Endings a template may give its output by naming it before the engine's
  ## extension, compared ignoring case: the text types a site is made of, and
  ## those `acc dev` serves. docs/routing.md lists them.

proc output_name*(file_name, engine_extension: string): string {.raises: [].} =
  ## The output file name for the template file `file_name` (no directory),
  ## rendered by an engine whose extension is `engine_extension` (".liquid").
  ## A name that does not end in the extension loses its last one instead.
  var stem = file_name
  if engine_extension.len > 0 and
      stem.toLowerAscii.endsWith(engine_extension.toLowerAscii):
    stem.setLen(stem.len - engine_extension.len)
  else:
    let dot = stem.rfind('.')
    if dot > 0 and dot > stem.rfind('}'): stem.setLen(dot)

  # Only a dot after the last binding names an ending: inside braces it is
  # part of a binding, and a value's dots are not known yet.
  let dot = stem.rfind('.')
  if dot > 0 and dot > stem.rfind('}') and
      stem[dot + 1 .. ^1].toLowerAscii in output_extensions:
    return stem
  stem & ".html"

proc default_output_name*(file_name: string): string {.nimcall, raises: [].} =
  ## The rule for a file no engine claims: its last extension becomes
  ## `.html`, whatever is in front of it.
  var stem = file_name
  let dot = stem.rfind('.')
  if dot > 0 and dot > stem.rfind('}'): stem.setLen(dot)
  stem & ".html"

when isMainModule:
  import std/unittest

  suite "output_name":
    test "a plain template builds html":
      check output_name("about.liquid", ".liquid") == "about.html"
    test "an html ending is kept":
      check output_name("about.html.liquid", ".liquid") == "about.html"
    test "a known ending is kept":
      check output_name("sitemap.xml.liquid", ".liquid") == "sitemap.xml"
      check output_name("site.webmanifest.mustache", ".mustache") == "site.webmanifest"
      check output_name("feed.JSON.liquid", ".liquid") == "feed.JSON"
    test "an unknown ending gets html":
      check output_name("version-1.2.liquid", ".liquid") == "version-1.2.html"
    test "a binding's dots are not an ending":
      check output_name("{posts[slug]}.liquid", ".liquid") == "{posts[slug]}.html"
      check output_name("{site.xml}.liquid", ".liquid") == "{site.xml}.html"
      check output_name("{posts[slug]}.xml.liquid", ".liquid") == "{posts[slug]}.xml"
    test "the default replaces the last extension with html":
      check default_output_name("about.mustache") == "about.html"
      check default_output_name("sitemap.xml.foo") == "sitemap.xml.html"
      check default_output_name("style.css.map") == "style.css.html"
      check default_output_name("{posts[slug]}.foo") == "{posts[slug]}.html"
      check default_output_name("README") == "README.html"
