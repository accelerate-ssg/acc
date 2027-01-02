## `@postprocess`: run scripts over the HTML pages this build rendered.
##
## A page is parsed once and handed to every script of the step in turn. It
## comes from `state.pages` and goes back there, to be written with the rest.
## Only one that is on disk already, because a command or a script ran since it
## was rendered, is read from there, and it is written again only if something
## changed. Only pages rendered by this build are visited. In a selective build the others were left on disk as
## an earlier build finished them, and a second run would do it all twice.

import std/[json, monotimes, os, sets, strutils, tables, times]
import ../../portable_path

import ../../logger
import ../../config
import ../../output
import ../../page_context
import ../../state as state_module
import ./step_helpers
import ../../script/engine
import ../../script/state_host
import ../../types/html/document
import ../../types/html/page_host

proc script_names(step: Step): seq[string] =
  ## `script` for one, `scripts` for several, run in the order written.
  if step.script != "": result.add step.script
  if step.extraConfig != nil and step.extraConfig.hasKey("scripts"):
    let listed = step.extraConfig["scripts"]
    if listed.kind == JArray:
      for entry in listed: result.add entry.getStr
    else:
      result.add listed.getStr
  if result.len == 0:
    raise newException(ValueError, "@postprocess needs a `script` or `scripts`")

proc run*(step: Step, state: State) =
  let names = step.script_names
  var paths: seq[string]
  for name in names:
    let path = if name.isAbsolute: name
               else: state.resolve(state.config.directories.scripts / name)
    if not path.fileExists:
      raise newException(IOError, "Script not found: " & path)
    paths.add path

  # Only HTML is tokenized: a template's engine may name its output
  # `sitemap.xml` or `site.css`, and those pass through untouched.
  let page_glob = step.glob("**/*.html")
  var pages = initOrderedSet[string]()
  for output in state.produced_outputs:
    if output.matches(page_glob): pages.incl output
  if pages.len == 0:
    info "No rendered pages to post-process"
    notice {event: "step_result", module: "postprocess", pages: 0, changed: 0}
    return

  let options =
    if step.extraConfig != nil: step.extraConfig.getOrDefault("options")
    else: nil

  let engine = new_engine()
  defer: engine.close()
  var passes: seq[Pass]
  for path in paths: passes.add engine.load_pass(path, state.read_source(path))

  let
    doc = new Document
    host = new_page_host(doc)
    context = new_state_host(state.context)
  var
    spent = newSeq[Duration](passes.len)
    changed = 0
    failed: seq[string]

  # As with rendering, a page that fails does not keep the others from
  # being finished; the step fails at the end and names them all.
  for output in pages:
    let info = PageInfo(path: url_path(output), output: output, options: options,
                        context: context)
    try:
      let html = if output in state.pages: state.pages[output]
                 else: readFile(state.output_path(output))
      doc[] = tokenize(html)
      for i, pass in passes:
        # What the script reads of the state is recorded as its own, for
        # this page, which is what renders the page again when it changes.
        let label = script_label(names[i], output)
        if state.tracked_scripts.containsOrIncl(label): state.context.resume(label)
        else: discard state.context.track(label)
        let start = getMonoTime()
        try:
          pass.run(host, info)
        finally:
          spent[i] += getMonoTime() - start
          state.context.untrack()
      let processed = doc[].serialize
      if processed != html:
        state.add_page(output, processed)
        inc changed
    except CatchableError as e:
      error "Failed post-processing ", page = output, ": ", error = e.msg
      if e of ScriptError and (ref ScriptError)(e).stacktrace != "":
        error (ref ScriptError)(e).stacktrace, {page: output}
      failed.add output
      state.failures.add BuildFailure(step: step.stepLabel, page: output, message: e.msg)

  for i, path in paths:
    info script = path.extractFilename, ": ", pages = pages.len, " page(s) in ",
      duration_ms = spent[i].inMilliseconds.int, "ms"
  notice "Post-processed ", pages = pages.len, " page(s), changed ",
    changed = changed, {event: "step_result", module: "postprocess",
                        failed: failed.len}

  if failed.len > 0:
    raise newException(ValueError, $failed.len &
      " page(s) failed to post-process: " & failed.join(", "))
