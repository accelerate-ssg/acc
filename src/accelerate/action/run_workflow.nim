import os, json, sequtils, sets, strutils, tables, times, options
import std/monotimes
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

proc module_name(step: Step): string =
  let moduleName = step.module.strip
  if moduleName.startsWith("@"): moduleName[1..^1] else: moduleName

proc runModuleStep(step: Step, state: State) =
  let name = step.module_name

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

proc runCommandStep(step: Step, state: State): string =
  ## The message of a failure that `on_failure: continue` lets pass, or "".
  let command = step.command

  let exitCode = run_command(command, state.commands)
  if exitCode != 0:
    let msg = "Command failed with exit code " & $exitCode & ": " & command
    if step.onFailure.isSome and step.onFailure.get == "continue":
      warn msg, {exit_code: exitCode, command: command, error: msg}
      return msg
    else:
      raise newException(OSError, msg)

proc runScriptStep(step: Step, state: State) =
  let scriptPath = step.script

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
                                    new_state_host(state.context, writable = true,
                                                   script = scriptPath),
                                    state.commands)
      debug "Script result: ", result = $value
      # Otherwise `settle_context` finds these, when all scripts are done.
      if not state.context.sets_aside and not state.render_filter.all:
        state.add_written_by("@step " & step.stepLabel)
    except ScriptError as e:
      error e.stacktrace, {error: e.msg, script: scriptPath}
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

proc perform_step(step: Step, state: State): string

proc milliseconds_since(start: MonoTime): int =
  ## Wall time, which a step that waits on a command spends too.
  (getMonoTime() - start).inMilliseconds.int

proc runStep*(step: Step, state: State) =
  ## `perform_step`, with what it logs marked as part of the step, between a
  ## `step_start` and a `step_end` entry.
  let
    outer = enter_step(stepLabel(step))
    kind = step.stepKind
    start = getMonoTime()
  var
    status = "failed"
    message = ""
  try:
    if step.comment != "":
      info step.comment, {comment: step.comment}
    case kind
    of "module":
      notice "Running module: ", module = step.module_name,
        {event: "step_start", kind: kind}
    of "command":
      notice "Running command: ", command = step.command,
        {event: "step_start", kind: kind}
    of "script":
      notice "Running script: ", script = step.script,
        {event: "step_start", kind: kind}
    else:
      notice {event: "step_start", kind: kind}
    try:
      message = perform_step(step, state)
      status = if message == "": "ok" else: "continued"
    except CatchableError as e:
      message = e.msg
      raise
  finally:
    let ms = milliseconds_since(start)
    if message == "":
      notice {event: "step_end", status: status, duration_ms: ms}
    else:
      notice {event: "step_end", status: status, duration_ms: ms,
              error: message}
    leave_step(outer)

proc perform_step(step: Step, state: State): string =
  ## The message of a failure that `on_failure: continue` let pass, or "".
  state.current_step = step

  # Outside of the step's own error handling: a page that cannot be written
  # fails the build, also when the step may fail.
  if state.pages.len > 0 and step.reads_output(state): state.write_pages()

  let
    start = getMonoTime()
    failures_before = state.failures.len

  # Attribute the step's context accesses to a step-level consumer.
  # Finer consumers (one per loaded file, later one per rendered page)
  # push on top of this inside the step.
  discard state.context.track("@step " & stepLabel(step))
  try:
    let kind = step.stepKind
    case kind:
    of "module":
      runModuleStep(step, state)
    of "command":
      result = runCommandStep(step, state)
    of "script":
      runScriptStep(step, state)
    else:
      error "Unknown step kind: ", kind = kind
  except CatchableError as e:
    # on_failure: continue turns a failed step into a warning, for any
    # step kind — engines already contain failures to single pages and
    # re-raise a summary, so this decides whether that summary stops the
    # workflow.
    if step.onFailure.isSome and step.onFailure.get == "continue":
      warn "Step failed, continuing: ", stepLabel(step), ": ", error = e.msg
      state.failures.setLen(failures_before)
      result = e.msg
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

  # Without the pages written before it, which its `step_end` counts.
  debug "Step completed in ", duration_ms = milliseconds_since(start), "ms"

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

proc perform_workflow(state: State, workflow: Workflow, depth: int): string

proc runWorkflow*(state: State, workflow: Workflow, depth: int = 0) =
  ## `perform_workflow`, with what it logs marked as part of the workflow,
  ## between a `workflow_start` and a `workflow_end` entry.
  enter_workflow(workflow.name)
  let start = getMonoTime()
  var
    status = "failed"
    reason = ""
  try:
    notice "  ".repeat(depth), "Workflow: ", workflow = workflow.name,
      {event: "workflow_start", depth: depth}
    reason = perform_workflow(state, workflow, depth)
    status = if reason == "": "ok" else: "skipped"
  finally:
    let ms = milliseconds_since(start)
    if reason == "":
      notice {event: "workflow_end", status: status, duration_ms: ms}
    else:
      notice {event: "workflow_end", status: status, duration_ms: ms,
              reason: reason}
    leave_workflow()

proc perform_workflow(state: State, workflow: Workflow, depth: int): string =
  ## Why the workflow was skipped, or "" when it ran.
  let indent = "  ".repeat(depth)

  # Evaluate condition
  if state.pages.len > 0 and workflow.`if`.tests_files(state.env):
    state.write_pages()
  if not evaluateCondition(workflow.`if`, state.env, state.working_directory):
    info indent, "Condition not met, skipping: ", condition = workflow.`if`
    return "condition not met"

  # Set environment variables
  state.setWorkflowEnv(workflow)

  state.current_workflow = workflow

  if workflow.isComposition:
    # Run referenced workflows in sequence
    for workflowName in workflow.workflows:
      let childWorkflow = findWorkflow(state.config, workflowName)
      runWorkflow(state, childWorkflow, depth + 1)

  elif workflow.isLeaf:
    # The steps that render pages and the files they render. Only those are
    # routed; @copy records its own routes.
    var
      page_steps: seq[Step]
      page_globs: seq[Glob]
    for step in workflow.steps:
      if step.module != "" and hasEngine(step.module):
        page_steps.add(step)
        page_globs.add(sh.glob(step))

    if workflow.works_on_pages: state.settle_context()

    # Before anything is tracked: the steps that are left out keep the record
    # of what they read when they last ran.
    if page_globs.len > 0 and state.pages_are_unaffected(page_globs):
      info indent, "No page of this workflow is affected"
      result = "no page affected"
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
        else: calculate_render_state(state.config, page_steps, state.context, state.source_files)
    finally:
      state.context.untrack()
    for item in state.render_state:
      state.routed_outputs.add((item.source_path, item.output_path))

    # Run steps
    for step in workflow.steps:
      runStep(step, state)

  else:
    warn indent, "Workflow '", workflow = workflow.name,
      "' has no steps or sub-workflows"

proc runAllWorkflows*(state: State) =
  for workflow in state.config.workflows:
    runWorkflow(state, workflow)
