## Tests for change-set strategies and the classifier that turns a
## change set into a build decision.

import std/[unittest, os, osproc, times, json, sequtils, strutils, algorithm]

import accelerate/config
import accelerate/change_set
import acc/changes

proc scratchRepo(site = ""): string =
  ## A throwaway git repository with a site-shaped tree, in `site` below its
  ## top level, and one commit.
  let repo = getTempDir() / "acc_change_set_test"
  removeDir(repo)
  result = repo / site
  createDir(result / "src" / "partials")
  createDir(result / "content")
  writeFile(result / "src" / "index.mustache", "one")
  writeFile(result / "src" / "about.mustache", "two")
  writeFile(result / "src" / "partials" / "head.mustache", "head")
  writeFile(result / "content" / "site.yaml", "name: x")
  writeFile(result / "acc.yaml", "manifest_version: v1")
  for cmd in [
    "git -C " & repo & " init -q",
    "git -C " & repo & " add .",
    "git -C " & repo & " -c user.email=t@t -c user.name=t commit -qm base",
  ]:
    doAssert execCmd(cmd) == 0

proc siteConfig(root: string): Config =
  result = Config()
  result.directories.root = root
  result.directories.src = root / "src"
  result.directories.content = root / "content"
  # A step declaring the partials directory, so is_partial works.
  result.workflows = @[Workflow(
    name: "build",
    steps: @[Step(
      module: "@mustache",
      extraConfig: %*{"partial_directories": ["src/partials"]},
    )],
  )]

suite "Change sets - git strategy":
  test "clean tree yields an empty change set":
    let root = scratchRepo()
    let cs = gitChangeSet(siteConfig(root).directories)
    check cs.changed.len == 0
    check cs.removed.len == 0
    check not cs.full

  test "modified, untracked and deleted files are reported":
    let root = scratchRepo()
    writeFile(root / "src" / "index.mustache", "changed")
    writeFile(root / "src" / "fresh.mustache", "new page")
    removeFile(root / "src" / "about.mustache")

    let cs = gitChangeSet(siteConfig(root).directories)
    check (root / "src" / "index.mustache") in cs.changed
    check (root / "src" / "fresh.mustache") in cs.changed
    check (root / "src" / "about.mustache") in cs.removed

  test "renames report the old name removed and the new one changed":
    let root = scratchRepo()
    doAssert execCmd("git -C " & root &
      " mv src/about.mustache src/about-us.mustache") == 0
    let cs = gitChangeSet(siteConfig(root).directories)
    check (root / "src" / "about.mustache") in cs.removed
    check (root / "src" / "about-us.mustache") in cs.changed

  test "a site below the repository's top level is rooted at the site":
    let root = scratchRepo("site")
    writeFile(root / "src" / "index.mustache", "changed")
    writeFile(root / "src" / "fresh.mustache", "new page")
    removeFile(root / "src" / "about.mustache")
    writeFile(root.parentDir / "outside.txt", "not the site's")

    let cs = gitChangeSet(siteConfig(root).directories)
    check cs.changed.sorted == @[root / "src" / "fresh.mustache",
                                 root / "src" / "index.mustache"]
    check cs.removed == @[root / "src" / "about.mustache"]

  test "git's line-ending warnings are not read as paths":
    # The warning precedes all output, so it lands on the first status.
    let root = scratchRepo()
    doAssert execCmd("git -C " & root & " config core.autocrlf true") == 0
    writeFile(root / "src" / "index.mustache", "changed\n")
    removeFile(root / "src" / "about.mustache")

    let cs = gitChangeSet(siteConfig(root).directories)
    check cs.changed == @[root / "src" / "index.mustache"]
    check cs.removed == @[root / "src" / "about.mustache"]

  test "an unknown ref raises":
    let root = scratchRepo()
    expect ValueError:
      discard gitChangeSet(siteConfig(root).directories, "no-such-ref")

suite "Change sets - mtime strategy":
  test "only files newer than the stamp are reported":
    let root = scratchRepo()
    let stamp = getTime()
    sleep(1100)  # mtime granularity
    writeFile(root / "src" / "index.mustache", "newer")
    let cs = mtimeChangeSet(siteConfig(root).directories, stamp)
    check (root / "src" / "index.mustache") in cs.changed
    check not cs.changed.anyIt(it.endsWith("about.mustache"))

  test "loaded content files that are gone are reported as removed":
    let root = scratchRepo()
    let stamp = getTime()
    removeFile(root / "content" / "site.yaml")
    let loaded = @[root / "content" / "site.yaml"]
    let cs = mtimeChangeSet(siteConfig(root).directories, stamp, loaded)
    check cs.removed == loaded
    check mtimeChangeSet(siteConfig(root).directories, stamp).removed.len == 0

suite "Change sets - classifier":
  let root = scratchRepo()
  let cfg = siteConfig(root)

  test "a full set means a full build":
    check classify(cfg, ChangeSet(full: true)).full

  test "an empty set means nothing to do":
    let decision = classify(cfg, ChangeSet())
    check not decision.full
    check decision.sources.len == 0

  test "template changes narrow to those sources":
    let decision = classify(cfg, ChangeSet(changed: @[
      root / "src" / "index.mustache",
      root / "src" / "about.mustache",
    ]))
    check not decision.full
    check decision.sources == @["index.mustache", "about.mustache"]

  test "a Mustache partial rebuilds everything, declared or not, a Liquid one does not":
    var cfg = Config()
    cfg.directories.root = "/site"
    cfg.directories.src = "/site/src"
    cfg.directories.content = "/site/content"
    cfg.workflows = @[Workflow(name: "build", steps: @[
      Step(module: "@copy", extraConfig: %*{"glob": "**/*.{css,png}"}),
      Step(module: "@liquid", extraConfig: %*{"glob": "*.liquid"}),
      Step(module: "@mustache", extraConfig: %*{"glob": "pages/**/*.mustache"})])]
    proc decide(changed, removed: seq[string] = @[]): BuildDecision =
      cfg.classify(ChangeSet(changed: changed, removed: removed))
    check decide(@["/site/src/head.mustache"]).full
    check decide(removed = @["/site/src/head.mustache"]).full
    check "head.mustache" in decide(@["/site/src/head.mustache"]).reason
    # Pages record which Liquid partials they use.
    for partial in ["partials/header.html", "partials/nav.liquid"]:
      checkpoint partial
      check decide(@["/site/src/" & partial]).sources == @[partial]
      check decide(removed = @["/site/src/" & partial]).removed_sources == @[partial]
    check cfg.partial_keys("partials/header.html") == @["@liquid:partials/header.html"]
    check cfg.partial_keys("style.css").len == 0
    # Pages, assets and content are as before.
    for path in ["/site/src/index.liquid", "/site/src/pages/a.mustache",
                 "/site/src/style.css", "/site/content/a.yaml"]:
      checkpoint path
      check not decide(@[path]).full
    # Without a step that loads them, these are no partials.
    cfg.workflows[0].steps.setLen(1)
    check not decide(@["/site/src/head.mustache"]).full

  test "a partial change rebuilds everything":
    let decision = classify(cfg, ChangeSet(changed: @[
      root / "src" / "partials" / "head.mustache",
    ]))
    check decision.full
    check "partial" in decision.reason

  test "a content change is selective":
    let decision = classify(cfg, ChangeSet(changed: @[
      root / "content" / "site.yaml",
    ]))
    check not decision.full
    check decision.content == @[root / "content" / "site.yaml"]
    check decision.sources.len == 0

  test "a project file change rebuilds everything":
    check classify(cfg, ChangeSet(changed: @[root / "acc.yaml"])).full

  test "removed sources are reported but do not force a full build":
    let decision = classify(cfg, ChangeSet(
      changed: @[root / "src" / "index.mustache"],
      removed: @[root / "src" / "about.mustache"],
    ))
    check not decision.full
    check decision.sources == @["index.mustache"]
    check decision.removed_sources == @["about.mustache"]

  test "a removed content file is unloaded selectively":
    let decision = classify(cfg, ChangeSet(removed: @[root / "content" / "site.yaml"]))
    check not decision.full
    check decision.removed_content == @[root / "content" / "site.yaml"]
