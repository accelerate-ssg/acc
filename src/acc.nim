import json
import std/[times, options, sequtils]

import global_state
import logger
import config
import change_set
import build_id
import action/[build,test,clean,run,dev_server,init,run_workflow]
import action/internal_functions/yaml_loader
import types/render_state/file_list
import plugins/registry
import plugins/mustache_engine
import plugins/liquid_engine

proc ctrl_c_handler() {.noconv.} =
  notice "Force quit."
  quit 0

proc showMe(aspect: string) =
  case aspect:
  of "config":
    echo pretty(%state.config)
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
          collect(findWorkflow(state.config, name))
      elif wf.isLeaf:
        leaves.add wf

    var roots = state.config.workflows.filterIt(it.name == "build")
    if roots.len == 0:
      roots = state.config.workflows
    for wf in roots:
      collect(wf)

    let source_files = init_source_files(state.config)
    var files = newJObject()
    for wf in leaves:
      files[wf.name] = %init_file_list(state.config, wf.steps, source_files)
    echo pretty(files)
  else:
    echo "Unknown --show-me aspect: \"" & aspect & "\""
    echo "Available: config, files"
  quit(0)

proc main() =
  setControlCHook( ctrl_c_handler )
  init_logger()

  state.config = parseCliArgs()
  set_log_level( logger.LogLevel(ord(state.config.logLevel)) )

  # Register built-in template engines
  registerEngine("mustache", mustache_engine.plugin)
  registerEngine("liquid", liquid_engine.plugin)
  applyEngineGlobs(state.config)

  # Register content loaders on the context's arena
  registerContentLoaders()

  if state.config.showMe != "":
    showMe(state.config.showMe)

  initScriptRunners()

  case state.config.action:
  of ActionDev: state.dev_server()
  of ActionBuild:
    let stamp = getTime()

    # Cached by default: pick up where the last build left off, so the
    # loader merges instead of rebuilding, selective builds know what the
    # previous build read, and mtime has a baseline.
    let cached_stamp = state.load_context_cache()

    case state.config.changeStrategy
    of "", "full":
      state.build()
    of "git":
      if state.config.useCache and state.config.keeps_build_id and
         cached_stamp.isNone:
        # Nothing tells what the output directory holds, so there is nothing
        # to narrow against.
        notice "Building everything: no previous build to continue from."
        state.build()
      else:
        state.build(gitChangeSet(state.config, state.config.changeSince))
    of "mtime":
      if cached_stamp.isSome:
        state.build(mtimeChangeSet(state.config, cached_stamp.get, loaded_content()))
      elif state.has_context_cache:
        notice "Building everything: no previous build to continue from."
        state.build()
      else:
        error "--using=mtime compares against a cached previous build, and there is none yet."
        quit(1)
    else:
      error "Unknown change strategy: ", state.config.changeStrategy,
        " (expected full, git or mtime)"
      quit(1)

    state.save_context_cache(stamp)
  of ActionTest: state.test()
  of ActionClean: state.clean()
  of ActionRun: state.run()
  of ActionInit: state.init()
  of ActionNone: discard

  quit(0)

when isMainModule:
  main()
