## A build that continues from an earlier one loads only the content that
## changed. Whatever the changes are, the pages have to be those that a full
## build of the same files gives.

import std/[algorithm, importutils, os, random, sequtils, sets, strutils, tables, tempfiles, times, unittest]

import accelerate
import accelerate/state as state_module
import arena_context_store

privateAccess(Site)

const config_source = """
manifest_version: v1
directories: {src: src, content: content, destination: public, work: work, scripts: scripts}
workflows:
  - name: build
    workflows: [load, render]
  - name: load
    steps:
      - {module: '@copy', glob: '**/*.css'}
$1      - {module: '@yaml', glob: '**/*.{yaml,json}'}
      - {module: '@markdown'}
$2  - name: render
    steps:
      - {module: '@liquid', glob: '**/*.liquid'}
      - {module: '@mustache', glob: '**/*.mustache'}
"""

proc write(path, content: string) =
  createDir(path.parentDir)
  writeFile(path, content)

proc output_of(root: string): Table[string, string] =
  for file in walkDirRec(root / "public", relative = true):
    result[file] = readFile(root / "public" / file)

suite "Loading only changed content":
  setup:
    let root = createTempDir("acc_cached_content", "").expandFilename
    proc content(name, text: string) = write(root / "content" / name, text)
    proc page(name: string): string = readFile(root / "public" / name)
    proc configure(before = "", after = "") = write(root / "acc.yaml", config_source % [before, after])
    proc open(): Site = open_site(root)
    proc build(site: Site, changed: openArray[string], removed: openArray[string] = []): int {.discardable.} =
      ## How many content files it loaded.
      # A file written in the clock tick the build starts in has its stamp
      # for a time, and is loaded again by the next build, as one that may
      # be newer. On Windows a tick is up to 16 ms, so wait one out: what was
      # written before is then older than this build.
      sleep(20)
      let built = accelerate.build(site, changed, removed)
      checkpoint built.message
      check not built.failed
      check not built.full
      site.state.loaded_keys.len
    proc check_like_full() =
      ## Compare with a site that has only ever seen the files as they are now.
      let fresh = createTempDir("acc_cached_fresh", "").expandFilename
      defer: removeDir(fresh)
      for part in ["content", "src", "scripts"]:
        if dirExists(root / part): copyDir(root / part, fresh / part)
      copyFile(root / "acc.yaml", fresh / "acc.yaml")
      let built = open_site(fresh).build()
      check not built.failed
      check output_of(root) == output_of(fresh)
    configure()
    content("site.yaml", "name: first\nintro-markdown:\n  text: '*one*'\n")
    content("other.yaml", "name: other\nbody-markdown:\n  text: '**two**'\n")
    write(root / "src/index.liquid", "{{ site.name }} {{ site.intro-markdown.text }}")
    write(root / "src/about.liquid", "{{ other.name }} {{ other.body-markdown.text }}")
    # The cache knows its time in whole seconds, and loads what may be newer.
    for name in ["site.yaml", "other.yaml"]:
      setLastModificationTime(root / "content" / name, getTime() - 10.seconds)

  teardown:
    removeDir(root)

  test "only the changed file is loaded, in the same process and from the cache":
    let site = open()
    check not site.build().failed
    content("site.yaml", "name: second\nintro-markdown:\n  text: '*three*'\n")
    check site.build(["content/site.yaml"]) == 1
    check "second" in page("index.html") and "<em>three</em>" in page("index.html")
    check_like_full()
    content("site.yaml", "name: third\nintro-markdown:\n  text: '*four*'\n")
    check open().build(["content/site.yaml"]) == 1
    check "<em>four</em>" in page("index.html")
    check_like_full()

  test "nothing is loaded when only a template changed, and nothing converted twice":
    let site = open()
    check not site.build().failed
    let nodes = site.state.context.arena.nodes.len
    for i in 1 .. 3:
      write(root / "src/about.liquid", $i & "{{ other.body-markdown.text }}")
      check site.build(["src/about.liquid"]) == 0
      check_like_full()
    check site.state.context.arena.nodes.len == nodes

  test "a build that affects no page leaves the next one able to tell":
    write(root / "src/main.css", "a {}")
    write(root / "src/whole.mustache", "{{other.name}} {{{other.body-markdown.text}}}")
    var site = open()
    check not site.build().failed
    for reopen in [false, true]:
      if reopen: site = open()
      for i in 1 .. 2:
        write(root / "src/main.css", "a { order: " & $i & $reopen & " }")
        check site.build(["src/main.css"]) == 0
        check site.state.written_outputs.toSeq == @["main.css"]
        check_like_full()
      content("other.yaml", "name: after" & $reopen & "\nbody-markdown:\n  text: '*z*'\n")
      setLastModificationTime(root / "content/other.yaml", getTime() - 10.seconds)
      check site.build(["content/other.yaml"]) == 1
      check "after" & $reopen in page("whole.html")
      check_like_full()
      write(root / "src/new.liquid", "{{ other.name }}")
      site.build(["src/new.liquid"])
      check_like_full()
      removeFile(root / "src/new.liquid")
      site.build([], ["src/new.liquid"])
      check_like_full()

  test "a full build keeps nothing that earlier ones replaced":
    let site = open()
    check not site.build().failed
    let size = site.state.context.arena.strings.len
    for i in 1 .. 3: check not site.build().failed
    check site.state.context.arena.strings.len == size
    check not open().build().failed
    check_like_full()

  test "files that share a key are loaded together":
    content("shop.yaml", "name: shop\n")
    content("shop/list.yaml", "title: list\nnote-markdown:\n  text: '*x*'\n")
    write(root / "src/shop.liquid", "{{ shop.name }} {{ shop.list.title }} {{ shop.list.note-markdown.text }}")
    let site = open()
    check not site.build().failed
    check_like_full()
    content("shop.yaml", "name: renamed\n")
    check site.build(["content/shop.yaml"]) == 2
    check_like_full()
    content("shop/list.yaml", "title: other\nnote-markdown:\n  text: '*y*'\n")
    check site.build(["content/shop/list.yaml"]) == 2
    check_like_full()
    removeFile(root / "content/shop.yaml")
    site.build([], ["content/shop.yaml"])
    check_like_full()

  test "a change that was not reported is found by its time":
    let site = open()
    check not site.build().failed
    content("site.yaml", "name: unreported\nintro-markdown:\n  text: '*u*'\n")
    content("other.yaml", "name: reported\n")
    check site.build(["content/other.yaml"]) == 2
    check_like_full()

  proc rendered(site: Site): seq[string] = site.state.written_outputs.toSeq.sorted

  test "a script runs again, with the content that it changed loaded again":
    configure(after = "      - {script: count.js}\n")
    write(root / "scripts/count.js", "context.site.name = context.site.name + '!'")
    write(root / "src/main.css", "a {}")
    content("third.yaml", "name: third\n")
    setLastModificationTime(root / "content/third.yaml", getTime() - 10.seconds)
    var site = open()
    check not site.build().failed
    for reopen in [false, true, false]:
      if reopen: site = open()
      content("other.yaml", "name: changed" & $reopen & "\n")
      setLastModificationTime(root / "content/other.yaml", getTime() - 10.seconds)
      check site.build(["content/other.yaml"]) == 2     # and site.yaml, not third.yaml
      check page("index.html").startsWith("first! ")
      check site.rendered == @["about.html"]
      check_like_full()
      write(root / "src/main.css", "a { order: " & $reopen & " }")
      check site.build(["src/main.css"]) == 1
      check site.rendered == @["main.css"]
      check_like_full()
    content("site.yaml", "name: second\n")
    site.build(["content/site.yaml"])
    check page("index.html").startsWith("second! ")
    check site.rendered == @["index.html"]
    check_like_full()

  test "a page that shows what a script made follows it":
    configure(after = "      - {script: feed.js}\n      - {script: total.js}\n")
    write(root / "scripts/feed.js", "context.feed = context.posts.map((p) => p.title)")
    write(root / "scripts/total.js", "context.total = { posts: context.feed.length }")
    write(root / "src/feed.liquid", "{{ feed | join: ',' }}")
    write(root / "src/total.liquid", "{{ total.posts }}")
    content("posts.yaml", "- {title: one, body: a}\n- {title: two, body: b}\n")
    setLastModificationTime(root / "content/posts.yaml", getTime() - 10.seconds)
    let site = open()
    check not site.build().failed
    content("posts.yaml", "- {title: one, body: new}\n- {title: two, body: b}\n")
    site.build(["content/posts.yaml"])
    check site.rendered.len == 0
    content("posts.yaml", "- {title: edited, body: new}\n- {title: two, body: b}\n")
    site.build(["content/posts.yaml"])
    check site.rendered == @["feed.html"]
    check page("feed.html") == "edited,two"
    check_like_full()
    content("posts.yaml", "- {title: edited}\n- {title: two}\n- {title: three}\n")
    site.build(["content/posts.yaml"])
    check site.rendered == @["feed.html", "total.html"]
    check_like_full()

  test "the time, written by a script, reaches the pages that show it":
    configure(after = "      - {script: time.js}\n")
    write(root / "scripts/time.js", "context.built = { ms: Date.now(), by: 'acc' }")
    write(root / "src/time.liquid", "{{ built.ms }}")
    write(root / "src/by.liquid", "{{ built.by }}")
    write(root / "src/main.css", "a {}")
    let site = open()
    check not site.build().failed
    let before = page("time.html")
    sleep(5)
    write(root / "src/main.css", "b {}")
    check site.build(["src/main.css"]) == 0
    check page("time.html") != before
    check site.rendered == @["main.css", "time.html"]

  test "a script does not find what it made in the build before":
    configure(after = "      - {script: add.js}\n")
    write(root / "scripts/add.js", """
      context.list ??= [];
      context.list.push(context.other.name, Object.keys(context).sort().join());""")
    write(root / "src/list.liquid", "{{ list | join: ' ' }}")
    let site = open()
    check not site.build().failed
    for i in 1 .. 2:
      content("other.yaml", "name: other" & $i & "\n")
      site.build(["content/other.yaml"])
      check_like_full()

  test "what a script no longer writes is gone":
    configure(after = "      - {script: maybe.js}\n")
    write(root / "scripts/maybe.js", "if (context.other.name == 'other') { context.extra = 'x'; context.site.more = 'y' }")
    write(root / "src/extra.liquid", "[{{ extra }}{{ site.more }}]")
    let site = open()
    check not site.build().failed
    check page("extra.html") == "[xy]"
    for name in ["none", "other"]:
      content("other.yaml", "name: " & name & "\n")
      site.build(["content/other.yaml"])
      check_like_full()

  test "a route over what a script made follows it":
    configure(after = "      - {script: tags.js}\n")
    write(root / "scripts/tags.js", "context.tags = context.other.name.split(' ').map((slug) => ({ slug }))")
    write(root / "src/tags/{tags[slug]}.liquid", "{{ item.slug }}")
    write(root / "src/main.css", "a {}")
    content("other.yaml", "name: a b\n")
    setLastModificationTime(root / "content/other.yaml", getTime() - 10.seconds)
    let site = open()
    check not site.build().failed
    for name in ["a b c", "c", "d c"]:
      content("other.yaml", "name: " & name & "\n")
      site.build(["content/other.yaml"])
      check_like_full()

  test "Markdown is converted once, also in what a script changed":
    configure(after = "      - {script: note.js}\n")
    write(root / "scripts/note.js", "context.other.seen = context.other['body-markdown'].text")
    write(root / "src/seen.liquid", "{{ other.seen }}")
    let site = open()
    check not site.build().failed
    for i in 1 .. 2:
      content("site.yaml", "name: n" & $i & "\nintro-markdown:\n  text: '*" & $i & "*'\n")
      site.build(["content/site.yaml"])
      check_like_full()

  test "an edit renders the pages that read it, not those with other Markdown":
    write(root / "src/posts/{posts[slug]}.liquid", "{{ item.body-markdown.text }}")
    proc posts(second: string): string =
      "- slug: a\n  body-markdown:\n    text: '*a*'\n- slug: b\n  body-markdown:\n    text: '*" & second & "*'\n"
    content("posts.yaml", posts("b"))
    setLastModificationTime(root / "content/posts.yaml", getTime() - 10.seconds)
    let site = open()
    check not site.build().failed
    content("posts.yaml", posts("new"))
    site.build(["content/posts.yaml"])
    check site.rendered == @["posts/b.html"]
    check_like_full()
    site.build(["content/posts.yaml"])                  # saved, with no change
    check site.rendered.len == 0
    # The same when the content is loaded where the pages are rendered.
    removeDir(root / "src/posts")
    write(root / "src/a.liquid", "{{ posts[0].body-markdown.text }}")
    write(root / "src/b.liquid", "{{ posts[1].body-markdown.text }}")
    write(root / "acc.yaml", (config_source % ["", ""]).replace("  - name: render\n    steps:\n", "")
      .replace("[load, render]", "[load]"))
    let one = open()
    check not one.build().failed
    content("posts.yaml", posts("newer"))
    one.build(["content/posts.yaml"])
    check one.rendered == @["b.html"]

  # A static page's item is the content at its path, or the whole context. The
  # templates below read `item.site.name`, which is the site's name in the whole
  # context and the page's own in its content: a read that is found either way,
  # so only the page's lookup of its path can make it stale when that flips.
  test "a static page follows the content at its own path":
    write(root / "src/guide.liquid", "{{ item.site.name }}")
    write(root / "src/help/terms.mustache", "{{item.site.name}}")
    var site = open()
    check not site.build().failed
    check page("guide.html") == "first" and page("help/terms.html") == "first"
    for reopen in [false, true]:
      if reopen: site = open()
      # Its own content appears.
      content("guide.yaml", "site: {name: own" & $reopen & "}\n")
      content("help/terms.yaml", "site: {name: terms" & $reopen & "}\n")
      site.build(["content/guide.yaml", "content/help/terms.yaml"])
      check page("guide.html") == "own" & $reopen
      check page("help/terms.html") == "terms" & $reopen
      check_like_full()
      # It changes.
      content("guide.yaml", "site: {name: changed" & $reopen & "}\n")
      check site.build(["content/guide.yaml"]) == 1
      check site.rendered == @["guide.html"]
      check page("guide.html") == "changed" & $reopen
      check_like_full()
      # Other content changes, and the page has nothing of it. Nor is what
      # stood for the page's missing content written again.
      proc entry(): string =
        let ctx = site.state.context
        ctx.arena.getStr(ctx.arena.objGet(ctx.partials, "@content:guide"))
      let before = entry()
      for i in 1 .. 2:
        content("other.yaml", "name: other" & $reopen & $i & "\n")
        site.build(["content/other.yaml"])
        check "guide.html" notin site.rendered
        check "help/terms.html" notin site.rendered
        check entry() == before
      check_like_full()
      # It goes away.
      removeFile(root / "content/guide.yaml")
      removeFile(root / "content/help/terms.yaml")
      site.build([], ["content/guide.yaml", "content/help/terms.yaml"])
      check page("guide.html") == "first" and page("help/terms.html") == "first"
      check_like_full()

  test "a dotted, dashed or doubled name reads the key its content file loads at":
    write(root / "src/version-1.2.liquid", "{{ item.site.name }}")
    write(root / "src/legal/return-policy.html.liquid", "{{ item.site.name }}")
    content("version-1.2.yaml", "site: {name: dotted}\n")
    content("legal/return-policy.yaml", "site: {name: doubled}\n")
    check not open().build().failed
    check page("version-1.2.html") == "dotted"
    check page("legal/return-policy.html") == "doubled"

  test "a list at a static page's path is not its content":
    write(root / "src/guide.liquid", "{{ item.site.name }}")
    let site = open()
    check not site.build().failed
    content("guide.yaml", "- site: {name: listed}\n")
    site.build(["content/guide.yaml"])
    check page("guide.html") == "first"
    check_like_full()
    content("guide.yaml", "site: {name: mapped}\n")
    site.build(["content/guide.yaml"])
    check page("guide.html") == "mapped"
    check_like_full()

  # Looping over items reads nothing of the directory itself, so only the
  # page's own listing of the entries can make it stale when one comes or goes.
  test "an index page follows the entries of its directory":
    write(root / "src/posts/index.liquid", "{% for p in items %}{{ p.title }},{% endfor %}")
    write(root / "src/brands/index.mustache", "{{#items}}{{title}},{{/items}}")
    write(root / "src/tools/index.liquid", "{% for t in items %}{{ t.title }},{% endfor %}")
    for name in ["posts/b.yaml", "posts/d.yaml", "brands/b.yaml"]:
      content(name, "title: " & name[^6] & "\n")
      setLastModificationTime(root / "content" / name, getTime() - 10.seconds)
    var site = open()
    check not site.build().failed
    check page("posts/index.html") == "b,d,"
    check page("brands/index.html") == "b,"
    for reopen in [false, true]:
      if reopen: site = open()
      let mark = if reopen: "R" else: "S"
      # An entry is added, which sorts in between.
      content("posts/c" & mark & ".yaml", "title: c" & mark & "\n")
      content("brands/a" & mark & ".yaml", "title: a" & mark & "\n")
      site.build(["content/posts/c" & mark & ".yaml", "content/brands/a" & mark & ".yaml"])
      check page("brands/index.html").startsWith("a" & mark & ",")
      check_like_full()
      # One changes.
      content("posts/b.yaml", "title: b" & mark & "\n")
      check site.build(["content/posts/b.yaml"]) == 1
      check site.rendered == @["posts/index.html"]
      check page("posts/index.html").startsWith("b" & mark & ",")
      check_like_full()
      # Its own content is not an entry.
      content("posts/index.yaml", "title: all\n")
      site.build(["content/posts/index.yaml"])
      check "all" notin page("posts/index.html")
      check_like_full()
      removeFile(root / "content/posts/index.yaml")
      site.build([], ["content/posts/index.yaml"])
      check_like_full()
      # One is removed.
      removeFile(root / "content/posts/c" & mark & ".yaml")
      removeFile(root / "content/brands/a" & mark & ".yaml")
      site.build([], ["content/posts/c" & mark & ".yaml", "content/brands/a" & mark & ".yaml"])
      check page("brands/index.html") == "b,"
      check "c" & mark notin page("posts/index.html")
      check_like_full()
    # A directory that had no content at all.
    check page("tools/index.html") == ""
    content("tools/saw.yaml", "title: saw\n")
    site.build(["content/tools/saw.yaml"])
    check page("tools/index.html") == "saw,"
    check_like_full()

  test "a partial change renders the pages that use it, also nested or by a variable":
    write(root / "src/partials/head.html", "<h>{{ site.name }}</h>{% include 'partials/inner.html' %}")
    write(root / "src/partials/inner.html", "[i]")
    write(root / "src/partials/side.html", "(s)")
    write(root / "src/index.liquid", "{% include 'partials/head.html' %} {{ site.name }}")
    write(root / "src/about.liquid", "{% assign p = 'partials/side.html' %}{% include p %} {{ other.name }}")
    write(root / "src/plain.liquid", "plain{% include 'partials/later.html' %}")
    for file in walkDirRec(root / "src"):
      setLastModificationTime(file, getTime() - 10.seconds)
    proc rendered(site: Site): seq[string] = site.state.written_outputs.toSeq.sorted
    var site = open()
    check not site.build().failed
    # A nested partial: only the page that includes the one that includes it.
    write(root / "src/partials/inner.html", "[i2]")
    site.build(["src/partials/inner.html"])
    check site.rendered == @["index.html"]
    check page("index.html") == "<h>first</h>[i2] first"
    check_like_full()
    # A partial named by a variable.
    write(root / "src/partials/side.html", "(s2)")
    site.build(["src/partials/side.html"])
    check site.rendered == @["about.html"]
    check_like_full()
    # One that was missing appears, from a site opened from the cache.
    site = open()
    write(root / "src/partials/later.html", "!")
    site.build(["src/partials/later.html"])
    check site.rendered == @["plain.html"]
    check page("plain.html") == "plain!"
    check_like_full()
    # And goes.
    removeFile(root / "src/partials/later.html")
    site.build([], ["src/partials/later.html"])
    check site.rendered == @["plain.html"]
    check_like_full()
    # A partial no page uses renders nothing.
    write(root / "src/partials/unused.html", "u")
    site.build(["src/partials/unused.html"])
    check site.rendered.len == 0
    check_like_full()


  test "only the assets that changed are copied":
    write(root / "src/a.css", "a")
    write(root / "src/b.css", "b")
    write(root / "src/gone.css", "g")
    for file in walkDirRec(root / "src"):
      setLastModificationTime(file, getTime() - 10.seconds)
    var site = open()
    check not site.build().failed
    write(root / "src/a.css", "a2")
    write(root / "src/new.css", "n")
    removeFile(root / "src/gone.css")
    site = open()
    site.build(["src/a.css", "src/new.css"], ["src/gone.css"])
    check site.state.written_outputs.toSeq.sorted == @["a.css", "new.css"]
    check site.state.removed_outputs == @["gone.css"]
    check readFile(root / "public/a.css") == "a2"
    check not fileExists(root / "public/gone.css")
    check_like_full()
    # The next build still knows every asset, though this one looked at two.
    write(root / "src/b.css", "b2")
    site.build(["src/b.css"])
    check site.state.written_outputs.toSeq == @["b.css"]
    check site.state.removed_outputs.len == 0
    check_like_full()

  test "everything is loaded when a script runs before the Markdown or after a page":
    write(root / "scripts/count.js", "context.site.name = context.site.name + '!'")
    content("third.yaml", "name: third\n")
    setLastModificationTime(root / "content/third.yaml", getTime() - 10.seconds)
    let usual = config_source % ["", ""]
    for at in ["      - {module: '@markdown'}\n", "      - {module: '@mustache', glob: '**/*.mustache'}\n"]:
      write(root / "acc.yaml", usual.replace(at, "      - {script: count.js}\n" & at))
      let site = open()
      check not site.build().failed
      content("other.yaml", "name: changed\n")
      check site.build(["content/other.yaml"]) == 3

  test "a build after one in which a script failed":
    configure(after = "      - {script: feed.js}\n      - {script: check.js}\n")
    write(root / "scripts/feed.js", "context.feed = context.other.name + '!'; context.site.name += '?'")
    write(root / "scripts/check.js", "if (context.other.name == 'bad') throw Error('no')")
    write(root / "src/feed.liquid", "{{ feed }} {{ site.name }}")
    let site = open()
    check not site.build().failed
    content("other.yaml", "name: bad\n")
    check accelerate.build(site, ["content/other.yaml"]).failed
    content("other.yaml", "name: good\n")
    site.build(["content/other.yaml"])
    check page("feed.html") == "good! first?"
    check_like_full()

  test "everything is loaded after a command, which can have written it":
    configure(before = "      - {command: \"cp made.txt content/made.yaml\"}\n")
    write(root / "made.txt", "name: one\n")
    write(root / "src/made.liquid", "{{ made.name }}")
    let site = open()
    check not site.build().failed
    content("other.yaml", "name: changed\n")
    check site.build(["content/other.yaml"]) == 3

  test "everything is loaded after a build that failed":
    let site = open()
    check not site.build().failed
    content("site.yaml", "name: [broken\n")
    check accelerate.build(site, ["content/site.yaml"]).failed
    content("site.yaml", "name: mended\nintro-markdown:\n  text: '*m*'\n")
    check site.build(["content/site.yaml"]) == 2
    check_like_full()

  for scripts in [false, true]:
    test "random changes give the pages of a full build" & (if scripts: ", with scripts" else: ""):
      write(root / "src/posts/{posts[slug]}.liquid", "{{ item.title }} {{ item.text-markdown.body }} {{ site.name }}")
      write(root / "src/list.liquid", "{% for p in posts %}{{ p.title }},{% endfor %}{{ a.n }}{{ a.b.n }}{{ a.b.c.n }}{{ a.b.c.x-markdown.t }}")
      var random = initRand(20261220)
      if scripts:
        configure(after = "      - {script: one.js}\n      - {script: two.js}\n")
        write(root / "scripts/one.js", """
          context.titles = context.posts.map((p) => p.title);
          if (context.a?.n % 2) context.a.n = "odd";
          if (context.a?.b) context.a.b.extra = context.posts.length;
          if (context.posts.length > 2) context.many = { first: context.posts[0] };""")
        write(root / "scripts/two.js", """
          context.titles.push(context.many?.first.slug ?? "few");
          context.posts = context.posts.concat({ slug: "last", title: context.titles.length });
          context.seen = (context.seen ?? 0) + 1;""")
        write(root / "src/made.liquid", "{{ titles | join: ',' }} {{ many.first.title }} {{ seen }}")
        write(root / "src/extra.liquid", "{{ a.b.extra }} {{ a.n }}")
        write(root / "src/whole.mustache", "{{#titles}}{{.}} {{/titles}}{{a.b.c.n}}")
      proc posts(): string =
        for i in 0 .. random.rand(4):
          result.add("- slug: p" & $i & "\n  title: t" & $random.rand(9) &
            "\n  text-markdown:\n    body: '*" & $random.rand(9) & "*'\n")
      content("posts.yaml", posts())
      let names = ["a.yaml", "a/b.yaml", "a/b/c.yaml"]
      var site = open()
      check not site.build().failed
      for round in 1 .. 60:
        var changed, removed: seq[string]
        for name in names:
          if random.rand(2) == 0:
            let path = "content/" & name
            if fileExists(root / path) and random.rand(2) == 0:
              removeFile(root / path)
              removed.add(path)
            else:
              content(name, "n: " & $random.rand(99) & "\nx-markdown:\n  t: '*" & $random.rand(99) & "*'\n")
              changed.add(path)
        if random.rand(1) == 0:
          content("posts.yaml", posts())
          changed.add("content/posts.yaml")
        if random.rand(3) == 0: site = open()
        checkpoint "round " & $round & ": " & changed.join(" ") & " -- " & removed.join(" ")
        site.build(changed, removed)
        check_like_full()

  test "no value's history names one value twice, after rebuilds in a row":
    proc histories_end(site: Site) =
      ## Every node reachable from the root: its history ends, without a node
      ## in it twice.
      let ctx = site.state.context
      proc walk(node: NodeId) =
        var seen: seq[NodeId]
        for value in ctx.arena.valueHistory(node):
          check value notin seen
          if value in seen: return
          seen.add(value)
        case ctx.arena.kind(node)
        of nkObject:
          for _, child in ctx.arena.objPairs(node): walk(child)
        of nkArray:
          for child in ctx.arena.arrItems(node): walk(child)
        else: discard
      ctx.untracked: walk(ctx.root)
    let site = open()
    check not site.build().failed
    # Merged in place, then rebound for keys that differ, then for a kind, twice.
    for text in ["name: second\nintro-markdown:\n  text: '*one*'\n",
                 "name: second\ntagline: new\nintro-markdown:\n  text: '*one*'\n",
                 "name: [second]\nintro-markdown:\n  text: '*two*'\n",
                 "name: third\nintro-markdown:\n  text: '*two*'\n",
                 "name: third\nintro-markdown:\n  text: '*three*'\n"]:
      content("site.yaml", text)
      checkpoint text
      site.build(["content/site.yaml"])
      site.histories_end()
    content("site/extra.yaml", "a: 1\n")
    site.build(["content/site/extra.yaml"])
    site.histories_end()
    check_like_full()
