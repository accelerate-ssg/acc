import std/[envvars, options, os, sets, strtabs, tables, times]

import ./config
import ./run_command
import ./types/render_state
import ./types/context_store
import ./types/content_overlaps
import ./types/value_tests
import arena_context_store
export render_state
export context_store

type
  BuildFailure* = object
    step*: string     ## the module, script or command, or empty when the
                      ## build failed outside of one
    page*: string     ## the output path, when it was one page that failed
    message*: string

  RenderFilter* = object
    ## Which pages the engines should render this build.
    all*: bool
      ## Everything — full builds, and selective builds with nothing to
      ## narrow against.
    pages*: HashSet[string]
      ## Otherwise: output paths to render.

  ContentSource* = object
    ## What one loader step binds at one key: a file, for `@yaml` and `@json`.
    ## The planner in content_plan.nim knows sources, not where they come from.
    id*: string
      ## Unique in the build and the same from one build to the next: the
      ## `@load <id>` consumer and the origin are named after it. A file's
      ## absolute path.
    name*: string
      ## How the log names it.
    key*: seq[string]
      ## Where it is bound, with its step's prefix.
    changed*: proc (): bool {.closure.}
      ## Whether it may have changed since the last build. Asked only of one
      ## that build loaded. A loader that cannot tell cheaply answers true:
      ## the merge records as written only the nodes that differ.
    load*: proc (visitor: var LoadVisitor, testing: bool):
                tuple[arena: Arena, root: NodeId] {.closure.}
      ## Its content, in an arena of its own, with the visitor testing each
      ## value when `testing`. Raises what reading or parsing it raises.

  LoaderShare* = object
    ## What one step that loads content loads in a build: its sources in the
    ## order they load in, and which of them to load.
    workflow*: string
    step*: Step
    sources*: seq[ContentSource]
    load*: HashSet[int]
    ran*: bool

  Unfinished* = object
    ## What a failed build has left for the next one to do.
    everything*: bool
    changes*: seq[string]
      ## Files that were changed or removed, absolute.
    pages*: HashSet[string]

  SourceText* = object
    ## A file as it was when it was read.
    text*: string
    modified*: Time
    size*: BiggestInt
    checked*: bool
      ## No command or script has run since the file was last looked at.

  State* = ref object
    context*: ContextStore
    config*: Config
    render_state*: RenderState
    ## Candidate source files for this build, relative to the source directory.
    ## Routing runs over the files of the steps that render, filtered by each
    ## step's globs; which of those pages render is decided by render_filter.
    source_files*: seq[string]
    current_step*: Step
    current_workflow*: Workflow

    # ── Selective rendering ──
    ## Content files this build reloaded (absolute). Their loaders' fresh
    ## write records are what the render filter is computed from.
    changed_content*: seq[string]
    ## Templates this build changed (source-relative). All their pages render.
    changed_sources*: seq[string]
    ## Source files this build removed (source-relative). Their pages are
    ## retired by route-set diffing; pages that depended on them as files
    ## (git_object_id) render again.
    removed_sources*: seq[string]
    ## Whether the output directory holds everything the context describes,
    ## less what is unfinished, so that there is something to narrow against:
    ## a full build has succeeded, here or before the loaded cache was saved.
    has_previous_build*: bool
    unfinished*: Unfinished
    ## Narrow also without a previous build, on the caller's word that all
    ## but the changes is in the output directory.
    trust_output*: bool
    ## When the changes of the last build that succeeded were looked for. The
    ## context holds the content as it was then, with its Markdown converted.
    ## None when that cannot be said, and everything has to be loaded.
    content_stamp*: Option[Time]
    ## Whether the content loader (`@yaml`, `@json`) loaded only what changed in this build, and the keys of
    ## the files it did load. The rest of the content is in the context as the
    ## build that loaded it left it, with its Markdown converted.
    loads_changes_only*: bool
    loaded_keys*: seq[seq[string]]
    ## The loader steps of this build, planned together when the first of
    ## them runs. Empty until then.
    load_plan*: seq[LoaderShare]
    ## The keys the content files removed before this build were bound at.
    gone_keys*: seq[seq[string]]
    load_planned*: bool
    ## For `content_overlaps(parse_unseen = true)` only, which `acc dev` asks
    ## and no build: the content files it parsed again whose records are still
    ## cleared, and the overlaps found among them then. They have not been
    ## loaded since, so they are still true.
    parsed_apart*: HashSet[string]
    overlaps_apart*: seq[ContentOverlap]
    ## A command has run in this build, or a script that runs commands or
    ## writes files. Either may have written any of the site's files.
    command_ran*: bool
    ## What was loaded or written by scripts in this build differs from what
    ## the last one had.
    context_changed*: bool

    # ── The cache, see action/build.nim ──
    looked_for_previous*: bool
    ## The id on disk when this site last saved its cache or loaded it, and
    ## empty from when a build starts.
    build_id*: string
    ## When the changes of the build in the cache were looked for.
    previous_stamp*: Option[Time]
    ## Why there is a cache that was not used.
    cache_problem*: string
    ## Computed lazily at the first engine step; see render_filter.nim.
    render_filter*: RenderFilter
    render_filter_ready*: bool

    # ── Build outcome ──
    ## (source_path, output_path) of every page the route calculation
    ## produced this build, across workflows.
    routed_outputs*: seq[tuple[source: string, output: string]]
    ## Rendered pages that are not on disk yet, by output path. See
    ## output.nim, which adds them and writes them.
    pages*: OrderedTable[string, string]
    ## The templates, partials, content files and scripts this build has read,
    ## by absolute path. See `read_source`.
    source_texts*: Table[string, SourceText]
    ## Output paths of the pages this build rendered and the assets it copied,
    ## on disk or not.
    produced_outputs*: OrderedSet[string]
    ## Output paths written this build, and outputs unlinked because their
    ## page ceased to exist — together, the deploy manifest.
    written_outputs*: OrderedSet[string]
    removed_outputs*: seq[string]
    ## What went wrong in this build, see run_workflow.nim.
    failures*: seq[BuildFailure]
    ## Script consumers that have run this build, whose records a second
    ## step using the same script on the same page adds to.
    tracked_scripts*: HashSet[string]

    # ── Environment ──
    ## What the workflows' `env:` entries have set, on top of the process's
    ## own environment. Nil until the first one. Conditions read it and
    ## commands are started with it.
    env*: StringTableRef
    ## What every build starts with in it.
    base_env*: seq[(string, string)]
    ## Where commands and scripts run, and what a path relative to neither
    ## the site nor one of its directories is relative to. The process's own
    ## directory when empty.
    working_directory*: string
    ## This site is all the process does, as under the `acc` command. The
    ## variables above are then set in the process too, and commands use its
    ## streams. A program with several sites must not have either.
    owns_process*: bool

proc should_render*(state: State, item: RenderStateItem): bool =
  ## Whether an engine should render this page under the current filter.
  state.render_filter.all or item.output_path in state.render_filter.pages

const env_mode = when defined(windows): modeCaseInsensitive else: modeCaseSensitive

proc set_env*(state: State, key, value: string) =
  if state.env == nil:
    state.env = newStringTable(env_mode)
  state.env[key] = value
  if state.owns_process:
    putEnv(key, value)

proc commands*(state: State): CommandSetup =
  ## How this site's commands are run. The environment is nil when it is the
  ## process's own.
  result = CommandSetup(directory: state.working_directory,
                        own_streams: state.owns_process)
  if state.env != nil and not state.owns_process:
    result.env = newStringTable(env_mode)
    for key, value in envPairs(): result.env[key] = value
    for key, value in state.env: result.env[key] = value

proc resolve*(state: State, path: string): string =
  if state.working_directory == "" or path.isAbsolute: path
  else: state.working_directory / path

proc output_path*(state: State, output: string): string =
  ## Where an output file is, given its path in the destination.
  state.resolve(state.config.directories.destination / output)

proc read_source*(state: State, path: string): string =
  ## The text of one of the site's own files, read from disk the first time a
  ## build asks for it. Nothing outside the output directory changes while a
  ## build runs, except by a command or a script. After one of those the file is
  ## read again if its modification time or size is another. The output directory
  ## does change, so a file in there is read again every time and not kept.
  let
    path = path.normalizedPath
    destination = state.config.directories.destination
  if destination != "" and path.isRelativeTo(state.resolve(destination)):
    return readFile(path)
  state.source_texts.withValue(path, known):
    if known.checked: return known.text

  var source = SourceText(checked: true)
  # Before reading, so that a write in the meantime shows the next time.
  try:
    let info = path.getFileInfo
    source.modified = info.lastWriteTime
    source.size = info.size
  except OSError:
    state.source_texts.del(path)
    return readFile(path)  # which says what is wrong
  state.source_texts.withValue(path, known):
    if known.modified == source.modified and known.size == source.size:
      known.checked = true
      return known.text
  source.text = readFile(path)
  result = source.text
  state.source_texts[path] = move(source)

proc recheck_sources*(state: State) =
  ## Something may have changed the files that were read.
  for source in state.source_texts.mvalues: source.checked = false
