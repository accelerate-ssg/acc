## Pages are held as strings while a build runs and written in one go when it is
## done, and the files they are made from are read once. These are the cases
## where that could show: steps that look at the
## files, paths two steps write to, failures, and selective builds.

import std/[importutils, json, options, os, sequtils, sets, strutils, tables, tempfiles, times, unittest]

import accelerate
import accelerate/config
import accelerate/state as state_module
import accelerate/action/run_workflow
import accelerate/output

privateAccess(Site)

const header = """
manifest_version: v1
directories:
  src: src
  content: content
  destination: public
  work: work
  scripts: scripts
"""

const build_steps = header & """
workflows:
  - name: build
    steps:
"""

const load = "      - {module: '@yaml', glob: '**/*.yaml'}\n"
const liquid = "      - {module: '@liquid', glob: '**/*.liquid'}\n"
const mustache = "      - {module: '@mustache', glob: '**/*.mustache'}\n"
const mark = "      - {module: '@postprocess', script: mark.js}\n"

proc sh(command: string): string =
  ## A command written for a shell, run by sh on every platform: acc starts
  ## a command on Windows without one, and Git for Windows has sh.
  "sh -c " & quoteShell(command)

proc yaml(text: string): string =
  ## `text` as a single-quoted YAML scalar.
  "'" & text.replace("'", "''") & "'"

proc command(text: string, more = ""): string =
  "      - {command: '" & text.replace("'", "''") & "'" & more & "}\n"

suite "Writing pages":
  setup:
    let root = createTempDir("acc_page_writes", "").expandFilename
    proc write(path, content: string) =
      createDir((root / path).parentDir)
      writeFile(root / path, content)
    proc page(name: string): string = readFile(root / "public" / name)
    proc open(steps: string, output = OutputRename): Site =
      write("acc.yaml", if steps.startsWith("manifest"): steps else: build_steps & steps)
      open_site(root, SiteOptions(output: output))
    write("content/site.yaml", "name: first\n")
    write("content/other.yaml", "name: other\n")
    write("src/index.liquid", "<p>{{ site.name }}</p>")
    write("src/about.liquid", "<p>{{ other.name }}</p>")
    write("scripts/mark.js",
      "export default page => page.selectFirst('p').setAttr('id', page.path)")

  teardown:
    removeDir(root)

  test "nothing is on disk until the workflows are done, and nothing is kept after":
    let site = open(load & liquid & mark)
    # What a build does, up to where it writes.
    site.state.source_files = @["index.liquid", "about.liquid"]
    site.state.render_filter.all = true
    site.state.runWorkflow(findWorkflow(site.state.config, "build"))
    check not fileExists(root / "public/index.html")
    check site.state.written_outputs.len == 0
    check site.state.pages["index.html"] == "<p id=\"/\">first</p>"
    site.state.write_pages()
    check page("index.html") == "<p id=\"/\">first</p>"
    check site.state.written_outputs.toSeq.len == 2

    check not site.build().failed
    check site.state.pages.len == 0
    check site.state.produced_outputs.len == 0

  test "a source file is read once, until a command or a script has run":
    write("src/parts/head.liquid", "old")
    write("src/index.liquid", "{% render 'head.liquid' %}")
    write("scripts/nothing.js", "")
    let
      site = open(load & liquid)
      state = site.state
      partials = %*{"glob": "**/*.liquid", "partial_directories": ["src/parts"]}
      render = Step(module: "@liquid", extraConfig: partials)
    state.source_files = @["index.liquid"]
    state.render_filter.all = true
    for step in [Step(command: "true"), Step(script: "nothing.js"),
                 Step(command: "false", onFailure: some("continue"))]:
      write("src/parts/head.liquid", "old")
      state.runWorkflow(Workflow(name: "one", steps: @[render]))
      write("src/parts/head.liquid", "new")
      state.runWorkflow(Workflow(name: "two", steps: @[render]))
      check state.pages["index.html"] == "old"
      state.runWorkflow(Workflow(name: "three", steps: @[step, render]))
      check state.pages["index.html"] == "new"
      state.source_texts.clear()

    write("public/page.html", "one")
    check state.read_source(root / "public/page.html") == "one"
    write("public/page.html", "two")
    check state.read_source(root / "public/page.html") == "two"
    check state.source_texts.len == 0

    check not site.build().failed
    check state.source_texts.len == 0

  test "after a command or a script only a file that changed is read again":
    write("scripts/nothing.js", "")
    write("scripts/change.js", "writeFile('content/site.yaml', 'name: by a script')")
    let
      state = open(load).state
      path = root / "content/site.yaml"
      # Whole seconds, which every file system can give back.
      before = fromUnix(1_600_000_000)
    setLastModificationTime(path, before)
    proc run(step: Step) = state.runWorkflow(Workflow(name: "one", steps: @[step]))
    check state.read_source(path) == "name: first\n"

    # Something only a second read would find: other text, same time and size.
    write("content/site.yaml", "name: FIRST\n")
    setLastModificationTime(path, before)
    for step in [Step(command: "true"), Step(script: "nothing.js")]:
      run(step)
      check state.read_source(path) == "name: first\n"

    # Same size, another time.
    run(Step(command: sh("printf 'name: third\\n' > content/site.yaml")))
    check state.read_source(path) == "name: third\n"
    # Same time, another size.
    setLastModificationTime(path, before)
    run(Step(command: "true"))
    check state.read_source(path) == "name: third\n"
    write("content/site.yaml", "name: the fourth\n")
    setLastModificationTime(path, before)
    check state.read_source(path) == "name: third\n"
    run(Step(command: "true"))
    check state.read_source(path) == "name: the fourth\n"

    run(Step(script: "change.js"))
    check state.read_source(path) == "name: by a script"

    run(Step(command: "rm content/site.yaml"))
    for attempt in 1 .. 2:
      expect IOError: discard state.read_source(path)
    write("content/site.yaml", "name: back\n")
    check state.read_source(path) == "name: back\n"

  test "what a command or a script writes is what the steps after it read":
    write("src/parts/head.liquid", "old head")
    write("src/index.liquid", "old")
    write("src/index.mustache", "old")
    write("scripts/mark.js", "old, and no JavaScript")
    write("scripts/change.js", """
      writeFile("content/site.yaml", "name: second");
      writeFile("src/index.liquid", "<p>{{ site.name }} {% render 'head.liquid' %}</p>");
      writeFile("scripts/mark.js", "export default page => page.selectFirst('p').setAttr('id', 'x')");
    """)
    let with_parts = liquid.replace("}", ", partial_directories: [src/parts]}")
    let built = open(load & with_parts & command(sh("echo new head > src/parts/head.liquid")) &
      "      - {script: change.js}\n" & load & with_parts & mark).build()
    check not built.failed
    check page("index.html") == "<p id=\"x\">second new head\n</p>"

  test "a command finds the pages rendered before it, and can change them":
    let site = open(load & liquid &
      command(sh("cat public/index.html > seen.txt && echo '<p>changed</p>' > public/index.html")) &
      mark)
    let built = site.build()
    check not built.failed
    check readFile(root / "seen.txt") == "<p>first</p>"
    check page("index.html") == "<p id=\"/\">changed</p>\n"
    check page("about.html") == "<p id=\"/about\">other</p>"
    check built.written.toHashSet == ["index.html", "about.html"].toHashSet
    check built.written.len == 2

  test "so does a script, and a page it deleted is not brought back":
    write("scripts/look.js", """
      context.seen = readFile("public/index.html") + execOutput("rm public/about.html").output""")
    write("src/seen.mustache", "{{ seen }}")
    let built = open(load & liquid & "      - {script: look.js}\n" & mustache).build()
    check not built.failed
    check page("seen.html") == "&lt;p&gt;first&lt;/p&gt;"
    check not fileExists(root / "public/about.html")

  test "a condition on a file sees the pages":
    let config = header & """
workflows:
  - name: build
    workflows: [render, after, never]
  - name: render
    steps:
      - {module: '@yaml', glob: '**/*.yaml'}
      - {module: '@liquid', glob: '**/*.liquid'}
  - name: after
    if: "-f public/index.html"
    steps: [{command: """ & yaml(sh("echo yes > after.txt")) & """}]
  - name: never
    if: "-f public/nothing.html"
    steps: [{command: """ & yaml(sh("echo yes > never.txt")) & """}]
"""
    check not open(config).build().failed
    check fileExists(root / "after.txt")
    check not fileExists(root / "never.txt")

  test "a later step can use a page as a partial":
    write("src/all.mustache", "{{ other.name }}")
    let
      first = "      - {module: '@mustache', glob: '**/*.mustache'}\n"
      second = "      - {module: '@liquid', glob: '**/*.liquid', partial_directories: [public]}\n"
    write("src/index.liquid", "{% render 'all.html' %}")
    check not open(load & first & second).build().failed
    check page("index.html") == "other"

  test "the last step to produce a path wins":
    write("src/index.html", "<p>asset</p>")
    write("src/index.mustache", "<p>mustache</p>")
    let copy = "      - {module: '@copy', glob: '*.html'}\n"
    for (steps, expected) in [
        (liquid & copy, "<p>asset</p>"),
        (copy & liquid, "<p>first</p>"),
        (liquid & mustache, "<p>mustache</p>"),
        (mustache & liquid, "<p>first</p>"),
        (liquid & command("true") & copy, "<p>asset</p>"),  # as long as the page
        (copy & liquid & mark, "<p id=\"/\">first</p>"),
        (liquid & copy & mark, "<p id=\"/\">asset</p>")]:
      checkpoint steps
      let site = open(load & steps)
      for round in 1 .. 2:
        let built = site.build()
        check not built.failed
        check page("index.html") == expected
        check built.written.count("index.html") == 1
        check "index.html" notin built.removed
      site.close()

  test "@copy deletes nothing that this build has rendered":
    # Its glob matches the templates too. After a command the page is on disk.
    for between in ["", command("true")]:
      let site = open(load & liquid & between & "      - {module: '@copy'}\n")
      for round in 1 .. 2:
        let built = site.build()
        check not built.failed
        check page("index.html") == "<p>first</p>"
        check built.removed.len == 0

  test "a failed build writes the pages that did render":
    write("src/bad.liquid", "{{ '' | git_object_id }}")
    let built = open(load & liquid & mark).build()
    check built.failed
    check built.failures.mapIt(it.page) == @["bad.html"]
    check page("index.html") == "<p>first</p>"
    check built.written.toHashSet == ["index.html", "about.html"].toHashSet

  test "a page that fails in @postprocess is written as it was rendered":
    write("src/about.liquid", "<b>no p</b>")
    let built = open(load & liquid & mark).build()
    check built.failures.mapIt(it.page) == @["about.html"]
    check page("about.html") == "<b>no p</b>"
    check page("index.html") == "<p id=\"/\">first</p>"
    check "about.html" in built.written

  test "a page that cannot be written fails the build, and is built by the next":
    for output in OutputMode:
      for (selective, after) in [(false, ""), (true, ""),
          # A step that may fail comes after, and is where the page is written.
          (false, command("true", ", on_failure: continue")),
          (true, command("true", ", on_failure: continue"))]:
        checkpoint $output & " " & $selective & after
        removeDir(root / "public")
        removeDir(root / "work")
        write("content/site.yaml", "name: first\n")
        let site = open(load & liquid & after, output)
        if selective:
          check not site.build().failed
          removeFile(root / "public/index.html")
        createDir(root / "public/index.html")
        write("content/site.yaml", "name: second\n")
        let built = if selective: site.build(["content/site.yaml"]) else: site.build()
        check built.failures.mapIt(it.page) == @["index.html"]
        check "index.html" in built.message
        check "index.html" notin built.written
        check ("about.html" in built.written) == not selective
        check not fileExists(root / "public.build-id")

        removeDir(root / "public/index.html")
        let again = site.build([])
        check not again.failed
        check again.full == not selective
        check "index.html" in again.written
        check page("index.html") == "<p>second</p>"
        check fileExists(root / "public.build-id")
        site.close()

  test "the manifest has what was written":
    let site = open(load & liquid & mark)
    check not site.build().failed
    let manifest = parseFile(root / "work/manifest.json")
    check manifest["rendered"].to(seq[string]).toHashSet ==
      ["index.html", "about.html"].toHashSet

  test "a selective build leaves the other pages alone":
    let site = open(load & liquid & mark)
    check not site.build().failed
    write("public/about.html", "not to be touched")
    write("content/site.yaml", "name: second\n")
    let built = site.build(["content/site.yaml"])
    check not built.full
    check built.written == @["index.html"]
    check page("index.html") == "<p id=\"/\">second</p>"
    check page("about.html") == "not to be touched"

