## The command line of `acc`, and nothing of what it asks for.

import std/[options, os, sequtils, strutils]
import docopt

import ../accelerate
import ./json_log
from ./version import application_version

const help = """
accelerate - static site generator

Usage:
  acc init [options] [ROOT_DIR]
  acc build [options] [ROOT_DIR]
  acc dev [options] [ROOT_DIR]
  acc run <workflow> [options] [ROOT_DIR]
  acc clean [options]
  acc -h | --help
  acc -v | --version

Arguments:
  ROOT_DIR               Project root directory [default: .]
  workflow               Name of a workflow defined in the config

Build/Dev options:
  -c, --config FILE      Config file path [default: acc.yaml]
  -s, --src DIR          Source directory override
  -d, --destination DIR  Destination directory override
  -w, --work DIR         Work directory override
  -b, --build DIR        Build directory override
                         For these four, a relative DIR is below the
                         project root and an absolute one is used as given
  -p, --port PORT        Port for `acc dev`. Without it, the first free
                         port at or above 1331 is used, so several sites
                         can be served at once
  -u, --using STRATEGY   How to find what changed: full, git, mtime
                         [default: full]
  --since REF            Baseline ref for --using=git [default: HEAD]
  --no-cache             Do not load or save the persisted build context
                         (it lives in the work directory and is what
                         selective rebuilds and --using=mtime build on)
  --output MODE          How to write output files: overwrite writes them in
                         place, rename writes a new file and renames it over
                         the old one. `acc dev` overwrites unless told
                         otherwise, every other command renames

Options:
  -l, --log LEVEL        Log level: all, debug, info, warning, error,
                         fatal, silent [default: info]
  --log-format FORMAT    How the log is written to stdout: text, in colour,
                         or json, one object per line (`build` and `run`
                         only) [default: text]
  -m, --show-me ASPECT   Dump internal state as JSON and exit
                         (config, files)
  -h, --help             Print this help message
  -v, --version          Print version information
"""

type
  Action* = enum
    ActionNone, ActionBuild, ActionDev,
    ActionClean, ActionRun, ActionInit

  Command* = object
    action*: Action
    root*: string
    options*: SiteOptions
    workflow*: string
    log_level*: LogLevel
    ## From `--log-format`: "text" or "json".
    log_format*: string
    show_me*: string
    ## How `acc build` finds out what changed: "full" (default), "git", or
    ## "mtime" once the cache carries a baseline.
    strategy*: string
    ## Baseline git ref for the strategy "git".
    since*: string
    ## From `--port`. When unset the dev server takes the first free port at
    ## or above the default, so several sites can be served at once; an
    ## explicit value is used as given or not at all.
    port*: Option[int]

proc fail*(message: string) {.noreturn.} =
  ## Stop with exit code 1, saying why on stderr, and in the log's end record
  ## under `--log-format json`.
  stderr.writeLine message
  leave(1, message)

proc parse_command_line*(argv = commandLineParams()): Command =
  let
    version_string = "Accelerate " & application_version & ", built at " & CompileDate & " " & CompileTime & " using Nim " & NimVersion
    args = docopt(help, argv, version = version_string)

  proc given(name: string): string =
    if args[name]: $args[name] else: ""

  result.root = if args["ROOT_DIR"]: absolutePath(normalizedPath($args["ROOT_DIR"]))
                else: getCurrentDir()

  if args["init"]: result.action = ActionInit
  elif args["build"]: result.action = ActionBuild
  elif args["dev"]: result.action = ActionDev
  elif args["run"]:
    result.action = ActionRun
    result.workflow = $args["<workflow>"]
  elif args["clean"]: result.action = ActionClean

  # Left as none when not given, so the dev server scans for a free one;
  # docopt must therefore declare no default of its own.
  let port = given("--port")
  if port != "":
    let number = try: parseInt(port)
                 except ValueError: fail("Invalid --port " & port & ": not a number")
    if number < 1 or number > 65535:
      fail("Invalid --port " & port & ": outside 1-65535")
    result.port = some(number)

  result.strategy = if args["--using"]: $args["--using"] else: "full"
  result.since = if args["--since"]: $args["--since"] else: "HEAD"
  result.show_me = given("--show-me")

  case toLowerAscii($args["--log"])
  of "all": result.log_level = lvlAll
  of "debug": result.log_level = lvlDebug
  of "info": result.log_level = lvlInfo
  of "warning": result.log_level = lvlWarn
  of "error": result.log_level = lvlError
  of "fatal": result.log_level = lvlFatal
  of "silent": result.log_level = lvlNone
  else: discard

  result.log_format = toLowerAscii($args["--log-format"])
  case result.log_format
  of "text": discard
  of "json":
    if result.action notin {ActionBuild, ActionRun}:
      fail("--log-format json is for `acc build` and `acc run` only")
    if result.show_me != "":
      fail("--log-format json cannot be combined with --show-me")
  else:
    fail("Invalid --log-format " & $args["--log-format"] & ": expected text or json")

  # A directory is passed on as given, so that it means what the same value in
  # acc.yaml does: `read_config` keeps an absolute one and puts a relative one
  # below the root.
  result.options = SiteOptions(
    config: $args["--config"],
    source: given("--src"),
    destination: given("--destination"),
    work: given("--work"),
    build: given("--build"),
    use_cache: not bool(args["--no-cache"]),
    # Nothing shares the files a dev server writes, while a production build's
    # may be hardlinked into earlier releases.
    output: (if result.action == ActionDev: OutputOverwrite else: OutputRename),
    working_directory: getCurrentDir(),
    # Under --log-format json a command step's output is read and logged, a
    # line per entry, as for a program that has acc inside it. Then a
    # workflow's env: reaches commands as their environment, not the process's.
    owns_process: result.log_format != "json")
  let mode = given("--output")
  if mode != "":
    try:
      result.options.output = parseEnum[OutputMode](mode)
    except ValueError:
      fail("Invalid --output " & mode & ": expected " & OutputMode.toSeq.join(" or "))

proc overrides*(command: Command): Directories =
  ## The directories given on the command line, for `read_config`.
  Directories(src: command.options.source,
              destination: command.options.destination,
              work: command.options.work, build: command.options.build)
