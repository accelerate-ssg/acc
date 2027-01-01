## Acc as a library: open sites and build them, as many as you like, in one
## process. `docs/library.md` describes it.
##
##   let site = open_site("/srv/sites/example")
##   let built = site.build(changed = ["content/posts/hello.yaml"])
##   for path in built.written: echo path
##   site.close()
##
## Use it from one thread. Nothing here ends the process, prints, or changes
## its environment or working directory, unless `owns_process` is set.

import std/[json, os, sequtils, sets, strutils, tables, times, options]

import ./accelerate/logger
import ./accelerate/config
import ./accelerate/state as state_module
import ./accelerate/build_id
import ./accelerate/change_set
import ./accelerate/action/build
import ./accelerate/action/internal_functions/[yaml_loader, key_stack]
import ./accelerate/plugins/[registry, mustache_engine, liquid_engine]
import ./accelerate/types/content_overlaps

export BuildFailure, BuildResult, build.failed
export Config, Directories, OutputMode, SiteError, read_config
export logger.LogLevel, LogEntry, LogHandler
export ContentOverlap, ContentOverlaps, content_overlaps.describe, site_relative

type
  SiteOptions* = object
    ## How a site is built. A path is absolute or relative to the site's root,
    ## and an empty one is what `acc.yaml` says.
    config* = "acc.yaml"
    source*, destination*, work*, build*: string
    output* = OutputRename
      ## How output files are written. `OutputOverwrite` writes them in place.
    use_cache* = true
      ## Continue from what the last build left in the work directory, and
      ## leave the same for the next. Needed for `build(changed)` to be
      ## selective the first time after the site is opened.
    trust_output* = false
      ## Let `build(changed)` be selective although no earlier build is known,
      ## because you know that the output is that of the site before the
      ## changes. Content changes still build everything.
    env*: seq[(string, string)]
      ## Variables for conditions and commands, on top of the process's.
    working_directory*: string
      ## Where commands and scripts run, the root when empty.
    on_log*: LogHandler
      ## Called for every log entry at `log_level` or above.
    log_level* = lvlInfo
    owns_process* = false
      ## This site is all the process is there for. Commands then use its
      ## streams, and a workflow's `env` is set in the process as well.

  Site* = ref object
    state: State ## nil once closed
    on_log: LogHandler
    log_level: LogLevel

template logged(handler: LogHandler, level: LogLevel, body: untyped) =
  # Cast, since the log, the template engines and the filters are globals. One
  # thread is to use them all, which the compiler cannot know.
  {.cast(gcsafe).}:
    with_log_handler(handler, level):
      body

proc opened(site: Site): State =
  if site.state == nil:
    raise newException(SiteError, "This site is closed")
  site.state

proc open_site*(config: sink Config, options = SiteOptions()): Site {.gcsafe.} =
  ## Open a site whose config has been read already, with `read_config` or by
  ## other means. All its directories have to be absolute, and those in
  ## `options` are not looked at.
  result = Site(on_log: options.on_log, log_level: options.log_level)
  logged(options.on_log, options.log_level):
    if not hasEngine("liquid"):
      registerEngine("mustache", mustache_engine.plugin)
      registerEngine("liquid", liquid_engine.plugin)
    let root = config.directories.root
    result.state = State(
      config: config, context: newContextStore(),
      trust_output: options.trust_output, base_env: options.env,
      working_directory: (if options.working_directory == "": root
                          else: resolveDir(root, options.working_directory)),
      owns_process: options.owns_process)
    result.state.config.outputMode = options.output
    result.state.config.useCache = options.use_cache
    applyEngineGlobs(result.state.config)

proc open_site*(root: string, options = SiteOptions()): Site {.gcsafe.} =
  ## Read the site's config. Raises `SiteError` when that is missing or wrong.
  ## The cache is not read until the site is built.
  let root = absolutePath(root).normalizedPath
  logged(options.on_log, options.log_level):
    result = open_site(read_config(root, options.config, Directories(
      src: options.source, destination: options.destination,
      work: options.work, build: options.build)), options)

proc close*(site: Site) =
  ## Drop the site. After a build that succeeded, the next `open_site`
  ## continues from the cache. After one that failed, it builds everything.
  site.state = nil

proc build*(site: Site, found_at = getTime()): BuildResult {.gcsafe.} =
  ## Build every page.
  let state = site.opened
  logged(site.on_log, site.log_level):
    result = state.build(ChangeSet(full: true), found_at)

proc build*(site: Site, changed: openArray[string],
            removed: openArray[string] = [],
            found_at = getTime()): BuildResult {.gcsafe.} =
  ## Build what these files affect, and what a failed build before this one
  ## left undone. Everything is built when there is no earlier build to
  ## continue from, or when one of the files can affect any page. `full` in
  ## the result says so, and `full_reason` why.
  ##
  ## `found_at` is when the changes were looked for. `previous_build` answers
  ## it after the next `open_site`.
  let
    state = site.opened
    root = state.config.directories.root
  var changes: ChangeSet
  for path in changed: changes.changed.add(resolveDir(root, path))
  for path in removed: changes.removed.add(resolveDir(root, path))
  logged(site.on_log, site.log_level):
    result = state.build(changes, found_at)

proc run_workflow*(site: Site, name: string): BuildResult {.gcsafe.} =
  ## Run one workflow on its own, as `acc run` does. No routes are calculated,
  ## so it renders no pages. The next build is a full one.
  let state = site.opened
  logged(site.on_log, site.log_level):
    result = state.run(name)

proc config*(site: Site): Config = site.opened.config

proc directories*(site: Site): Directories = site.opened.config.directories

proc previous_build*(site: Site): Option[Time] {.gcsafe.} =
  ## When the changes of the build in the cache were looked for, or none when
  ## there is no cache, or one that does not describe the output directory.
  let state = site.opened
  logged(site.on_log, site.log_level):
    state.continue_previous_build()
  state.previous_stamp

proc cache_problem*(site: Site): string {.gcsafe.} =
  ## Why the cache that is there cannot be used. Empty when it can, and when
  ## there is none.
  discard site.previous_build
  site.state.cache_problem

proc loaded_content*(site: Site): seq[string] {.gcsafe.} =
  ## The content files whose data the site holds, as absolute paths. One that
  ## no longer exists was removed since.
  let state = site.opened
  {.cast(gcsafe).}: state.loaded_content()

proc context*(site: Site): JsonNode {.gcsafe.} =
  ## A copy of the site's state, as templates and scripts see it.
  let state = site.opened
  {.cast(gcsafe).}: state.context.toJson

proc is_own_file*(site: Site, path: string): bool =
  ## Whether a file watcher that reports this absolute path saw a build write
  ## its id next to the output directory, and not a change to the site.
  site.opened.config.is_build_id_event(path)

proc content_overlaps*(site: Site, parse_unseen = false): ContentOverlaps {.gcsafe.} =
  ## The values in the site's context that more than one content file set,
  ## and which file's value is used, as far as the context records it:
  ## `docs/content.md` says what it cannot see. `acc dev` asks after each
  ## build. A build never does, so it costs nothing unless asked.
  ##
  ## With `parse_unseen`, the files whose records a build that loads only
  ## changed content cleared are parsed again, into a context of their own that
  ## is then dropped, and what is found there is taken for every overlap that
  ## one of them is in. They share keys with each other only, so that is what a
  ## full build would find. A file that cannot be read or parsed is in
  ## `problems`, and those files stay unseen.
  let state = site.opened
  {.cast(gcsafe).}:
    var keys = initTable[string, seq[string]]()
    for label in state.context.consumer_names:
      if label.startsWith("@load "):
        keys[label[6 .. ^1]] = state.loaded_key(label[6 .. ^1])
    result = state.context.find_overlaps(keys)
    if not parse_unseen or result.unseen.len == 0: return
    # The files this build loaded again are parsed again. Those an earlier
    # build loaded are as they were then, and so is what was found among them.
    let loaded = state.loaded_content.toHashSet
    let unseen = result.unseen.filterIt(it in loaded).toHashSet
    var group: seq[string]
    for file in unseen:
      let key = keys.getOrDefault(file)
      if state.loaded_keys.anyIt(it.overlaps(key)) or file notin state.parsed_apart:
        group.add(file)
    state.parsed_apart = state.parsed_apart * unseen
    state.overlaps_apart.keepItIf(it.files.allIt(it in state.parsed_apart))
    if group.len > 0:
      try:
        let found = state.load_apart(group).find_overlaps(keys).overlaps
        let parsed = group.toHashSet
        state.overlaps_apart.keepItIf(not it.files.anyIt(it in parsed))
        state.overlaps_apart.add(found)
        state.parsed_apart.incl(parsed)
      except LoadApartError as e:
        result.problems.add((e.file, e.msg))
        for file in group: state.parsed_apart.excl(file)
        state.overlaps_apart.keepItIf(it.files.allIt(it in state.parsed_apart))
    let parsed = state.parsed_apart
    result.overlaps.keepItIf(not it.files.anyIt(it in parsed))
    result.overlaps.add(state.overlaps_apart)
    result.unseen.keepItIf(it notin parsed)
