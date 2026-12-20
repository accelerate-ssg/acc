import std/[envvars, json, sets, strtabs, strutils]

import config
import types/render_state
import types/context_store
export render_state
export context_store

type
  ContextKeyFormatError* = object of ValueError
  ContextNodeAssignmentError* = object of ValueError

  RenderFilter* = object
    ## Which pages the engines should render this build.
    all*: bool
      ## Everything — full builds, and selective builds with nothing to
      ## narrow against.
    pages*: HashSet[string]
      ## Otherwise: output paths to render.
    modules_all*: HashSet[string]
      ## Engine modules whose step consumer is stale as a whole — they
      ## render every page of theirs. This is how an engine that still
      ## reads the whole context (mustache) stays correct under a
      ## selective build.

  State* = ref object
    context*: ContextStore
    config*: Config
    render_state*: RenderState
    ## Candidate source files for this build, relative to the source directory.
    ## Routing always runs over all of them; what actually renders is decided
    ## by render_filter.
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
    ## Whether a previous build's records exist to narrow against — from a
    ## loaded cache or an earlier build in this process.
    has_previous_build*: bool
    ## Whether the output directory holds everything the context describes:
    ## a full build has succeeded, here or before the loaded cache was saved,
    ## and no build has failed since.
    output_complete*: bool
    ## Computed lazily at the first engine step; see render_filter.nim.
    render_filter*: RenderFilter
    render_filter_ready*: bool

    # ── Build outcome ──
    ## (source_path, output_path) of every page the route calculation
    ## produced this build, across workflows.
    routed_outputs*: seq[tuple[source: string, output: string]]
    ## Output paths written this build, and outputs unlinked because their
    ## page ceased to exist — together, the deploy manifest.
    rendered_outputs*: seq[string]
    removed_outputs*: seq[string]
    ## Script consumers that have run this build, whose records a second
    ## step using the same script on the same page adds to.
    tracked_scripts*: HashSet[string]

    # ── Environment ──
    ## What the workflows' `env:` entries have set, on top of the process's
    ## own environment. Nil until the first one. Conditions read it and
    ## commands are started with it.
    env*: StringTableRef
    ## Also set them in the process itself, where everything in it and every
    ## other site sees them. Right for the command line, where the site is
    ## all the process does.
    exports_env*: bool

proc should_render*(state: State, item: RenderStateItem, module: string): bool =
  ## Whether an engine should render this page under the current filter.
  state.render_filter.all or
    module in state.render_filter.modules_all or
    item.output_path in state.render_filter.pages

proc command_env*(state: State): StringTableRef =
  ## The environment to start a command with, or nil when it is the
  ## process's own.
  if state.env == nil or state.exports_env:
    return nil
  result = newStringTable(when defined(windows): modeCaseInsensitive
                          else: modeCaseSensitive)
  for key, value in envPairs(): result[key] = value
  for key, value in state.env: result[key] = value

proc `{}=`*(state: State, keys: varargs[string], value: JsonNode) =
  state.context.setAccPath(keys, value)

proc `{}=`*(state: State, path: string, value: JsonNode) =
  state{ path.split('.') } = value

proc `{}`*(state: State, keys: varargs[string] ): JsonNode =
  state.context.getPath(keys)

proc `{}`*(state: State, path: string ): JsonNode =
  state{ path.split('.') }
