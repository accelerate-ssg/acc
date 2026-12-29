import os, json, sequtils, sets, strutils, tables, times, options
import ../portable_path

import ../logger
import ../state as state_module
import ../config
import ../run_command
import ../output
import ../render_filter
import ../script/[engine, state_host]
import ./internal_functions/[copy, yaml_loader, markdown_renderer, postprocess]
import ./internal_functions/step_helpers as sh
import ../plugins/registry
import ../plugins/git_filter
import ../workflow_condition
import ../types/render_state/calculate

proc setWorkflowEnv(state: State, workflow: Workflow) =
  for envEntry in workflow.env:
    let parts = envEntry.split('=', 1)
    if parts.len == 2:
      state.set_env(parts[0].strip, parts[1].strip)

proc runModuleStep(step: Step, state: State) =
  let moduleName = step.module.strip
  let name = if moduleName.startsWith("@"): moduleName[1..^1] else: moduleName
  notice "Running module: ", name

  # When the content was loaded in this same workflow.
  if step.works_on_pages: state.settle_context()

  # Check plugin registry first (template engines)
  if hasEngine(name):
    let engine = getEngine(name)
    with_git_files(state.context):
      engine.run(step, state)
    return

  # Built-in modules
  case name:
  of "copy":
    copy.run(step, state)
  of "yaml":
    yaml_loader.run(step, state)
  of "markdown":
    markdown_renderer.run(step, state)
  of "postprocess":
    postprocess.run(step, state)
  else:
    raise newException(ValueError, "Unknown module: " & step.module)

proc runCommandStep(step: Step, state: State) =
  let command = step.command
  notice "Running command: ", command

  let exitCode = run_command(command, state.commands)
  if exitCode != 0:
    let msg = "Command failed with exit code " & $exitCode & ": " & command
    if step.onFailure.isSome and step.onFailure.get == "continue":
      warn msg
    else:
      raise newException(OSError, msg)

proc runScriptStep(step: Step, state: State) =
  let scriptPath = step.script
  notice "Running script: ", scriptPath

  let resolvedPath = if scriptPath.isAbsolute: scriptPath
                     else: state.resolve(state.config.directories.scripts / scriptPath)

  if not resolvedPath.fileExists:
    raise newException(IOError, "Script not found: " & resolvedPath)

  let ext = resolvedPath.splitFile.ext.toLowerAscii
  case ext:
  of ".js", ".mjs":
    let engine = new_engine()
    defer:
      if engine.changes_files: state.command_ran = true
      engine.close()
    try:
      let value = engine.run_script(resolvedPath, state.read_source(resolvedPath),
                                    new_state_host(state.context, writable = true),
                                    state.commands)
      debug "Script result: ", $value
      # Otherwise `settle_context` finds these, when all scripts are done.
      if not state.context.sets_aside and not state.render_filter.all:
        state.add_written_by("@step " & step.stepLabel)
    except ScriptError as e:
      error e.stacktrace
      raise
  else:
    raise newException(ValueError,
      "Only .js and .mjs scripts can be run: " & resolvedPath)

proc reads_output(step: Step, state: State): bool =
  ## Whether a step may look for the pages rendered so far on disk. A command or
  ## a script can read anything. A module reads only its own directories, which
  ## matters when one of them is inside the output directory or around it.
  let directories = state.config.directories
  var read: seq[string]
  case step.stepKind
  of "command", "script":
    return true
  else:
    let name = step.module.strip.strip(trailing = false, chars = {'@'})
    case name
    of "copy", "markdown": discard  # @copy leaves the output directory out
    of "yaml": read.add(directories.content)
    of "postprocess": read.add(directories.scripts)
    else:
      read.add(directories.src)
      for dir in step.partial_dirs:
        read.add(if dir.isAbsolute: dir else: directories.root / dir)
      # @mustache looks for partials below the root as well, which nearly
      # always has the output directory in it. Only a page that is a partial
      # itself matters there.
      if toSeq(state.pages.keys).anyIt(it.endsWith(".mustache")): return true
  let destination = state.resolve(directories.destination)
  for dir in read:
    if dir == "": continue
    let dir = state.resolve(dir)
    if dir.isRelativeTo(destination) or destination.isRelativeTo(dir): return true

proc runStep*(step: Step, state: State) =
  if step.comment != "":
    info step.comment

  state.current_step = step

  # Outside of the step's own error handling: a page that cannot be written
  # fails the build, also when the step may fail.
  if state.pages.len > 0 and step.reads_output(state): state.write_pages()

  let
    startTime = cpuTime()
    failures_before = state.failures.len

  # Attribute the step's context accesses to a step-level consumer.
  # Finer consumers (one per loaded file, later one per rendered page)
  # push on top of this inside the step.
  discard state.context.track("@step " & stepLabel(step))
  # Only these leave the context as `@yaml` loaded it, so `@markdown` can
  # convert what `@yaml` noted rather than walk the whole context.
  if not (step.stepKind == "module" and
          step.module.strip in ["@yaml", "@copy", "@markdown", "@mustache", "@liquid"]):
    state.markdown_sources_complete = false
  try:
    let kind = step.stepKind
    case kind:
    of "module":
      runModuleStep(step, state)
    of "command":
      runCommandStep(step, state)
    of "script":
      runScriptStep(step, state)
    else:
      error "Unknown step kind: ", kind
  except CatchableError as e:
    # on_failure: continue turns a failed step into a warning, for any
    # step kind — engines already contain failures to single pages and
    # re-raise a summary, so this decides whether that summary stops the
    # workflow.
    if step.onFailure.isSome and step.onFailure.get == "continue":
      warn "Step failed, continuing: ", stepLabel(step), ": ", e.msg
      state.failures.setLen(failures_before)
    else:
      # Nothing is there when it was not single pages that failed.
      if state.failures.len == failures_before:
        state.failures.add(BuildFailure(step: stepLabel(step), message: e.msg))
      raise
  finally:
    state.context.untrack()
    # It may have written templates, content or scripts, whether or not it
    # succeeded.
    if step.stepKind in ["command", "script"]: state.recheck_sources()
    if step.stepKind == "command": state.command_ran = true

  let elapsed = cpuTime() - startTime
  debug "Step completed in ", $(elapsed * 1000).int, "ms"

proc pages_are_unaffected(state: State, page_globs: seq[Glob]): bool =
  ## Whether the workflow with these templates would route the same pages as in
  ## the build before and render none of them. Only asked of a build that knows
  ## all the content that changed, which `@yaml` has then loaded already.
  if state.render_filter.all or not state.loads_changes_only or
     state.command_ran or state.context_changed or
     state.changed_content.len > 0:
    return false
  for source in state.changed_sources & state.removed_sources:
    if page_globs.anyIt(source.matches(it)): return false
  # Nor is there a page that shows the id of a changed file, or that a failed
  # build has left.
  state.compute_stale()
  if state.render_filter.all or state.render_filter.pages.len > 0:
    return false
  # A workflow whose condition was not met the last time has no pages yet.
  state.context.previous_outputs.anyIt(
    (let source = it.source; page_globs.anyIt(source.matches(it))))

proc runWorkflow*(state: State, workflow: Workflow, depth: int = 0) =
  let indent = "  ".repeat(depth)
  notice indent, "Workflow: ", workflow.name

  # Evaluate condition
  if state.pages.len > 0 and workflow.`if`.tests_files(state.env):
    state.write_pages()
  if not evaluateCondition(workflow.`if`, state.env, state.working_directory):
    info indent, "Condition not met, skipping: ", workflow.`if`
    return

  # Set environment variables
  state.setWorkflowEnv(workflow)

  state.current_workflow = workflow

  if workflow.isComposition:
    # Run referenced workflows in sequence
    for workflowName in workflow.workflows:
      let childWorkflow = findWorkflow(state.config, workflowName)
      runWorkflow(state, childWorkflow, depth + 1)

  elif workflow.isLeaf:
    # The files that get rendered, for a workflow that does that at all.
    var page_globs: seq[Glob]
    for step in workflow.steps:
      if step.module != "" and hasEngine(step.module): page_globs.add(sh.glob(step))

    if workflow.works_on_pages: state.settle_context()

    # Before anything is tracked: the steps that are left out keep the record
    # of what they read when they last ran.
    if page_globs.len > 0 and state.pages_are_unaffected(page_globs):
      info indent, "No page of this workflow is affected"
      state.render_state = @[]
      for entry in state.context.previous_outputs:
        if page_globs.anyIt(entry.source.matches(it)): state.routed_outputs.add(entry)
      for step in workflow.steps:
        if step.module == "" or not hasEngine(step.module): runStep(step, state)
      return

    # Calculate render state for this workflow's steps. The router's
    # context reads are attributed to a per-workflow router consumer. No
    # page is rendered for them, since the routes are calculated and
    # compared again in every build, but a script that writes what only the
    # router read still sets `context_changed` through them
    # (`add_written_by`), so that `pages_are_unaffected` does not skip the
    # routing.
    discard state.context.track("@router " & workflow.name)
    try:
      state.render_state =
        if page_globs.len == 0: @[]
        else: calculate_render_state(state.config, workflow.steps, state.context, state.source_files)
    finally:
      state.context.untrack()
    # Only a rendering step's pages are routes. A @copy or @yaml step has a
    # render state too — the router names every file it is handed by the
    # rule of the engine for its extension, or by the default one that makes
    # `a.jpg` `a.html`, whichever step's glob pulled it in — but nothing writes
    # those, so recording them filled the route table with pairs like
    # (assets/images/a.jpg, assets/images/a.html). Every pre-0.2 site has a
    # copy-only workflow, since convertLegacyConfig makes one workflow per
    # build: entry, so this was the normal case rather than an edge one.
    #
    # The phantoms were invisible to the page diff in render_filter, whose
    # globs never match an asset, and a trap for anything whose glob does:
    # the copy step's route-set diff reported 27 removals that had never
    # existed on a site with 27 assets before this was understood.
    #
    # @copy records its own routes directly, so excluding them here loses
    # nothing it needs.
    var renders: Table[string, bool]  # by source file, which can have many pages
    for item in state.render_state:
      if item.source_path notin renders:
        renders[item.source_path] = page_globs.anyIt(item.source_path.matches(it))
      if renders[item.source_path]:
        state.routed_outputs.add((item.source_path, item.output_path))

    # Run steps
    for step in workflow.steps:
      runStep(step, state)

  else:
    warn indent, "Workflow '", workflow.name, "' has no steps or sub-workflows"

proc runAllWorkflows*(state: State) =
  for workflow in state.config.workflows:
    runWorkflow(state, workflow)
