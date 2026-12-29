## What a script reads of the site's state, and which pages that makes
## stale. Runs without a script engine: the host is called as one would.

import std/[json, options, os, sets, tempfiles, times, unittest]

import accelerate/config
import accelerate/state as state_module
import accelerate/render_filter
import accelerate/plugins/git_filter
import accelerate/script/types
import accelerate/script/state_host
import ./content_fixture

suite "the state a script sees":
  setup:
    let ctx = newContextStore()
    ctx.load(["site"], %*{"name": "Åcme", "year": 2026, "rate": 1.5,
                                  "live": true, "none": nil, "tags": ["a", "b"]})
    let
      host = new_state_host(ctx)
      site = host.get(host.root(), "site").node

  test "every kind of value":
    check host.get(site, "name").text == "Åcme"
    check host.get(site, "year").whole == 2026
    check host.get(site, "rate").number == 1.5
    check host.get(site, "live").flag
    check host.get(site, "none").kind == skNull
    check host.get(site, "nope").kind == skMissing
    let tags = host.get(site, "tags")
    check tags.kind == skArray
    check host.len(tags.node) == 2
    check host.at(tags.node, 1).text == "b"
    check host.at(tags.node, 2).kind == skMissing
    check host.keys(site) == @["name", "year", "rate", "live", "none", "tags"]

  test "read-only unless asked":
    check host.write == nil
    new_state_host(ctx, writable = true).write(%*{"site": {"name": "B"}, "new": [1]})
    check ctx.getPath(["site", "name"]) == %"B"
    check ctx.getPath(["site", "year"]) == %2026
    check ctx.getPath(["new"]) == %[1]

suite "pages a script makes stale":
  const content = "/site/content/data.yaml"

  proc load(state: State, data: JsonNode) =
    discard state.context.track("@load " & content)
    for key, value in data: state.context.load([key], value)
    state.context.untrack()

  proc stale_after(state: State, data: JsonNode): HashSet[string] =
    ## What a build renders when the content file changes to `data`.
    state.load(data)
    state.changed_content = @[content]
    state.has_previous_build = true
    reset_git_lookup(state.context, getTempDir())       # as build does
    state.render_filter = RenderFilter()
    state.render_filter_ready = false
    state.ensure_render_filter(Step(module: "@liquid", extraConfig: newJObject()))
    check not state.render_filter.all
    state.render_filter.pages

  setup:
    let state = State(config: Config(), context: newContextStore())
    state.load(%*{"site": {"name": "A", "cdn": "x"}, "posts": ["p"]})
    let host = new_state_host(state.context)

    proc reads(script, output: string, body: proc ()) =
      discard state.context.track(script_label(script, output))
      body()
      state.context.untrack()

    reads "links.js", "a.html", proc () =
      discard host.get(host.get(host.root(), "site").node, "name")
    reads "cdn.js", "posts/b.html", proc () =
      discard host.get(host.get(host.root(), "site").node, "cdn")
    reads "list.js", "c.html", proc () =
      discard host.len(host.get(host.root(), "posts").node)
    reads "idle.js", "d.html", proc () = discard

  test "only those whose script read what changed":
    check state.stale_after(%*{"site": {"name": "B", "cdn": "x"}, "posts": ["p"]}) ==
      ["a.html"].toHashSet
    check state.stale_after(%*{"site": {"name": "B", "cdn": "y"}, "posts": ["p"]}) ==
      ["posts/b.html"].toHashSet

  test "a longer list reaches a script that read its length":
    check state.stale_after(%*{"site": {"name": "A", "cdn": "x"}, "posts": ["p", "q"]}) ==
      ["c.html"].toHashSet

  test "nothing changed, nothing stale":
    check state.stale_after(%*{"site": {"name": "A", "cdn": "x"}, "posts": ["p"]}).len == 0

  test "a second run in a build adds to the first":
    state.context.resume(script_label("links.js", "a.html"))
    discard host.get(host.get(host.root(), "site").node, "cdn")
    state.context.untrack()
    check state.stale_after(%*{"site": {"name": "B", "cdn": "x"}, "posts": ["p"]}) ==
      ["a.html"].toHashSet
    check "a.html" in state.stale_after(%*{"site": {"name": "B", "cdn": "y"}, "posts": ["p"]})

  test "a later run knows from the cache which scripts to run again":
    let dir = createTempDir("acc_script_state", "")
    defer: removeDir(dir)
    state.context.saveCache(dir / "context.cache", getTime())
    let later = State(config: Config(),
                      context: loadCache(dir / "context.cache").get.store)
    check later.stale_after(%*{"site": {"name": "B", "cdn": "x"}, "posts": ["p"]}) ==
      ["a.html"].toHashSet
    check later.stale_after(%*{"site": {"name": "B", "cdn": "x"}, "posts": ["p"]}).len == 0

  test "a label gives back its script and its page":
    check parse_script_label(script_label("a b.js", "x -> y.html")) == ("a b.js", "x -> y.html")
    check parse_script_label("@page a.html") == ("", "")
