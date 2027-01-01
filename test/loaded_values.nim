## What `@yaml` hands `@markdown` for values it tests while it parses: the
## cases a parser does not show as plain values one after the other (a
## repeated key, a YAML alias, a stream of several documents), two files at
## one key, scalars that are not strings, and a file that does not parse.
## Each asserts the context after a real build.

import std/[importutils, json, os, sequtils, strutils, tempfiles, times, unittest]

import accelerate
import accelerate/state as state_module
import accelerate/types/context_store

privateAccess(Site)

proc write(path, content: string) =
  createDir(path.parentDir)
  writeFile(path, content)

const
  yaml_step = "      - {module: '@yaml', glob: '**/*.yaml'}\n"
  json_step = "      - {module: '@yaml', glob: '**/*.json'}\n"
  both_step = "      - {module: '@yaml', glob: '**/*.{json,yaml}'}\n"
  md_step = "      - {module: '@markdown', path_contains: 'md_'}\n"
  md_name = "@markdown path_contains=md_ content_starts_with=[//]:"
  flag_step = "      - {module: '@markdown', path_contains: '', content_starts_with: '!md'}\n"
  flag_name = "@markdown path_contains= content_starts_with=!md"

suite "values tested while content is loaded":
  setup:
    let root = createTempDir("acc_loaded_values", "").expandFilename
    proc configure(steps: string) =
      write(root / "acc.yaml", "manifest_version: v1\n" &
        "directories: {src: src, content: content, destination: public, work: work, scripts: scripts}\n" &
        "workflows:\n  - name: build\n    steps:\n" & steps)
    proc content(name, text: string) =
      write(root / "content" / name, text)
      setLastModificationTime(root / "content" / name, getTime() - 10.seconds)
    proc built(site: Site): JsonNode =
      let outcome = accelerate.build(site)
      checkpoint outcome.message
      check not outcome.failed
      site.context
    proc paths(site: Site, name: string): seq[string] =
      site.state.context.value_tests.slots(name).mapIt(it.segments.path_text)
    proc loaded_paths(load, later: string, names: varargs[string]): seq[seq[string]] =
      ## The slots the loader left, with the tests declared in a workflow the
      ## build does not run: a step that converts a value removes its slot.
      write(root / "acc.yaml", "manifest_version: v1\n" &
        "directories: {src: src, content: content, destination: public, work: work, scripts: scripts}\n" &
        "workflows:\n  - name: build\n    steps:\n" & load &
        "  - name: later\n    steps:\n" & later)
      let site = open_site(root)
      discard site.built
      for name in names: result.add(site.paths(name))
    createDir(root / "src")

  teardown:
    removeDir(root)

  test "a repeated key in JSON: the last value counts, matching or not":
    configure(json_step & flag_step)
    content("a.json", """{"x": "!md *a*", "x": "plain", "y": 1}""")
    content("b.json", """{"x": "plain", "y": 1, "x": "!md *b*"}""")
    let site = open_site(root)
    check site.built == %*{
      "a": {"x": "plain", "y": 1},
      "b": {"x": "<p>!md <em>b</em></p>\n", "y": 1}}

  test "a repeated key in YAML: the last value counts, matching or not":
    configure(yaml_step & flag_step)
    content("a.yaml", "x: '!md *a*'\nx: plain\ny: 1\n")
    content("b.yaml", "x: plain\ny: 1\nx: '!md *b*'\n")
    check open_site(root).built == %*{
      "a": {"x": "plain", "y": 1},
      "b": {"x": "<p>!md <em>b</em></p>\n", "y": 1}}

  test "a repeated key whose values are mappings: only the last one's scalars":
    configure(both_step & md_step)
    content("a.json", """{"md_x": {"t": "*a*", "u": "*u*"}, "md_x": {"t": "*b*"}}""")
    content("b.yaml", "md_x: {t: '*a*', u: '*u*'}\nmd_x: {t: '*b*'}\n")
    let site = open_site(root)
    check site.built == %*{
      "a": {"md_x": {"t": "<p><em>b</em></p>\n"}},
      "b": {"md_x": {"t": "<p><em>b</em></p>\n"}}}

  test "a YAML alias of a scalar, matched by path at the alias and by content":
    configure(yaml_step & md_step)
    content("a.yaml", "plain: &v '*x*'\nmd_copy: *v\n")
    check open_site(root).built == %*{"a": {
      "plain": "*x*", "md_copy": "<p><em>x</em></p>\n"}}
    configure(yaml_step & flag_step)
    content("a.yaml", "first: &v '!md *x*'\nsecond: *v\n")
    check open_site(root).built == %*{"a": {
      "first": "<p>!md <em>x</em></p>\n", "second": "<p>!md <em>x</em></p>\n"}}

  test "a YAML alias of a mapping, matched by path at the alias and by content":
    configure(yaml_step & md_step)
    content("a.yaml", "plain: &m {t: '*x*', n: [1]}\nmd_copy: *m\n")
    check open_site(root).built == %*{"a": {
      "plain": {"t": "*x*", "n": [1]},
      "md_copy": {"t": "<p><em>x</em></p>\n", "n": ["<p>1</p>\n"]}}}
    configure(yaml_step & flag_step)
    content("a.yaml", "first: &m {t: '!md *x*', u: plain}\nsecond: *m\n")
    check open_site(root).built == %*{"a": {
      "first": {"t": "<p>!md <em>x</em></p>\n", "u": "plain"},
      "second": {"t": "<p>!md <em>x</em></p>\n", "u": "plain"}}}

  test "a YAML stream of two documents, and one of none":
    configure(yaml_step & md_step)
    content("a.yaml", "---\nmd_x: '*x*'\n---\nmd_list: ['*y*']\n")
    content("b.yaml", "")
    content("c.yaml", "# nothing but a comment\n")
    let site = open_site(root)
    check site.built == %*{
      "a": [{"md_x": "<p><em>x</em></p>\n"}, {"md_list": ["<p><em>y</em></p>\n"]}],
      "b": [], "c": []}
    check loaded_paths(yaml_step, md_step, md_name) ==
      @[@[".a[0].md_x", ".a[1].md_list[0]"]]

  test "a second file at the same key overwrites a matched value in place":
    # Two loaders, so that the YAML file is the first at the key.
    configure(yaml_step & json_step & flag_step)
    content("c.yaml", "x: '!md *x*'\ny: '!md *y*'\n")
    content("c.json", """{"x": "plain", "y": "!md *z*"}""")
    let site = open_site(root)
    check site.built == %*{"c": {"x": "plain", "y": "<p>!md <em>z</em></p>\n"}}
    # The HTML no longer starts with the flag: nothing is left to convert again.
    check site.paths(flag_name).len == 0

  test "a file whose whole content is one scalar":
    configure(both_step & md_step)
    content("md_a.yaml", "'*a*'\n")
    content("md_b.json", "\"*b*\"")
    content("md_n.json", "7")
    check open_site(root).built == %*{
      "md_a": "<p><em>a</em></p>\n", "md_b": "<p><em>b</em></p>\n", "md_n": "<p>7</p>\n"}

  test "a number, a boolean and a null at a matching path, in JSON and in YAML":
    configure(both_step & md_step)
    content("j.json", """{"md_n": 5, "md_f": 1.5, "md_b": true, "md_z": null, "n": 5}""")
    content("y.yaml", "md_n: 5\nmd_f: 1.5\nmd_b: true\nmd_z: null\nn: 5\n")
    let expected = %*{"md_n": "<p>5</p>\n", "md_f": "<p>1.5</p>\n",
                      "md_b": "<p>true</p>\n", "md_z": "<p>null</p>\n", "n": 5}
    check open_site(root).built == %*{"j": expected, "y": expected}

  test "the same content as JSON and as YAML gives the same slots":
    configure(both_step & md_step & flag_step)
    content("c.json", """{"md_a": "*a*", "b": {"md_c": ["*c*", 2], "d": "!md *d*"},""" &
      """ "list": [{"md_e": "*e*"}, "!md *f*"]}""")
    let json_site = open_site(root)
    let from_json = json_site.built
    let json_paths = loaded_paths(both_step, md_step & flag_step, md_name, flag_name)
    removeFile(root / "content/c.json")
    content("c.yaml", "md_a: '*a*'\nb: {md_c: ['*c*', 2], d: '!md *d*'}\n" &
      "list: [{md_e: '*e*'}, '!md *f*']\n")
    configure(both_step & md_step & flag_step)
    let yaml_site = open_site(root)
    check yaml_site.built == from_json
    check loaded_paths(both_step, md_step & flag_step, md_name, flag_name) == json_paths
    check json_paths[0].len > 0 and json_paths[1].len > 0

  test "a file that fails to parse leaves no slot and fails the build":
    configure(both_step & md_step)
    content("bad.json", """{"md_a": "*a*", "md_b": """)
    let site = open_site(root)
    let outcome = accelerate.build(site)
    check outcome.failed
    checkpoint outcome.message
    check site.paths(md_name).len == 0
    removeFile(root / "content/bad.json")
    content("bad.yaml", "md_a: '*a*'\nmd_b: [unclosed\n")
    let other = open_site(root)
    check accelerate.build(other).failed
    check other.paths(md_name).len == 0

  test "loading content tests each value as it is parsed, and walks nothing":
    # @markdown is declared in a workflow the build does not run, so what the
    # lists hold is what the loader left.
    write(root / "acc.yaml", "manifest_version: v1\n" &
      "directories: {src: src, content: content, destination: public, work: work, scripts: scripts}\n" &
      "workflows:\n  - name: build\n    steps:\n" & both_step &
      "  - name: later\n    steps:\n" & md_step)
    content("a.json", """{"md_a": "*a*", "b": [{"md_c": 1}, "x"], "d": "*d*"}""")
    content("e.yaml", "md_e: ['*e*', {f: '*f*'}]\ng: '*g*'\n")
    content("e/h.yaml", "md_h: true\n")
    let site = open_site(root)
    discard site.built
    let tests = site.state.context.value_tests
    check tests.walked == 0
    check site.paths(md_name) ==
      @[".a.md_a", ".a.b[0].md_c", ".e.md_e[0]", ".e.md_e[1].f", ".e.h.md_h"]

    # And converting them walks nothing either: the step tests none of what
    # it writes, it removes the slot of each value it converts.
    configure(both_step & md_step)
    let converting = open_site(root)
    let context = converting.built
    check context["e"]["h"]["md_h"] == %"<p>true</p>\n"
    check converting.state.context.value_tests.walked == 0

  test "a @yaml step without a glob loads every .yml and .yaml file":
    configure("      - {module: '@yaml'}\n")
    content("a.yaml", "x: 1\n")
    content("b/c.yml", "y: 2\n")
    content("d.json", """{"z": 3}""")
    check open_site(root).built == %*{"a": {"x": 1}, "b": {"c": {"y": 2}}}

  test "a content file that fails to load names itself in the build's message":
    configure(both_step)
    content("bad.json", """{"a": [1, 2}""")
    let outcome = accelerate.build(open_site(root))
    check outcome.failed
    check "content/bad.json" in outcome.message.replace('\\', '/')
    check "Unknown exception" notin outcome.message

    # A key inside one that holds a scalar.
    removeFile(root / "content/bad.json")
    content("a.yaml", "b: 1\n")
    content("a/b/c.yaml", "d: 2\n")
    let merged = accelerate.build(open_site(root))
    checkpoint merged.message
    check merged.failed
    check "content/a/b/c.yaml" in merged.message.replace('\\', '/')
    check "a.b.c" in merged.message

  test "a @json step without a glob loads every .json file and no YAML file":
    configure("      - {module: '@json'}\n")
    content("a.json", """{"x": 1}""")
    content("b/c.json", """{"y": 2}""")
    content("d.yaml", "z: 3\n")
    content("e.yml", "w: 4\n")
    check open_site(root).built == %*{"a": {"x": 1}, "b": {"c": {"y": 2}}}

  test "@yaml and @json load what one @yaml step naming both globs loads":
    content("a.yaml", "x: 1\n")
    content("b/c.json", """{"y": 2}""")
    content("d.yml", "z: 3\n")
    configure("      - {module: '@yaml', glob: '**/*.{yml,yaml,json}'}\n")
    let one = open_site(root).built
    configure("      - {module: '@yaml'}\n      - {module: json}\n")
    check open_site(root).built == one
    check one == %*{"a": {"x": 1}, "b": {"c": {"y": 2}}, "d": {"z": 3}}

  test "where a YAML and a JSON file share a key, the later step's wins":
    # One step loads them in the order of their paths, a.json before a.yaml.
    # Two steps load all of the first's files before any of the second's.
    content("a.yaml", "x: yaml\n")
    content("a.json", """{"x": "json"}""")
    configure("      - {module: '@yaml', glob: '**/*.{yaml,json}'}\n")
    check open_site(root).built == %*{"a": {"x": "yaml"}}
    configure("      - {module: '@yaml'}\n      - {module: '@json'}\n")
    check open_site(root).built == %*{"a": {"x": "json"}}
    configure("      - {module: '@json'}\n      - {module: '@yaml'}\n")
    check open_site(root).built == %*{"a": {"x": "yaml"}}

  test "a @yaml step whose glob names .json files still loads them":
    configure("      - {module: '@yaml', glob: '**/*.json'}\n")
    content("a.json", """{"x": 1}""")
    check open_site(root).built == %*{"a": {"x": 1}}

  test "with @yaml and @json, a rebuild after an edit is a cold build":
    configure("      - {module: '@yaml'}\n      - {module: '@json'}\n")
    content("a.yaml", "x: 1\n")
    content("b/c.json", """{"y": 2}""")
    content("d.yaml", "z: 3\n")
    let site = open_site(root)
    discard site.built
    content("a.yaml", "x: 5\n")
    setLastModificationTime(root / "content/a.yaml", getTime())
    let rebuilt = site.build(changed = [root / "content/a.yaml"])
    checkpoint rebuilt.message
    check not rebuilt.failed
    removeFile(root / "content/d.yaml")
    let removed = site.build(changed = [], removed = [root / "content/d.yaml"])
    checkpoint removed.message
    check not removed.failed
    let cold = open_site(root)
    cold.state.config.directories.work = root / "cold_work"
    check site.context == cold.built
    check site.context == %*{"a": {"x": 5}, "b": {"c": {"y": 2}}}

  test "with @yaml and @json, an edit to a file under a prefix":
    configure("      - {module: '@yaml', context_path_prefix: data}\n" &
              "      - {module: '@json'}\n")
    content("a.yaml", "x: 1\n")
    content("b.json", """{"y": 2}""")
    let site = open_site(root)
    discard site.built
    content("a.yaml", "x: 5\n")
    setLastModificationTime(root / "content/a.yaml", getTime())
    check not site.build(changed = [root / "content/a.yaml"]).failed
    content("b.json", """{"y": 6}""")
    setLastModificationTime(root / "content/b.json", getTime())
    check not site.build(changed = [root / "content/b.json"]).failed
    check site.context == %*{"data": {"a": {"x": 5}}, "b": {"y": 6}}
