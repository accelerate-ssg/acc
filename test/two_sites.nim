## Two sites in one process, built in turns. Whatever one of them leaves
## behind outside its own state shows up in the other.
##
## @copy is not among the steps: it still works on the global state.

import std/[envvars, json, options, os, osproc, sequtils, strtabs, strutils, tempfiles, unittest]

import action/build
import change_set
import config
import global_state
import logger as logging
import plugins/[liquid_engine, mustache_engine, registry]

# Anything that still reaches for the one global site crashes here.
global_state.state = nil

registerEngine("liquid", liquid_engine.plugin)
registerEngine("mustache", mustache_engine.plugin)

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
        glob: "**/*.yaml"
      - module: "@markdown"
      - script: describe.js
      - command: "echo $$SITE_NAME > from_command.txt"
  - name: render
    steps:
      - module: "@liquid"
      - module: "@mustache"
      - module: "@postprocess"
        script: mark.js
  - name: production
    if: "$$SITE_NAME = beta"
    steps:
      - command: "echo yes > only_beta.txt"
"""

proc shell(command: string) =
  let (output, code) = execCmdEx(command)
  doAssert code == 0, command & ": " & output

proc write(path, content: string) =
  createDir(path.parentDir)
  writeFile(path, content)

proc create_site(root, name: string) =
  write(root / "content/site.yaml", "name: " & name & "\nintro-markdown:\n  text: '*" & name & "*'\n")
  write(root / "content/posts.yaml", "- slug: one-" & name & "\n- slug: two-" & name & "\n")
  write(root / "src/index.liquid", "<p>{{ site.name }}</p>{{ site.intro-markdown.text }}" &
    "<i>{{ described }}</i><b>{{ \"src/style.css\" | git_object_id }}</b>")
  write(root / "src/list.mustache", "{{#posts}}<a>{{slug}}</a>{{/posts}}")
  write(root / "src/posts/{posts[slug]}.liquid", "<p>{{ item.slug }}</p>")
  write(root / "src/style.css", "/* " & name & " */")
  write(root / "scripts/describe.js", "context.described = context.site.name + ' ' + " &
    "execOutput('echo $SITE_NAME').output.trim()")
  write(root / "scripts/mark.js", "export default function (page) {" &
    "for (const p of page.select('p')) p.setAttr('class', context.site.name) }")
  shell("git -C " & root.quoteShell & " init -q")
  shell("git -C " & root.quoteShell & " add .")
  shell("git -C " & root.quoteShell & " -c user.email=t@t -c user.name=t commit -qm site")

proc open_site(root, name: string): State =
  # The commands write where the site is, whatever directory this runs in.
  result = State(config: loadConfig(
    (config_source % name).replace("> ", "> " & root & "/")), context: newContextStore())
  result.config.directories.root = root
  for dir in [addr result.config.directories.src, addr result.config.directories.content,
              addr result.config.directories.destination, addr result.config.directories.work,
              addr result.config.directories.scripts]:
    dir[] = root / dir[]
  applyEngineGlobs(result.config)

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

proc clear(root: string) =
  removeDir(root / "public")
  removeFile(root / "from_command.txt")
  removeFile(root / "only_beta.txt")

suite "Two sites in one process":
  setup:
    let
      dir = createTempDir("acc_two_sites", "").expandFilename
      a = dir / "a"
      b = dir / "b"
    create_site(a, "alpha")
    create_site(b, "beta")
    let
      alpha = open_site(a, "alpha")
      beta = open_site(b, "beta")

  teardown:
    removeDir(dir)

  test "built in turns, in any order, each gives its own pages":
    for round in 0 .. 2:
      for site in (if round == 1: [beta, alpha] else: [alpha, beta]):
        site.config.directories.root.clear
        site.build()
      check_output(a, "alpha")
      check_output(b, "beta")

  test "the environment of the process is left alone":
    alpha.build()
    check not existsEnv("SITE_NAME")
    check alpha.env["SITE_NAME"] == "alpha"
    beta.build()
    check alpha.env["SITE_NAME"] == "alpha"

  test "the working directory is left alone":
    let before = getCurrentDir()
    alpha.build()
    check getCurrentDir() == before

  test "a selective build renders what changed in its own site only":
    alpha.build()
    beta.build()
    write(a / "content/posts.yaml", "- slug: one-alpha\n- slug: three-alpha\n")
    write(b / "public/index.html", "untouched")
    beta.build(ChangeSet(changed: @[b / "src/posts/{posts[slug]}.liquid"]))
    check beta.rendered_outputs.len == 2
    alpha.build(ChangeSet(changed: @[a / "content/posts.yaml"]))
    check alpha.removed_outputs == @["posts/two-alpha.html"]
    check fileExists(a / "public/posts/three-alpha.html")
    check readFile(b / "public/index.html") == "untouched"
    check fileExists(b / "public/posts/two-beta.html")

  test "a failed build stops neither the other site nor the next build":
    write(a / "src/broken.liquid", "{{ 'no/such/file' | git_object_id }}")
    write(a / "scripts/describe.js", "throw new Error('no')")
    for round in 0 .. 1:
      expect CatchableError: alpha.build()
      b.clear
      beta.build()
      check_output(b, "beta")
    # Past the script, so now a page is what fails.
    write(a / "scripts/describe.js", "context.described = 'alpha alpha'")
    expect CatchableError: alpha.build()
    b.clear
    beta.build()
    check_output(b, "beta")
    removeFile(a / "src/broken.liquid")
    a.clear
    alpha.build()
    check_output(a, "alpha")

  test "nothing is printed or collected, and a handler gets every site's entries":
    check logger.isNil
    var messages: seq[string]
    set_log_handler(proc (entry: LogEntry) = messages.add entry.message)
    defer: set_log_handler(nil)
    alpha.build()
    beta.build()
    check messages.count("Building...") == 2

var
  built_on_thread: array[2, State]
  failure: string

proc build_all() {.thread.} =
  ## Opened and built on this thread, which then owns the sites.
  {.cast(gcsafe).}:
    try:
      for i, name in ["alpha", "beta"]:
        built_on_thread[i] = open_site(getEnv("ACC_TWO_SITES") / name, name)
      for round in 0 .. 4:
        for site in built_on_thread: site.build()
      # A script that never ends its recursion has the smaller stack of a
      # thread to do it in, and must still end as an error.
      let root = built_on_thread[0].config.directories.root
      write(root / "scripts/describe.js", "function f(n) { return f(n + 1) + 1 }\nf(0)")
      try:
        built_on_thread[0].build()
        failure = "endless recursion was not an error"
      except CatchableError as e:
        if "stack" notin e.msg: failure = e.msg
      built_on_thread[1].build()
    except Exception as e:
      failure = e.msg
    built_on_thread.reset

suite "On a thread of its own":
  test "the host's other threads can go on working":
    let dir = createTempDir("acc_two_sites", "").expandFilename
    defer: removeDir(dir)
    for name in ["alpha", "beta"]: create_site(dir / name, name)
    putEnv("ACC_TWO_SITES", dir)
    var thread: Thread[void]
    createThread(thread, build_all)
    var work = newJObject()
    while thread.running:
      work = %*{"busy": [work.len, {"nested": $work}]}
      if ($work).len > 100_000: work = newJObject()
    joinThread(thread)
    check failure == ""
    check_output(dir / "beta", "beta")
