## Tests for the git_object_id Liquid filter and the file dependencies it
## records for selective builds.

import std/[unittest, os, osproc, strutils, json, sets, tables, times, options]

import pitchfork/liquid_lib
import arena_context_store
import accelerate/plugins/git_filter
import accelerate/types/context_store

proc start_build(store: ContextStore, root: string) =
  ## As a build does, and then stay in the step, where the filter can be used.
  reset_git_lookup(store, root)
  discard swap_current(store)

proc run(command: string): string =
  let (output, code) = execCmdEx(command)
  doAssert code == 0, command & ": " & output
  output.strip

proc commit(repo, message: string) =
  discard run("git -C " & repo & " add -A")
  discard run("git -C " & repo & " -c user.email=t@t -c user.name=t commit -qm " &
              quoteShell(message))

proc sha_of(repo, path: string): string =
  ## The file's object id at HEAD, cut to the filter's fixed length.
  run("git -C " & repo & " rev-parse HEAD:" & path)[0 ..< SHA_LENGTH]

proc scratchRepo(): string =
  ## Two commits: fonts.css in the first, main.css in the second, so
  ## fonts.css is unchanged by HEAD.
  result = getTempDir() / "acc_git_filter_test"
  removeDir(result)
  createDir(result / "site" / "src" / "assets")
  createDir(result / "shared")
  discard run("git -C " & getTempDir() & " init -q " & result)
  writeFile(result / "site" / "src" / "assets" / "fonts.css", "fonts")
  writeFile(result / "shared" / "logo.svg", "<svg/>")
  commit(result, "fonts")
  writeFile(result / "site" / "src" / "assets" / "main.css", "main")
  commit(result, "main")

suite "git_object_id":
  setup:
    let repo = scratchRepo()
    let store = newContextStore()
    start_build(store, repo)

  test "a file reports its object id in the checked-out commit":
    let sha = git_object_id("site/src/assets/fonts.css")
    check sha == sha_of(repo, "site/src/assets/fonts.css")
    check sha.len == SHA_LENGTH
    check sha != git_object_id("site/src/assets/main.css")

  test "the filter renders the sha in a Liquid template":
    let output = render("""{{ "site/src/assets/fonts.css" | git_object_id }}""", newJObject())
    check output == sha_of(repo, "site/src/assets/fonts.css")

  test "a leading slash is accepted":
    check git_object_id("/site/src/assets/fonts.css") == sha_of(repo, "site/src/assets/fonts.css")

  test "a directory reports its tree's id":
    check git_object_id("site/src/assets") == sha_of(repo, "site/src/assets")

  test "the sha is stable across commits that leave the file alone":
    let before = git_object_id("site/src/assets/fonts.css")
    writeFile(repo / "site" / "src" / "assets" / "main.css", "main v2")
    commit(repo, "main v2")
    start_build(store, repo)
    check git_object_id("site/src/assets/fonts.css") == before

  test "a commit changing the file is seen after a reset":
    let before = git_object_id("site/src/assets/fonts.css")
    writeFile(repo / "site" / "src" / "assets" / "fonts.css", "fonts v2")
    commit(repo, "fonts v2")
    # Cached within a build...
    check git_object_id("site/src/assets/fonts.css") == before
    # ...fresh in the next one.
    start_build(store, repo)
    check git_object_id("site/src/assets/fonts.css") == sha_of(repo, "site/src/assets/fonts.css")
    check git_object_id("site/src/assets/fonts.css") != before

  test "uncommitted edits do not change the sha":
    let before = git_object_id("site/src/assets/fonts.css")
    writeFile(repo / "site" / "src" / "assets" / "fonts.css", "dirty")
    start_build(store, repo)
    check git_object_id("site/src/assets/fonts.css") == before

  test "a shallow clone gives the same shas as the full repository":
    let shallow = getTempDir() / "acc_git_filter_shallow"
    removeDir(shallow)
    # A file URL, so that --depth applies: file:///C:/... on Windows.
    let url = when defined(windows): "file:///" & repo.replace('\\', '/')
              else: "file://" & repo
    discard run("git clone -q --depth 1 " & url & " " & shallow)
    check run("git -C " & shallow & " rev-parse --is-shallow-repository") == "true"
    let full_fonts = git_object_id("site/src/assets/fonts.css")
    let full_dir = git_object_id("site/src/assets")
    start_build(store, shallow)
    check git_object_id("site/src/assets/fonts.css") == full_fonts
    check git_object_id("site/src/assets") == full_dir

  test "a file not in the checked-out commit renders empty instead of failing":
    writeFile(repo / "site" / "src" / "assets" / "new.css", "new")
    check git_object_id("site/src/assets/new.css") == ""

  test "a missing file fails the page":
    expect ValueError:
      discard git_object_id("site/src/assets/typo.css")

  test "an empty path fails the page":
    expect ValueError:
      discard render("""{{ undefined_variable | git_object_id }}""", newJObject())

  test "arguments are rejected":
    expect ValueError:
      discard render("""{{ "site/src/assets/fonts.css" | git_object_id: 8 }}""", newJObject())

  test "outside a repository the page fails":
    let outside = getTempDir() / "acc_git_filter_not_a_repo"
    createDir(outside)
    writeFile(outside / "a.css", "a")
    start_build(store, outside)
    # GIT_CEILING_DIRECTORIES stops git finding a repository the temp
    # directory itself might sit in.
    putEnv("GIT_CEILING_DIRECTORIES", getTempDir())
    defer: delEnv("GIT_CEILING_DIRECTORIES")
    expect ValueError:
      discard git_object_id("a.css")

proc renderPage(store: ContextStore, page, source: string): string =
  ## Render as the Liquid engine does: under the page's own consumer.
  discard store.track("@page " & page)
  try:
    result = render(source, newJObject())
  finally:
    store.untrack()

proc staleAfterRefresh(store: ContextStore, files: varargs[string]): HashSet[string] =
  ## What a selective build that changed these files would re-render.
  store.refresh_git_files(files)
  for file in files:
    if store.known_consumer(file_label(file)):
      for id in store.arena.invalidatedBy(store.consumer(file_label(file))):
        result.incl(store.consumer_label(id))

suite "git_object_id dependencies":
  setup:
    let repo = scratchRepo()
    let store = newContextStore()
    let fonts = normalizedPath(repo / "site" / "src" / "assets" / "fonts.css")
    start_build(store, repo)
    discard store.renderPage("index.html", """{{ "site/src/assets/fonts.css" | git_object_id }}""")
    discard store.renderPage("other.html", """{{ "site/src/assets/main.css" | git_object_id }}""")

  test "a commit changing the file invalidates the pages that read its sha":
    writeFile(fonts, "fonts v2")
    commit(repo, "fonts v2")
    start_build(store, repo)
    check store.staleAfterRefresh(fonts) == ["@page index.html"].toHashSet

  test "an uncommitted edit invalidates nothing":
    writeFile(fonts, "dirty")
    start_build(store, repo)
    check store.staleAfterRefresh(fonts).len == 0

  test "an earlier change is not reported again":
    writeFile(fonts, "fonts v2")
    commit(repo, "fonts v2")
    start_build(store, repo)
    check store.staleAfterRefresh(fonts).len == 1
    discard store.renderPage("index.html", """{{ "site/src/assets/fonts.css" | git_object_id }}""")
    # The next build sees the file as changed (an edit), but its sha is
    # the one already rendered.
    writeFile(fonts, "dirty")
    start_build(store, repo)
    check store.staleAfterRefresh(fonts).len == 0

  test "a file nobody looked up costs nothing":
    let unread = normalizedPath(repo / "shared" / "logo.svg")
    check store.staleAfterRefresh(unread).len == 0
    check not store.known_consumer(file_label(unread))

  test "a page that failed on a missing file is invalidated when it appears":
    expect ValueError:
      discard store.renderPage("late.html", """{{ "site/src/assets/late.css" | git_object_id }}""")
    let late = normalizedPath(repo / "site" / "src" / "assets" / "late.css")
    writeFile(late, "late")
    commit(repo, "late")
    start_build(store, repo)
    check store.staleAfterRefresh(late) == ["@page late.html"].toHashSet

  test "a site in a subdirectory takes repository paths, inside and outside it":
    let site = repo / "site"
    let local_store = newContextStore()
    start_build(local_store, site)
    check local_store.renderPage("p.html", """{{ "shared/logo.svg" | git_object_id }}""") ==
      sha_of(repo, "shared/logo.svg")
    let logo = normalizedPath(repo / "shared" / "logo.svg")
    writeFile(logo, "<svg>v2</svg>")
    commit(repo, "logo v2")
    start_build(local_store, site)
    check local_store.staleAfterRefresh(logo) == ["@page p.html"].toHashSet

  test "the shas are invisible to templates and whole-context reads":
    check store.toJson == newJObject()

  test "dependencies survive the context cache":
    let cache = repo / "context.cache"
    store.saveCache(cache, getTime())
    let loaded = loadCache(cache)
    check loaded.isSome
    let cold = loaded.get.store
    writeFile(fonts, "fonts v2")
    commit(repo, "fonts v2")
    start_build(cold, repo)
    check cold.staleAfterRefresh(fonts) == ["@page index.html"].toHashSet

suite "git_object_id finds its site":
  setup:
    let
      repo = scratchRepo()
      own = newContextStore()
      other = newContextStore()
    discard swap_current(nil)

  test "from the step that runs, whichever site was reset last":
    reset_git_lookup(own, repo)
    reset_git_lookup(other, repo / "shared")
    let template_source = """{{ "site/src/assets/fonts.css" | git_object_id }}"""
    with_git_files(own):
      check own.renderPage("a.html", template_source) ==
        sha_of(repo, "site/src/assets/fonts.css")
    check own.known_consumer("@page a.html")
    check own.git.shas.len == 1
    check other.git.shas.len == 0
    check other.consumer_names.len == 0

  test "and not after it, also when the step failed":
    reset_git_lookup(own, repo)
    expect ValueError:
      with_git_files(own): discard git_object_id("site/no/such.css")
    expect ValueError: discard git_object_id("site/src/assets/fonts.css")

  test "a store no build has started on is an error":
    expect ValueError:
      with_git_files(other): discard git_object_id("site/src/assets/fonts.css")
