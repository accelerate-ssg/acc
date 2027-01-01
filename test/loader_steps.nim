## A build with more than one step that loads content, continuing from an
## earlier one, loads only the content that changed, and what it ends with is
## what a full build of the same files gives: the context and the pages. The
## steps load in their order, so a later step's file wins a key it shares with
## an earlier step's.

import std/[algorithm, importutils, json, os, sequtils, strutils, tables, tempfiles, times, unittest]

import accelerate
import accelerate/state as state_module
import accelerate/action/internal_functions/[step_helpers, yaml_loader]
import accelerate/portable_path

privateAccess(Site)

const config_source = """
manifest_version: v1
directories: {src: src, content: content, destination: public, work: work, scripts: scripts}
workflows:
  - name: build
    workflows: [load, render]
  - name: load
    steps:
$1  - name: render
    steps:
      - {module: '@liquid', glob: '**/*.liquid'}
$2"""

const
  both = "      - {module: '@yaml', glob: '**/*.yaml'}\n" &
         "      - {module: '@yaml', glob: '**/*.json'}\n"
  prefixed = "      - {module: '@yaml', glob: '**/*.yaml'}\n" &
             "      - {module: '@yaml', glob: '**/*.json', context_path_prefix: data}\n"

proc write(path, content: string) =
  createDir(path.parentDir)
  writeFile(path, content)

proc output_of(root: string): Table[string, string] =
  for file in walkDirRec(root / "public", relative = true):
    result[file] = readFile(root / "public" / file)

suite "several loader steps load only changed content":
  setup:
    let root = createTempDir("acc_loader_steps", "").expandFilename
    proc configure(steps: string, later = "") =
      write(root / "acc.yaml", config_source % [steps, later])
    proc content(name, text: string) =
      write(root / "content" / name, text)
    proc old(names: varargs[string]) =
      # The cache knows its time in whole seconds, and loads what may be newer.
      for name in names:
        setLastModificationTime(root / "content" / name, getTime() - 10.seconds)
    proc page(text: string) = write(root / "src/index.liquid", text)
    proc loaded(site: Site, changed: openArray[string],
                removed: openArray[string] = [], full = false): seq[string] =
      ## The keys of the content files the build loaded, sorted.
      # Wait out the clock tick the build starts in, as cached_content does.
      sleep(20)
      let built = accelerate.build(site, changed, removed)
      checkpoint built.message
      check not built.failed
      check not built.full
      check site.state.loads_changes_only == not full
      site.state.loaded_keys.mapIt(it.join(".")).sorted
    proc check_like_full(site: Site, pages = true) =
      ## Compare with a site that has only ever seen the files as they are now.
      let fresh = createTempDir("acc_loader_steps_fresh", "").expandFilename
      defer: removeDir(fresh)
      for part in ["content", "src", "scripts"]:
        if dirExists(root / part): copyDir(root / part, fresh / part)
      copyFile(root / "acc.yaml", fresh / "acc.yaml")
      let cold = open_site(fresh)
      let built = cold.build()
      checkpoint built.message
      check not built.failed
      check site.context == cold.context
      if pages: check output_of(root) == output_of(fresh)
    createDir(root / "src")

  teardown:
    removeDir(root)

  test "an edit to a file of either step loads that file, with each step's prefix":
    configure(prefixed)
    content("p.yaml", "x: 1\n")
    content("q/r.yaml", "x: 2\n")
    content("s.json", """{"x": 3}""")
    content("t/u.json", """{"x": 4}""")
    old("p.yaml", "q/r.yaml", "s.json", "t/u.json")
    page("{{ p.x }} {{ q.r.x }} {{ data.s.x }} {{ data.t.u.x }}")
    let site = open_site(root)
    check not site.build().failed
    check readFile(root / "public/index.html") == "1 2 3 4"

    content("p.yaml", "x: 5\n")
    check site.loaded(["content/p.yaml"]) == @["p"]
    site.check_like_full
    content("t/u.json", """{"x": 6}""")
    check site.loaded(["content/t/u.json"]) == @["data.t.u"]
    site.check_like_full
    check readFile(root / "public/index.html") == "5 2 3 6"

    # And from the cache, as a new process starts.
    old("p.yaml", "t/u.json")
    content("s.json", """{"x": 7}""")
    let again = open_site(root)
    check again.loaded(["content/s.json"]) == @["data.s"]
    again.check_like_full
    content("q/r.yaml", "x: 8\n")
    check again.loaded(["content/q/r.yaml"]) == @["q.r"]
    again.check_like_full
    check readFile(root / "public/index.html") == "5 8 7 6"

  test "a file below another step's file, edited in turn":
    configure(both)
    content("a/b.yaml", "y: 1\nz: 1\n")
    content("a.json", """{"x": 1, "b": {"z": 2}}""")
    old("a/b.yaml", "a.json")
    page("{{ a.x }} {{ a.b.y }} {{ a.b.z }}")
    let site = open_site(root)
    check not site.build().failed
    check readFile(root / "public/index.html") == "1  2"

    content("a.json", """{"x": 3, "b": {"z": 4}}""")
    check site.loaded(["content/a.json"]) == @["a", "a.b"]
    site.check_like_full
    content("a/b.yaml", "y: 5\nz: 5\n")
    check site.loaded(["content/a/b.yaml"]) == @["a", "a.b"]
    site.check_like_full
    check readFile(root / "public/index.html") == "3  4"

  test "a file above another step's file, edited in turn":
    configure(both)
    content("a.yaml", "x: 1\nb: {z: 1}\n")
    content("a/b.json", """{"y": 1, "z": 2}""")
    old("a.yaml", "a/b.json")
    page("{{ a.x }} {{ a.b.y }} {{ a.b.z }}")
    let site = open_site(root)
    check not site.build().failed
    check readFile(root / "public/index.html") == "1 1 2"

    content("a/b.json", """{"y": 3, "z": 4}""")
    check site.loaded(["content/a/b.json"]) == @["a", "a.b"]
    site.check_like_full
    content("a.yaml", "x: 5\nb: {z: 5}\n")
    check site.loaded(["content/a.yaml"]) == @["a", "a.b"]
    site.check_like_full
    check readFile(root / "public/index.html") == "5 3 4"

  test "a file added and a file removed, in either step":
    configure(prefixed)
    content("p.yaml", "x: 1\n")
    content("s.json", """{"x": 2}""")
    old("p.yaml", "s.json")
    page("{% for e in data %}{{ e[0] }} {% endfor %}/ {{ p.x }} {{ q.x }}")
    let site = open_site(root)
    check not site.build().failed

    content("t.json", """{"x": 3}""")
    check site.loaded(["content/t.json"]) == @["data.t"]
    site.check_like_full
    content("q.yaml", "x: 4\n")
    check site.loaded(["content/q.yaml"]) == @["q"]
    site.check_like_full
    removeFile(root / "content/s.json")
    check site.loaded([], ["content/s.json"]).len == 0
    site.check_like_full
    # From the cache, as a new process: the keys were recorded with it.
    removeFile(root / "content/p.yaml")
    old("t.json", "q.yaml")
    let again = open_site(root)
    check again.loaded([], ["content/p.yaml"]).len == 0
    again.check_like_full
    check readFile(root / "public/index.html") == "t /  4"

  test "@markdown and a script after both steps":
    configure(both & "      - {module: '@markdown', path_contains: '-markdown'}\n      - {script: shout.js}\n")
    write(root / "scripts/shout.js", "context.a.x = context.a.x + '!'")
    content("a.yaml", "x: one\n")
    content("b.json", """{"text-markdown": "*two*"}""")
    old("a.yaml", "b.json")
    page("{{ a.x }} {{ b.text-markdown }}")
    let site = open_site(root)
    check not site.build().failed
    check readFile(root / "public/index.html") == "one! <p><em>two</em></p>\n"

    content("b.json", """{"text-markdown": "**three**"}""")
    check site.loaded(["content/b.json"]) == @["a", "b"]
    site.check_like_full
    content("a.yaml", "x: four\n")
    check site.loaded(["content/a.yaml"]) == @["a"]
    site.check_like_full
    check readFile(root / "public/index.html") == "four! <p><strong>three</strong></p>\n"

  test "a script between the steps loads everything":
    # It may write a content file the later step loads, after the files to
    # load were chosen.
    configure("      - {module: '@yaml', glob: '**/*.yaml'}\n" &
              "      - {script: count.js}\n" &
              "      - {module: '@yaml', glob: '**/*.json'}\n")
    write(root / "scripts/count.js", "context.n = { seen: Object.keys(context).length }")
    content("a.yaml", "x: 1\n")
    content("n.json", """{"later": 2}""")
    old("a.yaml", "n.json")
    page("{{ n.seen }} {{ n.later }} {{ a.x }}")
    let site = open_site(root)
    check not site.build().failed
    check readFile(root / "public/index.html") == " 2 1"

    content("a.yaml", "x: 3\n")
    check site.loaded(["content/a.yaml"], full = true) == @["a", "n"]
    site.check_like_full
    content("n.json", """{"later": 4}""")
    check site.loaded(["content/n.json"], full = true) == @["a", "n"]
    site.check_like_full
    check readFile(root / "public/index.html") == " 4 3"

  test "steps in two workflows, one after the other":
    write(root / "acc.yaml", """
manifest_version: v1
directories: {src: src, content: content, destination: public, work: work}
workflows:
  - name: build
    workflows: [first, second, render]
  - name: first
    steps:
      - {module: '@yaml', glob: '**/*.yaml'}
  - name: second
    steps:
      - {module: '@yaml', glob: '**/*.json'}
  - name: render
    steps:
      - {module: '@liquid', glob: '**/*.liquid'}
""")
    content("a.yaml", "x: 1\n")
    content("b.json", """{"x": 2}""")
    old("a.yaml", "b.json")
    page("{{ a.x }} {{ b.x }}")
    let site = open_site(root)
    check not site.build().failed
    content("b.json", """{"x": 3}""")
    check site.loaded(["content/b.json"]) == @["b"]
    site.check_like_full
    check readFile(root / "public/index.html") == "1 3"

  test "a command before the last step loads everything":
    # It may write a file the later step loads, after the files to load were
    # chosen.
    configure("      - {module: '@yaml', glob: '**/*.yaml'}\n" &
              "      - {command: 'echo made'}\n" &
              "      - {module: '@yaml', glob: '**/*.json'}\n")
    content("a.yaml", "x: 1\n")
    content("b.json", """{"x": 2}""")
    old("a.yaml", "b.json")
    page("{{ a.x }} {{ b.x }}")
    let site = open_site(root)
    check not site.build().failed
    content("a.yaml", "x: 3\n")
    check site.loaded(["content/a.yaml"], full = true) == @["a", "b"]
    site.check_like_full

  test "a step after pages loads everything":
    # The values the pages read are brought up to date before the first page
    # step, and a later step's would be set aside with nothing to settle them.
    configure("      - {module: '@yaml', glob: '**/*.yaml'}\n",
              "  - name: after\n    steps:\n      - {module: '@yaml', glob: '**/*.json'}\n")
    write(root / "acc.yaml", readFile(root / "acc.yaml").replace(
      "workflows: [load, render]", "workflows: [load, render, after]"))
    content("a.yaml", "x: 1\n")
    content("b.json", """{"x": 2}""")
    old("a.yaml", "b.json")
    page("{{ a.x }} {{ b.x }}")
    let site = open_site(root)
    check not site.build().failed
    content("b.json", """{"x": 3}""")
    check site.loaded(["content/b.json"], full = true) == @["a", "b"]
    # Not the pages: the build before left b in the context, where the first
    # build renders before b is loaded. Loading everything does not forget it.
    site.check_like_full(pages = false)

  test "two steps that load the same file, each at its own key":
    configure("      - {module: '@yaml', glob: '**/*.yaml'}\n" &
              "      - {module: '@yaml', glob: 'p*.yaml', context_path_prefix: copy}\n")
    content("p.yaml", "x: 1\n")
    content("q.yaml", "x: 2\n")
    content("p2.yaml", "x: 9\n")
    old("p.yaml", "q.yaml", "p2.yaml")
    page("{{ p.x }} {{ copy.p.x }} {{ q.x }} {{ copy.p2.x }}")
    let site = open_site(root)
    check not site.build().failed
    check readFile(root / "public/index.html") == "1 1 2 9"
    content("p.yaml", "x: 3\n")
    check site.loaded(["content/p.yaml"]) == @["copy.p", "p"]
    site.check_like_full
    removeFile(root / "content/p.yaml")
    check site.loaded([], ["content/p.yaml"]).len == 0
    site.check_like_full
    check readFile(root / "public/index.html") == "  2 9"

  test "a rebuild matches each file against each step's glob once, to list it":
    configure(prefixed)
    for i in 0 ..< 60:
      content("items/i" & $i & ".json", """{"x": """ & $i & "}")
      old("items/i" & $i & ".json")
    content("p.yaml", "x: 1\n")
    old("p.yaml")
    page("{{ p.x }} {{ data.items.i3.x }}")
    let site = open_site(root)
    check not site.build().failed
    let before = content_globs_compiled
    var matched = content_glob_matches
    # As `acc build --using=mtime` asks, before it builds: read from what was
    # recorded when the files were bound, with no glob.
    let any_before = glob_matches
    check site.loaded_content.len == 61
    check glob_matches == any_before
    # Nothing changed: nothing is bound, and no file is matched more than once
    # per step.
    sleep(20)
    check not accelerate.build(site, []).failed
    check site.state.loaded_keys.len == 0
    check content_glob_matches - matched <= 61 * 2
    matched = content_glob_matches
    content("items/i3.json", """{"x": 99}""")
    check site.loaded(["content/items/i3.json"]) == @["data.items.i3"]
    check readFile(root / "public/index.html") == "1 99"
    # Each file once per step, to list them.
    check content_glob_matches - matched == 61 * 2
    # Once per step to list the files.
    check content_globs_compiled - before <= 2

  test "a removed file given by a path written another way is unloaded":
    configure(prefixed)
    content("p.yaml", "x: 1\n")
    content("s.json", """{"x": 2}""")
    content("t.json", """{"x": 3}""")
    old("p.yaml", "s.json", "t.json")
    page("{{ p.x }} {{ data.s.x }} {{ data.t.x }}")
    let site = open_site(root)
    check not site.build().failed
    removeFile(root / "content/s.json")
    check site.loaded([], [root & "/content/../content//s.json"]).len == 0
    site.check_like_full
    removeFile(root / "content/p.yaml")
    check site.loaded([], ["content/./p.yaml"]).len == 0
    site.check_like_full
    check readFile(root / "public/index.html") == "  3"

  test "unload finds a loaded file by a path written another way":
    # As a caller that does not normalize the path first, such as a watcher.
    configure(prefixed)
    content("p.yaml", "x: 1\n")
    content("s.json", """{"x": 2}""")
    old("p.yaml", "s.json")
    page("{{ p.x }} {{ data.s.x }}")
    let site = open_site(root)
    check not site.build().failed
    check root / "content/s.json" in site.loaded_content
    removeFile(root / "content/s.json")
    site.state.unload(root & "/content/../content//s.json")
    check root / "content/s.json" notin site.loaded_content
    check site.context == %*{"p": {"x": 1}, "data": {}}
