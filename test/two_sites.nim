## Two sites in one process, through the public API and built in turns. Whatever
## one of them leaves behind outside its own state shows up in the other.

import std/[algorithm, envvars, json, os, osproc, sequtils, strutils, tempfiles, unittest]

import accelerate
from accelerate/logger import nil

const config_source = """
manifest_version: v1
directories:
  src: src
  content: content
  destination: public
  work: .acc/work
  scripts: scripts
workflows:
  - name: build
    workflows: [load, render, production]
  - name: load
    env: ["SITE_NAME=$1"]
    steps:
      - module: "@yaml"
        glob: "**/*.{yaml,json}"
      - module: "@markdown"
      - script: describe.js
      - command: $2
  - name: render
    steps:
      - module: "@copy"
        glob: "**/*.css"
      - module: "@liquid"
      - module: "@mustache"
      - module: "@postprocess"
        script: mark.js
  - name: production
    if: "$$SITE_NAME = beta"
    steps:
      - command: $3
"""

proc sh(command: string): string =
  ## A command written for a shell, run by sh on every platform: acc starts
  ## a command on Windows without one, and Git for Windows has sh.
  "sh -c " & quoteShell(command)

proc yaml(text: string): string =
  ## `text` as a single-quoted YAML scalar.
  "'" & text.replace("'", "''") & "'"

proc shell(command: string) =
  let (output, code) = execCmdEx(command)
  doAssert code == 0, command & ": " & output

proc write(path, content: string) =
  createDir(path.parentDir)
  writeFile(path, content)

proc create_site(root, name: string) =
  write(root / "acc.yaml", config_source % [name,
    yaml(sh("echo $SITE_NAME > from_command.txt")), yaml(sh("echo yes > only_beta.txt"))])
  write(root / "content/site.yaml", "name: " & name & "\nintro-markdown:\n  text: '*" & name & "*'\n")
  write(root / "content/posts.yaml", "- slug: one-" & name & "\n- slug: two-" & name & "\n")
  write(root / "src/index.liquid", "<p>{{ site.name }}</p>{{ site.intro-markdown.text }}" &
    "<i>{{ described }}</i><b>{{ \"src/style.css\" | git_object_id }}</b>")
  write(root / "src/list.mustache", "{{#posts}}<a>{{slug}}</a>{{/posts}}")
  write(root / "src/posts/{posts[slug]}.liquid", "<p>{{ item.slug }}</p>")
  write(root / "src/style.css", "/* " & name & " */")
  write(root / "scripts/describe.js", "context.described = context.site.name + ' ' + " &
    "execOutput(" & $ %sh("echo $SITE_NAME") & ").output.trim()")
  write(root / "scripts/mark.js", "export default function (page) {" &
    "for (const p of page.select('p')) p.setAttr('class', context.site.name) }")
  shell("git -C " & root.quoteShell & " init -q")
  shell("git -C " & root.quoteShell & " add .")
  shell("git -C " & root.quoteShell & " -c user.email=t@t -c user.name=t commit -qm site")

proc open(root: string, log: LogHandler = nil): Site =
  open_site(root, SiteOptions(on_log: log))

proc passes(built: BuildResult): BuildResult {.discardable.} =
  checkpoint built.message
  check not built.failed
  built

proc sha(root: string): string =
  execCmdEx("git -C " & root.quoteShell & " rev-parse HEAD:src/style.css").output[0 ..< 7]

proc check_output(root, name: string) =
  let index = readFile(root / "public/index.html")
  check index == "<p class=\"$1\">$1</p><p class=\"$1\"><em>$1</em></p>\n<i>$1 $1</i><b>$2</b>" %
    [name, root.sha]
  check readFile(root / "public/list.html") == "<a>one-$1</a><a>two-$1</a>" % name
  for page in ["one-", "two-"]:
    check readFile(root / "public/posts" / (page & name & ".html")) ==
      "<p class=\"$1\">$2$1</p>" % [name, page]
  check toSeq(walkDir(root / "public/posts")).len == 2
  check readFile(root / "from_command.txt").strip == name
  check fileExists(root / "only_beta.txt") == (name == "beta")
  check readFile(root / "public/style.css") == "/* " & name & " */"

proc clear(root: string) =
  removeDir(root / "public")
  removeFile(root / "from_command.txt")
  removeFile(root / "only_beta.txt")

proc output(root: string): seq[(string, string)] =
  ## Every file in the output directory, with its content.
  for path in walkDirRec(root / "public"):
    result.add (path.relativePath(root / "public"), readFile(path))
  result.sort()

proc from_nothing(root: string): seq[(string, string)] =
  ## What the site as it is now gives when it is built for the first time.
  let site = open_site(root, SiteOptions(destination: "fresh/public", work: "fresh/work"))
  defer: site.close()
  site.build().passes
  result = output(root / "fresh")
  removeDir(root / "fresh")

suite "Two sites in one process":
  setup:
    let
      dir = createTempDir("acc_two_sites", "").expandFilename
      a = dir / "a"
      b = dir / "b"
    create_site(a, "alpha")
    create_site(b, "beta")
    let
      alpha = open(a)
      beta = open(b)

  teardown:
    removeDir(dir)

  test "built in turns, in any order, each gives its own pages":
    for round in 0 .. 2:
      for site in (if round == 1: [beta, alpha] else: [alpha, beta]):
        site.directories.root.clear
        site.build().passes
      check_output(a, "alpha")
      check_output(b, "beta")

  test "the process is left as it was":
    let before = getCurrentDir()
    alpha.build().passes
    check not existsEnv("SITE_NAME")
    check getCurrentDir() == before
    beta.build().passes
    check_output(b, "beta")

  test "a build lists what it wrote and removed":
    let built = alpha.build().passes
    check built.full
    check built.written.sorted == @["index.html", "list.html",
      "posts/one-alpha.html", "posts/two-alpha.html", "style.css"]
    check built.removed.len == 0
    removeFile(a / "src/list.mustache")
    write(a / "src/style.css", "/* new and longer */")
    let next = alpha.build(changed = ["src/style.css"],
                           removed = [a / "src/list.mustache"]).passes
    check not next.full
    check next.written == @["style.css"]
    check next.removed == @["list.html"]

  test "a selective build renders what changed in its own site only":
    alpha.build().passes
    beta.build().passes
    write(a / "content/posts.yaml", "- slug: one-alpha\n- slug: three-alpha\n")
    write(b / "public/index.html", "untouched")
    check beta.build(["src/posts/{posts[slug]}.liquid"]).passes.written.len == 2
    let built = alpha.build(["content/posts.yaml"]).passes
    check not built.full
    check built.removed == @["posts/two-alpha.html"]
    check fileExists(a / "public/posts/three-alpha.html")
    check readFile(b / "public/index.html") == "untouched"
    check fileExists(b / "public/posts/two-beta.html")

  test "a site opened again goes on where it was closed":
    alpha.build().passes
    alpha.close()
    write(a / "content/posts.yaml", "- slug: one-alpha\n")
    let again = open(a)
    let built = again.build(["content/posts.yaml"]).passes
    check not built.full
    check built.removed == @["posts/two-alpha.html"]
    check "index.html" notin built.written

  test "everything is built when a file can affect any page, and the result says so":
    alpha.build().passes
    let built = alpha.build(["scripts/mark.js"]).passes
    check built.full
    check "mark.js" in built.full_reason
    # Also when content was removed in the same change.
    removeFile(a / "content/posts.yaml")
    let next = alpha.build(["scripts/mark.js"], ["content/posts.yaml"]).passes
    check next.removed.sorted == @["posts/one-alpha.html", "posts/two-alpha.html"]
    check output(a) == from_nothing(a)

  test "a failed build stops neither the other site nor the next build":
    write(a / "src/broken.liquid", "{{ 'no/such/file' | git_object_id }}")
    write(a / "scripts/describe.js", "throw new Error('no')")
    for round in 0 .. 1:
      let built = alpha.build()
      check built.failures.len == 1
      check built.failures[0].step == "describe.js"
      check built.failures[0].page == ""
      check "no" in built.message
      b.clear
      beta.build().passes
      check_output(b, "beta")
    # Past the script, so now a page is what fails.
    write(a / "scripts/describe.js", "context.described = 'alpha alpha'")
    let built = alpha.build()
    check built.failures.len == 1
    check built.failures[0].step == "@liquid"
    check built.failures[0].page == "broken.html"
    check "no/such/file" in built.failures[0].message
    check "index.html" in built.written
    b.clear
    beta.build().passes
    check_output(b, "beta")
    removeFile(a / "src/broken.liquid")
    a.clear
    alpha.build().passes
    check_output(a, "alpha")

  test "what a failed build has not done is done by the next":
    # Every place a build can stop, with the same changes before it and
    # nothing but the repair after it. A script stops on the flag in
    # content/flag.yaml, since a change to the script itself builds everything.
    for (breakage, script) in {"content/zz.yaml": "", "src/broken.liquid": "",
        "scripts/describe.js": "", "scripts/mark.js": "",
        "content/flag.yaml": "describe.js", "content/flag.json": "mark.js"}:
      let a = dir / breakage.extractFilename
      checkpoint breakage
      create_site(a, "alpha")
      write(a / "src/about.liquid", "{{ site.name }}")
      if script != "":
        write(a / "scripts" / script, readFile(a / "scripts" / script).multiReplace(
          ("context.described", "if (context.flag?.fail) throw Error(1); context.described"),
          ("(page) {", "(page) { if (context.flag?.fail) throw Error(1); ")))
      let site = open(a)
      site.build().passes
      let
        repaired = if fileExists(a / breakage): readFile(a / breakage) else: ""
        broken = if "flag" in breakage: "{\"fail\": true}"
                 elif breakage.endsWith(".yaml"): "a: ["
                 else: "{{ '' | git_object_id }}"

      write(a / "content/site.yaml", "name: omega\nintro-markdown:\n  text: 'x'\n")
      write(a / "content/posts.yaml", "- slug: one-alpha\n- slug: three-alpha\n")
      removeFile(a / "src/about.liquid")
      write(a / "src/new.liquid", "{{ site.name }}")
      write(a / breakage, broken)
      let built = site.build(["content/site.yaml", "content/posts.yaml", "src/new.liquid",
                              breakage], ["src/about.liquid"])
      check built.failed
      beta.build().passes

      # One that fails again loses nothing either.
      check site.build([breakage]).failed
      if repaired == "":
        removeFile(a / breakage)
        check not site.build([], [breakage]).passes.full
      else:
        write(a / breakage, repaired)
        site.build([breakage]).passes
      check output(a) == from_nothing(a)
      check not fileExists(a / "public/about.html")
      check not fileExists(a / "public/posts/two-alpha.html")
      # And that is the end of it.
      check site.build([]).passes.written.len == 0

  test "and only that":
    alpha.build().passes
    write(a / "src/list.mustache", "{{#posts}}")
    check alpha.build(["src/list.mustache"]).failed
    write(a / "content/posts.yaml", "- slug: one-alpha\n- slug: two-alpha\n  x: 1\n")
    write(a / "src/list.mustache", "{{#posts}}{{slug}}{{/posts}}")
    let built = alpha.build(["src/list.mustache"]).passes
    check not built.full
    check built.written == @["list.html"]

  test "after a failed build, a site that is opened again builds everything":
    alpha.build().passes
    write(a / "content/posts.yaml", "- slug: one-alpha\n- slug: three-alpha\n")
    write(a / "src/broken.liquid", "{{ '' | git_object_id }}")
    check alpha.build(["content/posts.yaml", "src/broken.liquid"]).failed
    alpha.close()
    removeFile(a / "src/broken.liquid")
    let built = open(a).build([]).passes
    check built.full
    check built.full_reason == "no previous build to continue from"
    check fileExists(a / "public/posts/three-alpha.html")

  test "content changes are not narrowed on the caller's word alone":
    alpha.build().passes
    let vouched = SiteOptions(use_cache: false, trust_output: true)
    check not open_site(a, vouched).build(["src/index.liquid"]).passes.full
    let built = open_site(a, vouched).build(["content/site.yaml"]).passes
    check built.full
    check built.full_reason != ""

  test "a site's own variables and directory":
    let site = open_site(a, SiteOptions(env: @{"SITE_NAME": "x", "EXTRA": "y"},
                                        working_directory: "scripts"))
    write(a / "scripts/describe.js", "context.described = execOutput(" & $ %sh("echo $EXTRA") & ").output")
    site.build().passes
    check readFile(a / "scripts/from_command.txt").strip == "alpha"
    check "<i>y" in readFile(a / "public/index.html")
    check not existsEnv("EXTRA")

  test "nothing is printed or collected, and each handler gets its own site's entries":
    check logger.logger == nil
    var first, second: seq[string]
    let
      site = open(a, proc (entry: LogEntry) = first.add entry.message)
      other = open(b, proc (entry: LogEntry) = second.add entry.message)
    site.build().passes
    other.build().passes
    alpha.build().passes
    check first.count("Building...") == 1
    check second.count("Building...") == 1
    check logger.get_log_level() == lvlNone

  test "a config that is missing or wrong":
    expect SiteError: discard open_site(dir)
    write(dir / "acc.yaml", "manifest_version: v1\nworkflows: 3")
    expect SiteError: discard open_site(dir)

var failure: string

proc build_all(dir: string) {.thread.} =
  ## Opened, built and closed on this thread, which then owns the sites.
  proc expect_passed(built: BuildResult) =
    if built.failed: raise newException(ValueError, built.message)
  try:
    let sites = ["alpha", "beta"].mapIt(open_site(dir / it))
    for round in 0 .. 4:
      for site in sites: expect_passed site.build()
      for site in sites: expect_passed site.build(["content/site.yaml", "src/index.liquid"])
    # A script that never ends its recursion has the smaller stack of a
    # thread to do it in, and must still end as an error.
    write(dir / "alpha/scripts/describe.js", "function f(n) { return f(n + 1) + 1 }\nf(0)")
    let built = sites[0].build()
    if "stack" notin built.message:
      raise newException(ValueError, "endless recursion was not an error")
    expect_passed sites[1].build()
    for site in sites: site.close()
  except Exception as e:
    {.cast(gcsafe).}: failure = e.msg

suite "On a thread of its own":
  test "the host's other threads can go on working":
    let dir = createTempDir("acc_two_sites", "").expandFilename
    defer: removeDir(dir)
    for name in ["alpha", "beta"]: create_site(dir / name, name)
    var thread: Thread[string]
    createThread(thread, build_all, dir)
    var work = newJObject()
    while thread.running:
      work = %*{"busy": [work.len, {"nested": $work}]}
      if ($work).len > 100_000: work = newJObject()
    joinThread(thread)
    check failure == ""
    check_output(dir / "beta", "beta")
