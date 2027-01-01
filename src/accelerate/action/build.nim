## One build of a site, from what changed to what was written, and the context
## cache that lets the next one continue from it.
##
## What a build may narrow against is `state.has_previous_build`: the context
## describes everything in the output directory. It is there after a full build
## that succeeded, in this process or in the one that saved the cache, and it
## survives a failed selective build, whose missing work is written down in
## `state.unfinished` for the next one.

import std/[os, json, monotimes, times, options, sequtils, sets, strutils, tables]

import ../logger
import ../state as state_module
import ../config
import ../change_set
import ../build_id
import ../output
import ./run_workflow
import ./internal_functions/[yaml_loader, markdown_renderer]
import ../types/render_state/file_list
import ../plugins/git_filter
import ../render_filter

type
  BuildResult* = object
    written*, removed*: seq[string]
      ## The output files this build wrote and deleted, relative to the
      ## destination. A failed build lists what it had done by then.
    failures*: seq[BuildFailure]
      ## Empty when the build succeeded.
    message*: string
      ## Why it failed, in one line.
    full*: bool
      ## Everything was built, asked for or not.
    full_reason*: string
      ## Why, when only changes were asked for.

proc failed*(built: BuildResult): bool = built.failures.len > 0

proc cache_file(state: State): string =
  if state.config.directories.work == "": ""
  else: state.config.directories.work / "context.cache"

proc load_context_cache(state: State) =
  ## Continue from the persisted context of the previous build, if the
  ## cache is enabled and present and describes what is in the output
  ## directory.
  state.cache_problem = ""
  state.previous_stamp = none(Time)
  state.build_id = ""
  if not state.config.useCache or state.cache_file == "":
    debug "Not using a context cache", {event: "cache_load", status: "off"}
    return
  if not state.cache_file.fileExists:
    debug "No context cache at ", file = state.cache_file,
      {event: "cache_load", status: "missing"}
    return
  state.cache_problem = state.config.build_id_problem
  if state.cache_problem != "":
    notice "Ignoring the cached context: ", reason = state.cache_problem, ".",
      {event: "cache_load", status: "ignored"}
    return
  let
    id = state.config.work_id
    loaded = loadCache(state.cache_file)
  if loaded.isNone:
    state.cache_problem = "it could not be read"
    notice {event: "cache_load", status: "ignored",
            reason: state.cache_problem}
    return
  state.context = loaded.get.store
  state.has_previous_build = true
  state.build_id = id
  state.previous_stamp = some(loaded.get.stamp)
  state.content_stamp = state.previous_stamp
  notice "Continuing from the cached context of the previous build.",
    {event: "cache_load", status: "loaded", build_id: id}

proc forget(state: State) =
  ## Drop what is known of the output directory, except for the files in it
  ## that are this site's to delete.
  let outputs = state.context.previous_outputs
  state.context = newContextStore()
  state.context.previous_outputs = outputs
  state.has_previous_build = false
  state.content_stamp = none(Time)

proc continue_previous_build*(state: State) =
  ## Make the context that of the build whose output is there. The first time
  ## that takes the cache. After that the context is already here, unless
  ## another process has built to the same directories since.
  if state.looked_for_previous:
    if not state.has_previous_build or state.config.has_build_id(state.build_id):
      return
    notice "The output directory is no longer as the previous build left it.",
      {event: "build_id_changed", build_id: state.build_id}
    state.forget()
  state.looked_for_previous = true
  state.load_context_cache()

proc save_context_cache(state: State, stamp: Time) =
  if not state.config.useCache or state.cache_file == "" or
     not state.has_previous_build:
    return
  let start = getMonoTime()
  state.context.saveCache(state.cache_file, stamp)
  # The ids are still there when nothing needed building.
  if state.build_id == "":
    state.build_id = state.config.renew_build_id()
  debug "Saved the context cache in ",
    duration_ms = (getMonoTime() - start).inMilliseconds.int, "ms",
    {event: "cache_save", file: state.cache_file, build_id: state.build_id}

proc write_manifest(state: State) =
  ## What this build produced and retired — exactly what a deploy needs
  ## to transfer and delete.
  if state.config.directories.work == "":
    return
  let manifest = %*{
    "rendered": state.written_outputs.toSeq,
    "removed": state.removed_outputs,
  }
  createDir(state.config.directories.work)
  writeFile(state.config.directories.work / "manifest.json", manifest.pretty)

proc release(state: State) =
  ## Let go of what only a running build needs.
  state.pages = initOrderedTable[string, string]()
  state.source_texts = initTable[string, SourceText]()
  state.produced_outputs = initOrderedSet[string]()

proc start(state: State) =
  ## Nothing of the build before this one is left in the state, except what
  ## is meant to be.
  state.env = nil
  for (key, value) in state.base_env: state.set_env(key, value)
  state.failures = @[]
  state.changed_content = @[]
  state.changed_sources = @[]
  state.removed_sources = @[]
  state.routed_outputs = @[]
  state.written_outputs.clear()
  state.removed_outputs = @[]
  state.tracked_scripts.clear()
  state.loads_changes_only = false
  state.loaded_keys = @[]
  state.command_ran = false
  state.context_changed = false
  state.render_filter = RenderFilter()
  state.render_filter_ready = false
  state.release()

proc write_what_rendered(state: State) =
  ## After a failure: the pages that did render are written all the same.
  try: state.write_pages()
  except CatchableError as e: debug "After the failure: ", error = e.msg

proc finish_lists(state: State) =
  ## A page that was deleted and then produced by another step is there.
  state.removed_outputs.keepItIf(it notin state.written_outputs)

proc declare_value_tests(state: State) =
  ## The tests of the steps that work on values as they are stored, declared
  ## anew for each build, on the context it works on.
  state.context.value_tests.clear()
  markdown_renderer.declare_tests(state)

proc produce(state: State) =
  ## Run the workflows over every source file. Each workflow narrows that by
  ## its own step globs, so a step only ever sees what it asked for.
  state.source_files = init_source_files(state.config)
  # Shas are resolved afresh each build; the arena keeps the previous ones
  # so only a changed sha counts as a write.
  reset_git_lookup( state.context, state.config.directories.root )
  state.declare_value_tests()

  let
    build_dir = state.config.directories.build
    dest_dir = state.config.directories.destination

  if build_dir != "" and not build_dir.dir_exists():
    debug "Creating directory ", directory = build_dir
    create_dir( build_dir )

  if dest_dir != "" and not dest_dir.dir_exists():
    debug "Creating directory ", directory = dest_dir
    create_dir( dest_dir )

  # From here on the output directory is neither the previous build's nor
  # this one's.
  state.build_id = ""
  state.config.remove_build_id()

  notice "Building..."

  # Find and run the "build" workflow, or run all workflows if none named "build"
  var found = false
  for wf in state.config.workflows:
    if wf.name == "build":
      runWorkflow(state, wf)
      found = true
      break

  if not found:
    if state.config.workflows.len > 0:
      info "No 'build' workflow found, running all workflows",
        {workflows: state.config.workflows.len}
      runAllWorkflows(state)
    else:
      warn "No workflows defined in config"

  state.settle_context()
  state.write_pages()
  state.finish_lists()

  state.context.previous_outputs = state.routed_outputs
  # A build that was told to trust the output directory knows only the pages
  # it rendered.
  if state.render_filter.all: state.has_previous_build = true
  state.write_manifest()
  if state.written_outputs.len > 0 or state.removed_outputs.len > 0:
    notice "Rendered ", pages = state.written_outputs.len, " page(s), removed ",
      removed = state.removed_outputs.len

proc keep_unfinished(state: State, changes: ChangeSet) =
  ## Write down what a failed build has left undone. The changed files alone
  ## would not say: the ones that loaded are in the context by now, so loading
  ## them again finds no difference and names no pages. So the pages are kept
  ## too. Those that did render are among them, since the steps after the one
  ## that failed have not seen them.
  let before = state.context.previous_outputs
  state.settle_context()
  if not state.render_filter.all:
    state.compute_stale()

  # Until a build has succeeded, the output holds files of the previous one as
  # well as of this one. Both are the next one's to delete.
  var
    known = initHashSet[string]()
    outputs = before
  for (_, output) in before: known.incl(output)
  for (source, output) in state.routed_outputs:
    if not known.containsOrIncl(output):
      outputs.add((source, output))
      state.render_filter.pages.incl(output)
  let gone = state.removed_outputs.toHashSet
  state.context.previous_outputs = @[]
  for entry in outputs:
    if entry.output notin gone: state.context.previous_outputs.add(entry)

  if state.render_filter.all:
    state.has_previous_build = false
    state.unfinished = Unfinished(everything: true)
  else:
    state.unfinished = Unfinished(changes: changes.changed & changes.removed,
      pages: state.render_filter.pages)

proc with_unfinished(state: State, changes: ChangeSet): ChangeSet =
  ## The changes of the build before, if it failed, and the new ones. What is
  ## on disk now says which of them are removals: a file that was removed then
  ## may be back, and one that was changed may be gone.
  result.full = changes.full
  var seen = initHashSet[string]()
  for path in state.unfinished.changes & changes.changed & changes.removed:
    if seen.containsOrIncl(path): continue
    if path.fileExists or path.dirExists: result.changed.add(path)
    else: result.removed.add(path)

proc failures_json*(failures: seq[BuildFailure]): JsonNode =
  ## The failures as a `build_end` entry keeps them.
  result = newJArray()
  for failure in failures:
    result.add %*{"step": failure.step, "page": failure.page,
                  "error": failure.message}

proc log_build_end(built: BuildResult, start: MonoTime) =
  let ms = (getMonoTime() - start).inMilliseconds.int
  if built.failed:
    notice {event: "build_end", status: "failed", full: built.full,
            pages: built.written.len, removed: built.removed.len,
            duration_ms: ms, error: built.message,
            failures: failures_json(built.failures)}
  else:
    notice {event: "build_end", status: "ok", full: built.full,
            pages: built.written.len, removed: built.removed.len,
            duration_ms: ms}

proc build*(state: State, changes: ChangeSet, found_at: Time): BuildResult =
  ## Build what a change set implies: everything when there is nothing to
  ## narrow against or the classifier says so, nothing when nothing changed,
  ## and otherwise a selective build — routing everything, rendering the pages
  ## the changes reach. `found_at` is when the changes were looked for: what
  ## is modified after that is for the next build to find.
  ##
  ## Whatever goes wrong is in the result.
  let start = getMonoTime()
  notice {event: "build_start", action: "build",
          requested: (if changes.full: "full" else: "changes"),
          changed: changes.changed.len, removed: changes.removed.len}
  var
    all_changes = changes
    producing = false
  try:
    state.start()
    state.continue_previous_build()
    all_changes = state.with_unfinished(changes)

    var decision = BuildDecision(full: true)
    if changes.full:
      notice {event: "build_scope", scope: "full", reason: "asked for"}
    else:
      if state.unfinished.everything:
        decision.reason = "the previous build failed"
      elif not state.has_previous_build and not state.trust_output:
        # Nothing tells what the output directory holds, so there is nothing
        # to narrow against.
        decision.reason = "no previous build to continue from"
      if decision.reason != "":
        notice "Building everything: ", reason = decision.reason, ".",
          {event: "build_scope", scope: "full"}
      else:
        decision = classify(state.config, all_changes)
        if decision.full:
          notice "Rebuilding everything: ", reason = decision.reason,
            {event: "build_scope", scope: "full"}
    state.render_filter.all = decision.full
    result.full_reason = decision.reason

    if not decision.full and decision.sources.len == 0 and
       decision.content.len == 0 and decision.removed_sources.len == 0 and
       decision.removed_content.len == 0:
      notice "No changes detected, nothing to build.",
        {event: "build_scope", scope: "nothing"}
    else:
      if not decision.full:
        notice {event: "build_scope", scope: "changes",
                sources: decision.sources.len,
                content: decision.content.len,
                removed_sources: decision.removed_sources.len,
                removed_content: decision.removed_content.len}
      producing = true
      # Start afresh, so that nothing of what earlier builds have replaced is
      # kept, in memory and in the cache.
      if decision.full: state.forget()
      # Not from the decision, which stops at the first change that calls for
      # a full build. That one must not have the removed content either.
      for path in all_changes.removed:
        state.unload(path)
      state.changed_sources = decision.sources
      state.removed_sources = decision.removed_sources
      state.changed_content = decision.content & decision.removed_content
      if decision.removed_sources.len > 0:
        notice "Removed template(s): ", decision.removed_sources.join( ", " ),
          {templates: decision.removed_sources}
      state.produce()
    state.save_context_cache(found_at)
    state.content_stamp = some(found_at)
    state.unfinished = Unfinished()
  except Exception as e:
    result.message = e.msg
    state.content_stamp = none(Time)
    if state.failures.len == 0:
      state.failures.add(BuildFailure(message: e.msg))
    state.write_what_rendered()
    state.finish_lists()
    try:
      if e of Defect:
        # A bug in acc, which may have left the context in any condition.
        error "Internal error: ", error = e.msg, "\n", e.getStackTrace
        state.forget()
        state.render_filter.all = true
      if producing:
        state.keep_unfinished(all_changes)
      else:
        state.unfinished.changes = all_changes.changed & all_changes.removed
    except CatchableError as again:
      debug "Cannot tell what is left to build: ", error = again.msg
      state.has_previous_build = false
      state.unfinished = Unfinished(everything: true)

  state.release()
  result.written = state.written_outputs.toSeq
  result.removed = state.removed_outputs
  result.failures = state.failures
  result.full = state.render_filter.all
  if result.full and not changes.full and result.full_reason == "":
    result.full_reason = "no previous build to continue from"
  log_build_end(result, start)

proc run*(state: State, workflow_name: string): BuildResult =
  ## Run one workflow on its own. It writes output without saving the cache,
  ## which then no longer describes the output directory.
  let start = getMonoTime()
  notice {event: "build_start", action: "run", run_workflow: workflow_name}
  try:
    state.start()
    let workflow = findWorkflow(state.config, workflow_name)
    state.build_id = ""
    state.config.remove_build_id()
    state.has_previous_build = false
    state.content_stamp = none(Time)
    state.looked_for_previous = true
    state.declare_value_tests()
    runWorkflow(state, workflow)
    state.write_pages()
  except Exception as e:
    result.message = e.msg
    if state.failures.len == 0:
      state.failures.add(BuildFailure(message: e.msg))
    state.write_what_rendered()
  state.finish_lists()
  state.release()
  result.written = state.written_outputs.toSeq
  result.removed = state.removed_outputs
  result.failures = state.failures
  log_build_end(result, start)
