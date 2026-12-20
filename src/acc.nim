## The `acc` command: arguments, finding out what changed, the terminal and
## the exit code. Everything that builds is in `accelerate`.

import std/[json, options, os, sequtils, times]

import ./accelerate
import ./accelerate/logger
import ./accelerate/config
import ./acc/[changes, cli]
import ./accelerate/action/run_workflow
import ./acc/[clean, dev_server, init]
import ./accelerate/types/render_state/file_list

proc ctrl_c_handler() {.noconv.} =
  notice "Force quit."
  quit 0

proc config_as_json(command: Command, config: Config): JsonNode =
  ## The config with what the command line adds to it.
  result = newJObject()
  for key, value in %config:
    result[key] = value
    case key
    of "manifest_version":
      result["action"] = %($command.action)
      result["log_level"] = %($command.log_level)
    of "directories":
      if command.workflow != "": result["run_workflow"] = %command.workflow
    else: discard

proc show_me(command: Command, config: Config) =
  case command.show_me:
  of "config":
    echo pretty(command.config_as_json(config))
  of "files":
    # Every workflow with steps that `acc build` would run, in run order,
    # with the source files its globs match.
    var
      seen: seq[string] = @[]
      leaves: seq[Workflow] = @[]
    proc collect(wf: Workflow) =
      if wf.name in seen: return
      seen.add wf.name
      if wf.isComposition:
        for name in wf.workflows:
          collect(findWorkflow(config, name))
      elif wf.isLeaf:
        leaves.add wf

    var roots = config.workflows.filterIt(it.name == "build")
    if roots.len == 0:
      roots = config.workflows
    for wf in roots:
      collect(wf)

    let source_files = init_source_files(config)
    var files = newJObject()
    for wf in leaves:
      files[wf.name] = %init_file_list(config, wf.steps, source_files)
    echo pretty(files)
  else:
    echo "Unknown --show-me aspect: \"" & command.show_me & "\""
    echo "Available: config, files"
  quit(0)

proc finish(built: BuildResult) =
  ## The error is reported also when the log is silent.
  if built.failed:
    fail("Build failed: " & built.message)

proc build(site: Site, command: Command) =
  # Taken before anything looks for changes, so that what is saved meanwhile
  # is found by the next build.
  let now = getTime()
  case command.strategy
  of "", "full":
    finish site.build(found_at = now)
  of "git":
    let changes = try: gitChangeSet(site.directories, command.since)
                  except ValueError as e: fail(e.msg)
    finish site.build(changes.changed, changes.removed, now)
  of "mtime":
    if site.previous_build.isSome:
      let changes = mtimeChangeSet(site.directories, site.previous_build.get,
                                   site.loaded_content)
      finish site.build(changes.changed, changes.removed, now)
    elif site.cache_problem != "":
      notice "Building everything: no previous build to continue from."
      finish site.build(found_at = now)
    else:
      error "--using=mtime compares against a cached previous build, and there is none yet."
      quit(1)
  else:
    error "Unknown change strategy: ", command.strategy,
      " (expected full, git or mtime)"
    quit(1)

proc run(site: Site, name: string) =
  if name == "":
    error "No workflow specified. Use: acc run <workflow_name>"
    return
  notice "Running workflow: ", name
  if not site.config.workflows.anyIt(it.name == name):
    error "Workflow '", name, "' not found in config"
    return
  finish site.run_workflow(name)

proc main() =
  setControlCHook( ctrl_c_handler )
  init_logger()

  var command = parse_command_line()
  set_log_level( command.log_level )

  # `acc init` writes the config, so it does not read one. The other commands
  # do without one as well.
  let config =
    if command.action == ActionInit:
      Config(directories: Directories(root: command.root))
    else:
      try: read_config(command.root, command.options.config, Directories(
        src: command.options.source, destination: command.options.destination,
        work: command.options.work, build: command.options.build), required = false)
      except SiteError as e: fail(e.msg)

  # Without the cache, or the directories it needs, nothing is known of the
  # output directory, and git's word is taken for what changed in it.
  command.options.trust_output = not command.options.use_cache or
    config.directories.work == "" or config.directories.destination == ""

  let site = open_site(config, command.options)

  if command.show_me != "":
    command.show_me(site.config)

  case command.action:
  of ActionDev: site.dev_server(command.port)
  of ActionBuild: site.build(command)
  of ActionTest: debug "Running test"
  of ActionClean: site.config.clean()
  of ActionRun: site.run(command.workflow)
  of ActionInit: init(command.root)
  of ActionNone: discard

  quit(0)

when isMainModule:
  main()
