## A program that uses acc as docs/library.md describes it, with nothing of
## acc imported but `accelerate`: what it does must be in the public API.

import std/[json, os, tempfiles, unittest]

import accelerate

proc write(path, content: string) =
  createDir(path.parentDir)
  writeFile(path, content)

suite "a host that reads the config itself":
  setup:
    let root = createTempDir("acc_library_host", "").expandFilename
    write(root / "acc.yaml", "manifest_version: v1\n" &
      "directories: {src: src, content: content, destination: public, work: work}\n" &
      "workflows:\n  - name: build\n    steps:\n" &
      "      - {module: '@yaml', glob: '**/*.yaml'}\n")
    write(root / "content/posts.yaml", "first: {title: Hello}\n")
    createDir(root / "src")

  teardown:
    removeDir(root)

  test "read_config, then open_site with that config":
    let config = read_config(root, "acc.yaml", Directories(destination: "out"))
    check config.directories.destination == root / "out"
    let site = open_site(config, SiteOptions())
    let built = site.build()
    checkpoint built.message
    check not built.failed
    check site.context == %*{"posts": {"first": {"title": "Hello"}}}

  test "read_config raises SiteError for a file without manifest_version":
    write(root / "other.yaml", "directories: {src: src}\n")
    expect SiteError:
      discard read_config(root, "other.yaml")
