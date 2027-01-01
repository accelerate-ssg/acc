import std/[os, json, strutils, tables, sets]
import ../portable_path

import ../config
import ../state as state_module
import ../logger
import ../output
import ./shared_types
import ../action/internal_functions/step_helpers
import ../render_filter
import pitchfork/liquid_lib
import ./page_overlays
# Registers git_object_id, whose reads land in the page consumer tracked below.
import ./git_filter

proc load_partials(step: Step, state: State): Table[string, string] =
  ## Load partial template files from the source directory and any
  ## additional configured partial_directories.
  let config = state.config
  result = initTable[string, string]()

  var dirs: seq[string] = @[]

  # Always include the source directory
  dirs.add(config.directories.src)

  # Add any explicitly configured partial directories
  if not step.extraConfig.isNil and step.extraConfig.hasKey("partial_directories"):
    for dir_node in step.extraConfig["partial_directories"]:
      dirs.add(config.directories.root / dir_node.getStr)

  for dir in dirs:
    if dir.dirExists:
      for path in walkDirRec(dir):
        if path.endsWith(".html") or path.endsWith(".liquid"):
          let name = path.relative_to(dir)
          result[name] = state.read_source(path)

proc run(step: Step, state: State) =
  let
    stepGlob = step.glob()
    src_dir = state.config.directories.src

  # Compile each template once, however many pages it expands to.
  var compiled = initTable[string, CompiledTemplate]()

  # A page that fails to render is logged and skipped so the rest of the
  # site still builds; the failures surface as one error at the end of
  # the step, so a build still fails overall.
  var
    failed: seq[string] = @[]
    rendered = 0  # tried, failed or not

  state.ensure_render_filter(step)
  # Each partial is compiled once for all the pages of the step.
  let partial_cache = new_partial_cache()

  # Read when the first page needs them.
  var
    partials: Table[string, string]
    has_partials = false

  for render_item in state.render_state:
    if state.should_render(render_item) and
       render_item.source_path.matches(stepGlob):
      # One consumer per page: the template reads the context lazily
      # through the arena, so this page's recorded reads are exactly the
      # data it depends on.
      if not has_partials:
        partials = load_partials(step, state)
        has_partials = true
      discard state.context.track("@page " & render_item.output_path)
      try:
        if render_item.source_path notin compiled:
          let absolute_path = src_dir / render_item.source_path
          compiled[render_item.source_path] = compile_template(state.read_source(absolute_path))

        let overlays = page_overlays(state.context, render_item)

        var used = new HashSet[string]
        inc rendered
        state.add_page(render_item.output_path,
          compiled[render_item.source_path].render(
            state.context.arena, state.context.root, overlays, partials,
            partial_cache, used))
        var keys: seq[string]
        for name in used[]: keys.add("@liquid:" & name)
        state.context.use_partials(keys)
      except CatchableError as e:
        error "Failed rendering ", `template` = render_item.source_path, " -> ",
          page = render_item.output_path, ": ", error = e.msg
        failed.add(render_item.output_path)
        state.failures.add(BuildFailure(step: step.stepLabel,
          page: render_item.output_path, message: e.msg))
      finally:
        state.context.untrack()

  notice {event: "step_result", module: "liquid", pages: rendered - failed.len,
          failed: failed.len}
  if failed.len > 0:
    raise newException(ValueError, $failed.len & " page(s) failed to render: " &
      failed.join(", "))

proc output_name(file_name: string): string {.nimcall, raises: [].} =
  ## `about.liquid` and `about.html.liquid` build `about.html`, and
  ## `sitemap.xml.liquid` builds `sitemap.xml`: see `output_name.nim`.
  output_name(file_name, ".liquid")

let plugin* = TemplateEnginePlugin(
  name: "liquid",
  extensions: @[".liquid"],
  run: run,
  output_name: output_name
)
