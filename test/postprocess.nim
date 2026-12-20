## @postprocess from configuration to written page: which pages a script
## is given, what it can do to them, and what a failure leaves behind.

import std/[json, os, strutils, tempfiles, unittest]

import accelerate/config
import accelerate/state as state_module
import accelerate/action/internal_functions/postprocess

suite "@postprocess":
  setup:
    let root = createTempDir("acc postprocess å", "")
    createDir(root / "scripts")
    createDir(root / "public" / "posts")
    let state = State(
      config: Config(directories: Directories(
        root: root, scripts: root / "scripts", destination: root / "public")),
      context: newContextStore())

    proc page(name, html: string) =
      writeFile(root / "public" / name, html)
      state.rendered_outputs.add name
    proc script(name, source: string) = writeFile(root / "scripts" / name, source)
    proc written(name: string): string = readFile(root / "public" / name)
    proc step(scripts: seq[string], extra = newJObject()): Step =
      result = Step(module: "@postprocess", extraConfig: extra)
      result.extraConfig["scripts"] = %scripts

  teardown:
    removeDir(root)

  test "a script adds, changes and removes attributes, and inserts markup":
    page "index.html", "<!doctype html>\n<a  href='http://x.se/?a=1&amp;b' rel=me>å</a>\n" &
      "<picture><img src=\"/a.jpg\" /></picture>"
    script "links.js", """
      export default function (page) {
        for (const img of page.select("picture > img[src]")) {
          const stem = img.attr("src").replace(/\.\w+$/, "");
          img.before(`<source srcset="${stem}.avif">`);
          img.setAttr("loading", "lazy");
        }
        const link = page.selectFirst("a");
        link.setAttr("href", link.attr("href") + "&c=ö");
        link.removeAttr("rel");
        link.parent() ?? link.after("<hr>");
      }"""
    postprocess.run(step(@["links.js"]), state)
    check written("index.html") ==
      "<!doctype html>\n<a  href='http://x.se/?a=1&amp;b&amp;c=ö'>å</a><hr>\n" &
      "<picture><source srcset=\"/a.avif\"><img src=\"/a.jpg\" loading=\"lazy\" /></picture>"

  test "scripts run in order on one document":
    page "index.html", "<p>x</p>"
    script "one.js", "export default page => page.selectFirst('p').before('<img>')"
    script "two.js", "export default page => page.selectFirst('img').setAttr('alt', '')"
    postprocess.run(step(@["one.js", "two.js"]), state)
    check written("index.html") == "<img alt=\"\"><p>x</p>"

  test "a page knows its path and the step's options":
    page "posts/index.html", "<p>"
    script "info.js", """export default page => {
      page.selectFirst("p").setAttr("title",
        [page.path, page.output, page.options.widths[1] * 2].join(" ")) }"""
    postprocess.run(step(@["info.js"], %*{"options": {"widths": [1, 21]}}), state)
    check written("posts/index.html") == "<p title=\"/posts posts/index.html 42\">"

  test "only pages this build rendered, and only those the glob matches":
    page "index.html", "<p>"
    page "posts/a.html", "<p>"
    page "feed.xml", "<p>"
    writeFile(root / "public" / "old.html", "<p>")
    script "mark.js", "export default page => page.selectFirst('p').setAttr('id', 'x')"
    postprocess.run(step(@["mark.js"], %*{"glob": "posts/**"}), state)
    check written("index.html") == "<p>"
    check written("posts/a.html") == "<p id=\"x\">"
    postprocess.run(step(@["mark.js"]), state)
    check written("index.html") == "<p id=\"x\">"
    check written("feed.xml") == "<p>"
    check written("old.html") == "<p>"

  test "a page nothing changed is not written":
    page "index.html", "<p >x</p >"
    let before = getLastModificationTime(root / "public" / "index.html")
    script "noop.js", "export default page => { page.select('p') }"
    sleep 20
    postprocess.run(step(@["noop.js"]), state)
    check getLastModificationTime(root / "public" / "index.html") == before

  test "the output mode applies to what is written back":
    script "mark.js", "export default page => page.selectFirst('p').setAttr('id', 'x')"
    for mode in OutputMode:
      state.config.outputMode = mode
      page $mode & ".html", "<p>"
      createHardlink(root / "public" / ($mode & ".html"), root / $mode)
    # A page that is read-only as well can only be replaced.
    setFilePermissions(root / "public" / "rename.html", {fpUserRead})
    for mode in OutputMode:
      state.config.outputMode = mode
      state.rendered_outputs = @[$mode & ".html"]
      postprocess.run(step(@["mark.js"]), state)
      check written($mode & ".html") == "<p id=\"x\">"
    check readFile(root / "overwrite") == "<p id=\"x\">"
    check readFile(root / "rename") == "<p>"
    for file in walkDirRec(root / "public"): check not file.endsWith(".tmp")

  test "a page that fails is left as rendered and named, the rest are done":
    page "a.html", "<p>"
    page "b.html", "<b>"
    page "c.html", "<p>"
    script "fail.js", "export default page => page.selectFirst('p').setAttr('id', 'x')"
    try:
      postprocess.run(step(@["fail.js"]), state)
      check false
    except ValueError as e:
      check "b.html" in e.msg and "a.html" notin e.msg
    check written("a.html") == "<p id=\"x\">"
    check written("b.html") == "<b>"
    check written("c.html") == "<p id=\"x\">"

  test "a script that is missing, broken or not named stops the step":
    page "index.html", "<p>"
    expect IOError: postprocess.run(step(@["nope.js"]), state)
    script "broken.js", "export default function ( {"
    expect CatchableError: postprocess.run(step(@["broken.js"]), state)
    expect ValueError: postprocess.run(step(@[]), state)
    check written("index.html") == "<p>"
