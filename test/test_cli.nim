import unittest, os, osproc, strutils

import accelerate/config
from acc/cli import parse_command_line, overrides

# Run as `test_cli parse <arguments>`, the program only parses them, for the
# tests of what is refused: a refusal ends the process.
if paramCount() > 0 and paramStr(1) == "parse":
  let command = parse_command_line(commandLineParams()[1 .. ^1])
  stdout.write command.log_format
  quit(0)

proc parsed_apart(arguments: string): tuple[output: string, code: int] =
  ## What parsing `arguments` in a process of its own writes, and its exit code.
  let (output, code) = execCmdEx(quoteShell(getAppFilename()) & " parse " &
                                 arguments & " 2>&1")
  (output.strip, code)

proc os_path(path: string): string =
  ## A path written with `/`, as the OS writes it: with \ on Windows.
  path.replace('/', DirSep)

# ============================================================================
# CLI helper function tests
# ============================================================================

suite "resolveDir":

  test "empty value returns empty string":
    check resolveDir("/root", "") == ""

  test "relative path is resolved against root":
    let result = resolveDir("/root", "src")
    check result == os_path("/root/src")

  test "nested relative path is resolved":
    let result = resolveDir("/root", "a/b/c")
    check result == os_path("/root/a/b/c")

  test "dot-relative paths are normalized":
    let result = resolveDir("/root", "./src")
    check result == os_path("/root/src")

  test "parent-relative paths are normalized":
    let result = resolveDir("/root/sub", "../other")
    check result == os_path("/root/other")

  test "an absolute path is kept":
    check resolveDir("/root", "/srv/../output/") == os_path("/output")

suite "read_config":
  setup:
    let root = getTempDir() / "acc_read_config_test"
    createDir(root)
    writeFile(root / "acc.yaml", "manifest_version: v1\ndirectories:\n  src: src\n  work: /var/work\n")

  teardown:
    removeDir(root)

  test "every directory is absolute, and an override goes first":
    let dirs = read_config(root, "acc.yaml", Directories(destination: "out", build: "/b")).directories
    check dirs.root == root
    check dirs.src == root / "src"
    # An absolute directory in the config is kept as written, and one given
    # as an override is normalized, which writes it with \ on Windows.
    check dirs.work == "/var/work"
    check dirs.destination == root / "out"
    check dirs.build == os_path("/b")
    check dirs.content == ""

  test "a missing or malformed file is an error that names it":
    expect SiteError: discard read_config(root, "other.yaml")
    check read_config(root, "other.yaml", required = false).directories.src == ""
    writeFile(root / "acc.yaml", "manifest_version: v1\ndirectories: [a]\n")
    try:
      discard read_config(root, "acc.yaml")
      check false
    except SiteError as e:
      check root / "acc.yaml" in e.msg

suite "Directory flags":
  # What `main` in acc.nim does with them: parse, then `read_config`.
  setup:
    let
      root = getTempDir() / "acc_directory_flags_test"
      elsewhere = getTempDir() / "acc_directory_flags_elsewhere"
    createDir(root)
    writeFile(root / "acc.yaml",
      "manifest_version: v1\ndirectories:\n  src: src\n  destination: public\n  work: .work\n  build: .build\n")

  teardown:
    removeDir(root)

  proc directories(argv: seq[string]): Directories =
    let command = parse_command_line(argv)
    read_config(command.root, command.options.config, command.overrides).directories

  test "an absolute directory is used as given":
    let command = parse_command_line(@["build",
      "-s", elsewhere / "src", "--destination", elsewhere / "out",
      "-w", elsewhere / "work", "--build=" & elsewhere / "build", root])
    check command.options.source == elsewhere / "src"
    check command.options.destination == elsewhere / "out"
    check command.options.work == elsewhere / "work"
    check command.options.build == elsewhere / "build"
    let dirs = read_config(command.root, command.options.config,
                           command.overrides).directories
    check dirs.root == root
    check dirs.src == elsewhere / "src"
    check dirs.destination == elsewhere / "out"
    check dirs.work == elsewhere / "work"
    check dirs.build == elsewhere / "build"

  test "an absolute directory is normalized, and not put below the root":
    let dirs = directories(@["build", "-d", elsewhere / "a/../out/", root])
    check dirs.destination == elsewhere / "out"
    check not dirs.destination.startsWith(root)

  test "a relative directory is below the root, not the working directory":
    let dirs = directories(@["build", "-s", "site", "-d", "dist/www",
                             "-w", "./tmp/work", "-b", "a/../b", root])
    check dirs.src == root / "site"
    check dirs.destination == root / "dist/www"
    check dirs.work == root / "tmp/work"
    check dirs.build == root / "b"

  test "a directory not given is the config's":
    let dirs = directories(@["build", "-d", elsewhere, root])
    check dirs.destination == elsewhere
    check dirs.src == root / "src"
    check dirs.work == root / ".work"
    check dirs.build == root / ".build"

  test "the flags are parsed the same for every command":
    for action in ["dev", "clean"]:
      let argv = if action == "clean": @[action, "-d", elsewhere]
                 else: @[action, "-d", elsewhere, root]
      check parse_command_line(argv).options.destination == elsewhere


# ============================================================================
# Config precedence tests (config file + manual overrides)
# ============================================================================

suite "Config precedence":

  test "config file sets directory values":
    let yamlStr = """
manifest_version: v1
directories:
  src: "source"
  destination: "dist"
  build: ".build"
"""
    let config = loadConfig(yamlStr)
    check config.directories.src == "source"
    check config.directories.destination == "dist"
    check config.directories.build == ".build"

  test "CLI override replaces config file value":
    var config = loadConfig("""
manifest_version: v1
directories:
  src: "source"
  destination: "dist"
""")
    let root = "/project"
    # Simulate CLI override: --src custom_src
    config.directories.src = resolveDir(root, "custom_src")
    check config.directories.src == os_path("/project/custom_src")

  test "config file value preserved when no CLI override":
    let config = loadConfig("""
manifest_version: v1
directories:
  src: "source"
""")
    # Without CLI override, the config value stays as-is (relative)
    check config.directories.src == "source"

  test "empty config + no CLI override gives empty directories":
    let config = loadConfig("""
manifest_version: v1
""")
    check config.directories.src == ""
    check config.directories.destination == ""
    check config.directories.content == ""

suite "Step kind determination":

  test "module step":
    let step = Step(module: "@copy")
    check step.stepKind == "module"

  test "script step":
    let step = Step(script: "build.sh")
    check step.stepKind == "script"

  test "command step":
    let step = Step(command: "echo hello")
    check step.stepKind == "command"

  test "empty step is unknown":
    let step = Step()
    check step.stepKind == "unknown"

  test "module takes priority over command":
    # If both are set, module wins (checked first)
    let step = Step(module: "@copy", command: "echo")
    check step.stepKind == "module"


suite "Workflow predicates":

  test "leaf workflow has steps":
    let wf = Workflow(name: "build", steps: @[Step(command: "echo")])
    check wf.isLeaf
    check not wf.isComposition

  test "composition workflow has sub-workflows":
    let wf = Workflow(name: "pipeline", workflows: @["build", "deploy"])
    check wf.isComposition
    check not wf.isLeaf

  test "empty workflow is neither leaf nor composition":
    let wf = Workflow(name: "empty")
    check not wf.isLeaf
    check not wf.isComposition

suite "--log-format":

  test "is text unless it is given":
    check parse_command_line(@["build"]).log_format == "text"
    check parse_command_line(@["dev"]).log_format == "text"

  test "is json for build and run":
    check parse_command_line(@["build", "--log-format", "json"]).log_format == "json"
    check parse_command_line(@["run", "posts", "--log-format=json"]).log_format == "json"
    check parse_command_line(@["build", "--log-format", "text"]).log_format == "text"

  test "json is refused for the other commands":
    for action in ["dev", "clean", "init"]:
      let (output, code) = parsed_apart(action & " --log-format json")
      check code == 1
      check "for `acc build` and `acc run` only" in output

  test "json is refused with --show-me":
    let (output, code) = parsed_apart("build --log-format json --show-me config")
    check code == 1
    check "cannot be combined with --show-me" in output

  test "an unknown format is refused":
    let (output, code) = parsed_apart("build --log-format yaml")
    check code == 1
    check "Invalid --log-format yaml: expected text or json" in output

  test "what is not refused goes on":
    check parsed_apart("build --log-format json") == ("json", 0)
