## What `@markdown` converts, through the real step in a real build: which
## values, what it writes in their place, the origin it gives them, and what
## that does to the next build, in the same process and from the cache.

import std/[algorithm, importutils, json, os, sequtils, sets, tempfiles, times, unittest]

import accelerate
import accelerate/state as state_module
import arena_context_store

privateAccess(Site)

proc write(path, content: string) =
  createDir(path.parentDir)
  writeFile(path, content)

const
  yaml_step = "      - {module: '@yaml', glob: '**/*.yaml'}\n"
  md_step = "      - {module: '@markdown', path_contains: 'md_'}\n"

suite "@markdown":
  setup:
    let root = createTempDir("acc_markdown_values", "").expandFilename
    proc configure(steps: string) =
      write(root / "acc.yaml", "manifest_version: v1\n" &
        "directories: {src: src, content: content, destination: public, work: work, scripts: scripts}\n" &
        "workflows:\n  - name: build\n    steps:\n" & steps)
    proc content(name, text: string) =
      write(root / "content" / name, text)
      # The cache knows its time in whole seconds, and loads what may be newer.
      setLastModificationTime(root / "content" / name, getTime() - 10.seconds)
    proc built(site: Site, changed: openArray[string] = [], full = true): JsonNode =
      let outcome = if changed.len == 0: accelerate.build(site)
                    else: accelerate.build(site, changed, [])
      checkpoint outcome.message
      check not outcome.failed
      check site.state.loads_changes_only == not full
      site.context
    createDir(root / "src")

  teardown:
    removeDir(root)

  test "a string at a top-level, a nested and an array element's key is replaced":
    configure(yaml_step & md_step)
    content("c.yaml", "md_top: '# Top'\nplain: '*no*'\nnest:\n  md_inner: '*in*'\n" &
      "posts:\n  - {md_body: '**b**', title: '*t*'}\n")
    content("md_page.yaml", "'*whole*'\n")
    check open_site(root).built == %*{
      "c": {
        "md_top": "<h1>Top</h1>\n",
        "plain": "*no*",
        "nest": {"md_inner": "<p><em>in</em></p>\n"},
        "posts": [{"md_body": "<p><strong>b</strong></p>\n", "title": "*t*"}]},
      "md_page": "<p><em>whole</em></p>\n"}

  test "an array of strings keeps them and gets the HTML of each added":
    configure(yaml_step & md_step)
    content("c.yaml", "md_list: ['# One', '*two*']\nlist: ['*three*']\n")
    check open_site(root).built == %*{"c": {
      "md_list": ["# One", "*two*", "<h1>One</h1>\n", "<p><em>two</em></p>\n"],
      "list": ["*three*"]}}

  test "values other than strings are converted as their text":
    configure(yaml_step & md_step)
    content("c.yaml", "md_num: 5\nmd_yes: true\nmd_null: null\nmd_empty: {}\n")
    check open_site(root).built == %*{"c": {
      "md_num": "<p>5</p>\n", "md_yes": "<p>true</p>\n",
      "md_null": "<p>null</p>\n", "md_empty": {}}}

  test "the defaults: a path with -markdown. in it, or content starting with [//]:":
    configure(yaml_step & "      - {module: '@markdown'}\n")
    content("c.yaml", "a-markdown:\n  text: '*x*'\nb-markdown: '*y*'\n" &
      "flag: \"[//]: # (x)\\n*f*\"\nother: '*o*'\n")
    check open_site(root).built == %*{"c": {
      "a-markdown": {"text": "<p><em>x</em></p>\n"}, "b-markdown": "*y*",
      "flag": "<p><em>f</em></p>\n", "other": "*o*"}}

  test "path_contains matches some paths and not others":
    configure(yaml_step & "      - {module: '@markdown', path_contains: '.b.', content_starts_with: ''}\n")
    content("c.yaml", "a: {b: {c: '*x*'}}\nab: {c: '*y*'}\nb: '*z*'\n")
    check open_site(root).built == %*{"c": {
      "a": {"b": {"c": "<p><em>x</em></p>\n"}}, "ab": {"c": "*y*"}, "b": "*z*"}}

  test "path_contains: '*' matches every path and an empty one none":
    configure(yaml_step & "      - {module: '@markdown', path_contains: '*', content_starts_with: ''}\n")
    content("c.yaml", "a: '*x*'\nb: {c: '*y*'}\n")
    check open_site(root).built == %*{"c": {
      "a": "<p><em>x</em></p>\n", "b": {"c": "<p><em>y</em></p>\n"}}}
    configure(yaml_step & "      - {module: '@markdown', path_contains: '', content_starts_with: ''}\n")
    check open_site(root).built == %*{"c": {"a": "*x*", "b": {"c": "*y*"}}}

  test "content_starts_with matches some values and not others, and '*' all":
    configure(yaml_step & "      - {module: '@markdown', path_contains: '', content_starts_with: '!md'}\n")
    content("c.yaml", "a: \"!md *x*\"\nb-markdown:\n  c: '*y*'\nn: 5\n")
    check open_site(root).built == %*{"c": {
      "a": "<p>!md <em>x</em></p>\n", "b-markdown": {"c": "*y*"}, "n": 5}}
    configure(yaml_step & "      - {module: '@markdown', path_contains: '', content_starts_with: '*'}\n")
    check open_site(root).built == %*{"c": {
      "a": "<p>!md <em>x</em></p>\n", "b-markdown": {"c": "<p><em>y</em></p>\n"},
      "n": "<p>5</p>\n"}}

  test "what a script wrote before it is converted":
    configure(yaml_step & "      - {script: s.js}\n" & md_step)
    content("c.yaml", "md_top: '# Top'\n")
    write(root / "scripts/s.js", "context.made = {md_x: '*s*', md_l: ['*a*'], y: '*n*'};" &
      "context.c.md_more = '*m*'")
    let site = open_site(root)
    let expected = %*{
      "c": {"md_top": "<h1>Top</h1>\n", "md_more": "<p><em>m</em></p>\n"},
      "made": {"md_x": "<p><em>s</em></p>\n", "md_l": ["*a*", "<p><em>a</em></p>\n"], "y": "*n*"}}
    check site.built == expected
    # Content and scripts run again in full, and are converted once.
    check site.built(["content/c.yaml"]) == expected
    check open_site(root).built(["content/c.yaml"]) == expected

  test "a second step converts what matches it again, the first one's HTML included":
    configure(yaml_step & md_step & md_step)
    content("c.yaml", "md_top: '# Top'\nmd_list: ['# One', '*two*']\nflag: \"[//]: # (x)\\n*f*\"\n")
    check open_site(root).built == %*{"c": {
      "md_top": "<h1>Top</h1>\n",
      "md_list": ["# One", "*two*", "<h1>One</h1>\n", "<p><em>two</em></p>\n",
                  "<h1>One</h1>\n", "<p><em>two</em></p>\n",
                  "<h1>One</h1>\n", "<p><em>two</em></p>\n"],
      "flag": "<p><em>f</em></p>\n"}}

  test "a second step with other tests finds what the first wrote by its content":
    configure(yaml_step &
      "      - {module: '@markdown', path_contains: '', content_starts_with: '[//]:'}\n" &
      "      - {module: '@markdown', path_contains: '', content_starts_with: '<p>'}\n")
    content("c.yaml", "flag: \"[//]: # (x)\\n*f*\"\nh: '<p>x'\nmd_top: '# Top'\n")
    check open_site(root).built == %*{"c": {
      "flag": "<p><em>f</em></p>\n", "h": "<p>x\n", "md_top": "# Top"}}

  test "a converted value's origin chains to the file it was loaded from":
    configure(yaml_step & md_step)
    content("c.yaml", "md_top: '# Top'\nmd_list: ['*a*']\n")
    let site = open_site(root)
    discard site.built
    let
      arena = site.state.context.arena
      c = arena.objGet(site.state.context.root, "c")
      file = root / "content/c.yaml"
    proc described(node: NodeId): seq[string] =
      for origin in arena.originHistory(node):
        let o = arena.getOrigin(origin)
        result.add($o.format & " " & arena.getSourcePath(o.sourceId))
    check arena.objGet(c, "md_top").described == @["sfComputed @markdown", "sfYaml " & file]
    let list = arena.objGet(c, "md_list")
    check arena.arrGet(list, 0).described == @["sfYaml " & file]
    check arena.arrGet(list, 1).described == @["sfComputed @markdown"]

  test "a changed file is converted again and nothing else, in the same process and from the cache":
    configure(yaml_step & md_step &
      "      - {module: '@liquid', glob: '**/*.liquid'}\n")
    content("a.yaml", "md_top: '# A'\nmd_list: ['*A*']\n")
    content("b.yaml", "md_top: '# B'\nmd_list: ['*b*']\n")
    write(root / "src/a.liquid", "{{ a.md_top }}")
    write(root / "src/b.liquid", "{{ b.md_top }}")
    let site = open_site(root)
    proc expected(a: string): JsonNode = %*{
      "a": {"md_top": "<h1>" & a & "</h1>\n", "md_list": ["*" & a & "*", "<p><em>" & a & "</em></p>\n"]},
      "b": {"md_top": "<h1>B</h1>\n", "md_list": ["*b*", "<p><em>b</em></p>\n"]}}
    proc rendered(site: Site): seq[string] = site.state.written_outputs.toSeq.sorted
    check site.built == expected("A")
    check site.rendered == @["a.html", "b.html"]
    content("a.yaml", "md_top: '# C'\nmd_list: ['*C*']\n")
    check site.built(["content/a.yaml"], full = false) == expected("C")
    check site.state.loaded_keys == @[@["a"]]
    check site.rendered == @["a.html"]
    check readFile(root / "public/a.html") == "<h1>C</h1>\n"
    # Nothing that changed: nothing is converted, and nothing again.
    check site.built(["src/b.liquid"], full = false) == expected("C")
    check site.rendered == @["b.html"]
    content("a.yaml", "md_top: '# D'\nmd_list: ['*D*']\n")
    let reopened = open_site(root)
    check reopened.built(["content/a.yaml"], full = false) == expected("D")
    check reopened.state.loaded_keys == @[@["a"]]
    check reopened.rendered == @["a.html"]
    check readFile(root / "public/a.html") == "<h1>D</h1>\n"
    check open_site(root).built(["src/a.liquid"], full = false) == expected("D")

  test "the step reads and writes under its own consumer, and a page reading the HTML goes stale":
    configure(yaml_step & md_step &
      "      - {module: '@liquid', glob: '**/*.liquid'}\n")
    content("c.yaml", "md_top: '# Top'\nother: x\n")
    write(root / "src/top.liquid", "{{ c.md_top }}")
    write(root / "src/other.liquid", "{{ c.other }}")
    let site = open_site(root)
    discard site.built
    let
      ctx = site.state.context
      step = ctx.consumer("@step @markdown")
      c = ctx.arena.objGet(ctx.root, "c")
      top = ctx.arena.objGet(c, "md_top")
    var reads, writes: HashSet[NodeId]
    for record in ctx.arena.accesses:
      if record.consumerId != step: continue
      if record.kind == akWrite: writes.incl(record.nodeId)
      else: reads.incl(record.nodeId)
    check c in writes       # The edge to the HTML is rebound...
    check top in writes     # ...to a node made under the step.
    check ctx.arena.objGet(c, "other") notin writes
    check c in reads
    check ctx.consumer("@page top.html") in ctx.arena.invalidatedBy(step)
    check ctx.consumer("@page other.html") notin ctx.arena.invalidatedBy(step)
    content("c.yaml", "md_top: '# New'\nother: x\n")
    check site.built(["content/c.yaml"], full = false)["c"]["md_top"].getStr == "<h1>New</h1>\n"
    check site.state.written_outputs.toSeq == @["top.html"]
    check readFile(root / "public/top.html") == "<h1>New</h1>\n"

  test "files that load inside each other's key are converted as the context ends up":
    configure(yaml_step & md_step)
    content("shop.yaml", "md_a: '*a*'\nlist: {md_b: '*old*', md_c: '*c*'}\n")
    content("shop/list.yaml", "md_b: '*new*'\n")
    content("shop/more.yaml", "md_d: ['*d*']\n")
    let site = open_site(root)
    let expected = %*{"shop": {
      "md_a": "<p><em>a</em></p>\n",
      "list": {"md_b": "<p><em>new</em></p>\n"},
      "more": {"md_d": ["*d*", "<p><em>d</em></p>\n"]}}}
    check site.built == expected
    content("shop/list.yaml", "md_b: '*newer*'\n")
    expected["shop"]["list"]["md_b"] = %"<p><em>newer</em></p>\n"
    check site.built(["content/shop/list.yaml"], full = false) == expected
    check open_site(root).built(["content/shop.yaml"], full = false) == expected

  test "two files over the same list, merged in place, add the HTML once":
    configure(yaml_step & md_step)
    content("shop.yaml", "list: {md_l: ['*a*']}\n")
    content("shop/list.yaml", "md_l: ['*a*']\n")
    check open_site(root).built == %*{"shop": {"list": {"md_l": ["*a*", "<p><em>a</em></p>\n"]}}}

  test "a value the first step converted is left alone by a second it no longer matches":
    configure(yaml_step &
      "      - {module: '@markdown', path_contains: '', content_starts_with: '[//]:'}\n" &
      "      - {module: '@markdown', path_contains: '', content_starts_with: '[//]: # (x)'}\n")
    content("c.yaml", "flag: \"[//]: # (x)\\n*f*\"\n")
    let site = open_site(root)
    check site.built == %*{"c": {"flag": "<p><em>f</em></p>\n"}}
    let arena = site.state.context.arena
    let c = arena.objGet(site.state.context.root, "c")
    check arena.originHistory(arena.objGet(c, "flag")).len == 2  # The file's, one step's.

  test "a step after the pages, in a build that loads only changed content":
    configure(yaml_step & md_step & "      - {module: '@liquid', glob: '**/*.liquid'}\n" & md_step)
    content("a.yaml", "md_top: '# A'\nmd_list: ['*A*']\n")
    write(root / "src/a.liquid", "{{ a.md_top }}")
    let site = open_site(root)
    proc expected(a: string): JsonNode =
      let h = "<p><em>" & a & "</em></p>\n"
      %*{"a": {"md_top": "<h1>" & a & "</h1>\n", "md_list": ["*" & a & "*", h, h, h]}}
    check site.built == expected("A")
    content("a.yaml", "md_top: '# C'\nmd_list: ['*C*']\n")
    check site.built(["content/a.yaml"], full = false) == expected("C")
    content("a.yaml", "md_top: '# D'\nmd_list: ['*D*']\n")
    check open_site(root).built(["content/a.yaml"], full = false) == expected("D")

  test "a workflow run on its own converts what it loads, and only that":
    write(root / "acc.yaml", "manifest_version: v1\n" &
      "directories: {src: src, content: content, destination: public, work: work, scripts: scripts}\n" &
      "workflows:\n  - name: build\n    steps:\n" & yaml_step & md_step &
      "  - name: again\n    steps:\n" & md_step)
    content("c.yaml", "md_top: '# T'\nmd_l: ['*a*']\n")
    let site = open_site(root)
    let expected = %*{"c": {"md_top": "<h1>T</h1>\n", "md_l": ["*a*", "<p><em>a</em></p>\n"]}}
    check site.built == expected
    check not site.run_workflow("again").failed
    check site.context == expected
    check not site.run_workflow("build").failed
    check site.context == expected

  # Where a value is, as a path. Up to 0.x the step wrote through a path
  # written as text, and read a key with a dot in it, or a list in a list, as
  # some other path.

  test "a value under a key with a dot in it is replaced where it is":
    configure(yaml_step & md_step)
    content("c.yaml", "\"a.b\": {md_x: '*x*'}\n")
    check open_site(root).built == %*{"c": {"a.b": {"md_x": "<p><em>x</em></p>\n"}}}

  test "a list in a list gets the HTML of its entries added to it":
    configure(yaml_step & md_step)
    content("c.yaml", "md_ll: [['*a*', '*b*']]\n")
    check open_site(root).built == %*{"c": {
      "md_ll": [["*a*", "*b*", "<p><em>a</em></p>\n", "<p><em>b</em></p>\n"]]}}
