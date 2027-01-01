import std/[os, json, strutils, tables]
import ../portable_path
import pitchfork/mustache_lib

import ../config
import ../state as state_module
import ../logger
import ../output
import ./shared_types
import ../action/internal_functions/step_helpers
import ../render_filter
import ./page_overlays

proc load_partials(step: Step, state: State): Table[string, string] =
  ## Load the partials a template can reference, keyed the way it
  ## references them. Templates name partials relative to a search
  ## directory and without the extension — `{{> partials/head}}` from
  ## the source root, or `{{> head}}` from the partials directory
  ## itself — so every search directory contributes its own key for the
  ## same file. The first directory listed wins a collision, matching
  ## the search order it describes.
  let config = state.config
  result = initTable[string, string]()

  var dirs = @[config.directories.src]
  for dir in step.search_dirs():
    dirs.add(if dir.isAbsolute: dir else: config.directories.root / dir)
  if not step.extraConfig.isNil and step.extraConfig.hasKey("partial_directories"):
    for dir_node in step.extraConfig["partial_directories"]:
      dirs.add(config.directories.root / dir_node.getStr)

  for dir in dirs:
    if dir.dirExists:
      for path in walkDirRec(dir):
        if path.endsWith(".mustache"):
          let name = path.relative_to(dir).changeFileExt("")
          if name notin result:
            result[name] = state.read_source(path)

proc run(step: Step, state: State) =
  let
    stepGlob = step.glob()
    src_dir = state.config.directories.src
    partials = load_partials(step, state)

  var
    failed: seq[string] = @[]
    rendered = 0  # tried, failed or not

  # Compile each template once, however many pages it expands to.
  var compiled = initTable[string, CompiledTemplate]()

  state.ensure_render_filter(step)

  for render_item in state.render_state:
    if render_item.source_path.matches(stepGlob) and
       state.should_render(render_item):
      # One consumer per page: the template reads the context lazily
      # through the arena, so this page's recorded reads are exactly the
      # data it depends on. Partials are not tracked; a changed one renders
      # everything (change_set.nim).
      discard state.context.track("@page " & render_item.output_path)
      # A page that fails to render is logged and skipped so the rest of
      # the site still builds; the failures surface as one error at the
      # end of the step, so a build still fails overall.
      try:
        if render_item.source_path notin compiled:
          compiled[render_item.source_path] =
            compile_template(state.read_source(src_dir / render_item.source_path))
        let overlays = page_overlays(state.context, render_item)
        inc rendered
        state.add_page(render_item.output_path,
          compiled[render_item.source_path].render(
            state.context.arena, state.context.root, overlays, partials))
      except CatchableError as e:
        error "Failed rendering ", `template` = render_item.source_path, " -> ",
          page = render_item.output_path, ": ", error = e.msg
        failed.add(render_item.output_path)
        state.failures.add(BuildFailure(step: step.stepLabel,
          page: render_item.output_path, message: e.msg))
      finally:
        state.context.untrack()

  notice {event: "step_result", module: "mustache", pages: rendered - failed.len,
          failed: failed.len}
  if failed.len > 0:
    raise newException(ValueError, $failed.len & " page(s) failed to render: " &
      failed.join(", "))

proc output_name(file_name: string): string {.nimcall, raises: [].} =
  ## `about.mustache` and `about.html.mustache` build `about.html`, and
  ## `sitemap.xml.mustache` builds `sitemap.xml`: see `output_name.nim`.
  output_name(file_name, ".mustache")

let plugin* = TemplateEnginePlugin(
  name: "mustache",
  extensions: @[".mustache"],
  run: run,
  output_name: output_name
)
