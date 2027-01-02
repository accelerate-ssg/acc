# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Build Commands

```bash
# Development build and run
nimble -d:debug -p:src --threads:on --mm:orc run acc dev ../test_site

# Production build
nimble build -d:release -p:src --threads:on --mm:orc

# Run every test below, test/imports.sh and, with ACC set to a built binary,
# test/smoke_site.sh and test/json_log.sh. Finds the files itself; options go to every nim call.
# Prints a line per file and the output of each failure; exits 1 on any.
# Runs one file per core at a time, each with a TMPDIR of its own; JOBS=1
# runs them one after another
ACC=./acc test/run_all.sh

# The same, linking the prebuilt QuickJS library of the pinned quickjs release
# instead of compiling the engine (`release` for a -d:release build). Without
# -d:quickjsLib nothing changes. tools/fetch_quickjs.sh documents its exit
# codes and --refresh-sums, which updates tools/quickjs.sha256 for a new pin
ACC=./acc test/run_all.sh -d:quickjsLib="$(tools/fetch_quickjs.sh dev libs)"
nimble build -d:release -p:src --threads:on --mm:orc -d:quickjsLib="$(tools/fetch_quickjs.sh release libs)"

# One test at a time (inline unit tests in source files)
nim c -r -p:src --threads:on --mm:orc src/accelerate/types/render_state/file_router.nim
nim c -r -p:src --threads:on --mm:orc src/accelerate/types/render_state/file_list.nim
nim c -r -p:src --threads:on --mm:orc src/accelerate/page_context.nim
nim c -r -p:src --threads:on --mm:orc src/accelerate/portable_path.nim
nim c -r -p:src --threads:on --mm:orc src/accelerate/output_name.nim
nim c -r -p:src --threads:on --mm:orc src/accelerate/workflow_condition.nim
nim c -r -p:src --threads:on --mm:orc src/accelerate/script/engine.nim
nim c -r -p:src --threads:on --mm:orc src/accelerate/action/internal_functions/plain_headings.nim
nim c -r -p:src --threads:on --mm:orc src/acc/json_log.nim

# End-to-end: build test/smoke_site with a built binary and check its output
test/smoke_site.sh ./acc

# The JSON log of a built binary: parses, start and end, a failed, a silent and
# a SIGTERM'd build, and the text format against test/json_log/text_output.txt
test/json_log.sh ./acc

# The accelerate library imports nothing of the command
test/imports.sh

# HTML post-processing
for m in tags attrs document selector picture_sources page_host; do
  nim c -r -p:src --threads:on --mm:orc src/accelerate/types/html/$m.nim
done

# Run standalone test suites: every test/*.nim but the helpers routing.nim and
# content_fixture.nim. git_filter, build_ids and change_sets use fixed folders
# under the temp directory, so give concurrent runs a TMPDIR each
nim c -r -p:src --threads:on --mm:orc test/test_config.nim
nim c -r -p:src --threads:on --mm:orc test/test_cli.nim
nim c -r -p:src --threads:on --mm:orc test/context_store.nim
nim c -r -p:src --threads:on --mm:orc test/arena_loading.nim
nim c -r -p:src --threads:on --mm:orc test/loaded_values.nim
nim c -r -p:src --threads:on --mm:orc test/change_sets.nim
nim c -r -p:src --threads:on --mm:orc test/path_router_spec.nim
nim c -r -p:src --threads:on --mm:orc test/render_paths.nim
nim c -r -p:src --threads:on --mm:orc test/git_filter.nim
nim c -r -p:src --threads:on --mm:orc test/postprocess.nim
nim c -r -p:src --threads:on --mm:orc test/script_state.nim
nim c -r -p:src --threads:on --mm:orc test/cached_content.nim
nim c -r -p:src --threads:on --mm:orc test/direct_loaders.nim
nim c -r -p:src --threads:on --mm:orc test/log_entries.nim
nim c -r -p:src --threads:on --mm:orc test/log_events.nim
nim c -r -p:src --threads:on --mm:orc test/two_sites.nim
nim c -r -p:src --threads:on --mm:orc test/output_modes.nim
nim c -r -p:src --threads:on --mm:orc test/build_ids.nim
nim c -r -p:src --threads:on --mm:orc test/page_writes.nim
nim c -r -p:src --threads:on --mm:orc test/commands.nim
nim c -r -p:src --threads:on --mm:orc test/dev_forwards.nim
nim c -r -p:src --threads:on --mm:orc test/markdown_values.nim
nim c -r -p:src --threads:on --mm:orc test/content_overlaps.nim

# Run template engine tests (from the pitchfork/ directory)
nim c -r test/golden_liquid.nim
nim c -r src/pitchfork/liquid_lib.nim
nim c -r src/pitchfork/mustache_lib.nim
```

## Documentation

User documentation lives in `docs/`, one file per topic, indexed from
`README.md`. A change to behaviour a doc describes updates that doc in the
same commit:

| Doc | Follows |
|---|---|
| `docs/configuration.md` | `src/accelerate/config/`, `src/accelerate/action/run_workflow.nim`, `src/accelerate/workflow_condition.nim` |
| `docs/modules.md` | `src/accelerate/action/internal_functions/`, `src/accelerate/plugins/` |
| `docs/content.md` | `src/accelerate/action/internal_functions/yaml_loader.nim`, `key_stack.nim` |
| `docs/routing.md` | `src/accelerate/types/render_state/`, `test/path_router_spec.nim` |
| `docs/templates.md` | `src/accelerate/plugins/`, `src/accelerate/page_context.nim` |
| `docs/builds.md` | `src/accelerate/action/build.nim`, `src/acc/dev_server.nim`, `src/acc/json_log.nim`, `src/acc/cli.nim` (`--log-format`), `src/accelerate/change_set.nim`, `src/accelerate/render_filter.nim`, `src/accelerate/output.nim`, `src/accelerate/build_id.nim` |
| `docs/library.md` | `src/accelerate.nim`, `src/accelerate/action/build.nim`, `src/accelerate/state.nim`, `src/accelerate/logger.nim`, `src/accelerate/run_command.nim` |

Examples in the docs use generic data (`posts`, `products`, `brands`), never
a real site.

## Architecture

Accelerate (Acc) is a static site generator implemented in Nim. It uses a workflow-based build pipeline where each step operates on shared state.

### Core Components

**Library and command** (`src/accelerate.nim`, `src/acc.nim`):
- `accelerate` builds sites, for any program. `src/accelerate.nim` is its whole
  public API, with everything behind it in `src/accelerate/`. It must never end
  the process, print, read arguments, or change the process's environment or
  working directory, except for what `owns_process` allows
- `acc` is the command on top of it, in `src/acc.nim` and `src/acc/`: arguments
  (`cli.nim`), what changed according to git or file times (`changes.nim`), the
  terminal, exit codes, `init`, `clean`, the dev server and the file watcher.
  Nothing in `src/accelerate/` may import from it
- Modules import each other by relative path. Nim looks others up in one list of
  directories for the whole program, where a host's `config` would be taken for
  ours
- `src/acc/dev_server.nim` - Async HTTP server with WebSocket live reload and native
  file watching. Binds before the initial build: `--port` is used exactly or
  the run stops, and without it the first free port at or above 1331 is
  taken, so several sites can be served at once
- `src/acc/dev_server/forwards.nim` - `dev_server.forward` in acc.yaml: paths
  the dev server passes on to another server, read from the config's
  passthrough (`genericConfig`) at startup, since the library has no use for
  them. `Host` and `Origin` pass through, as a production proxy's would
- `action/build.nim` - One build, from a change list to a `BuildResult`: the
  cache, what can be narrowed, the "build" workflow (or all workflows), and what
  a failed build leaves for the next one in `state.unfinished`. Keeping the
  changed files would not be enough: loading a file again that loaded before
  finds no difference and names no pages, so the pages are kept too
- `action/run_workflow.nim` - Executes workflow pipelines with step orchestration

**State** (`src/accelerate/state.nim`):
- A build takes the `State` it works on as an argument, all the way down, so
  one process can have several sites open (`test/two_sites.nim`,
  `docs/library.md`). There is no global one
- A workflow's `env:` goes into `State.env`, which conditions and commands
  read. Only with `owns_process`, as the command has it, is it set in the
  process as well
- A path outside the site's directories goes through `state.resolve`, and an
  output file's through `state.output_path`: nothing may depend on the working
  directory of the process, which a library does not control
- `State` ref object holds: `context` (a `ContextStore`), `config`,
  `render_state`, `source_files`, `current_step`, `current_workflow`, and what
  a selective build needs (`changed_content`, `changed_sources`, `unfinished`, ...)
- The context is a `ContextStore` (`types/context_store.nim`), an arena read
  and written through node ids, not through paths written as text
- A step that works on values as they are stored, `@markdown`, declares a
  test on a value's path and text (`types/value_tests.nim`) before the build.
  The loader tests each value as the parser creates it, with a `LoadVisitor`
  that `loadJson` and `yamlToArena` call, and records the slots once the file
  is merged. A script's changes call `test_values` on each value the merge
  wrote and each subtree it bound, not on what they left as it was, and
  `put_back` finds the slots' nodes again by path. The step takes the slots
  that passed: it does not search the context. It replaces each value in
  place, a list entry with `arrSet`, and removes the slot at that path from
  every list (`converted`), so no later step converts it again. The HTML's
  origin keeps the node it replaced: `ContextStore.converted_from` reads the
  Markdown back, for a value `@markdown` wrote only. `mergeFrom` hands the history of this build's node, or none, to the node
  `put_back` keeps,
  and a script's changes are made under an origin of their own

**Workflow & Step System** (`src/accelerate/config/types.nim`):
- `Workflow` contains steps or references to sub-workflows, with optional `if` conditionals
- `Step` can be a `module` (built-in), `script` (JavaScript, run in the
  embedded engine), or `command` (shell)
- Steps have optional `arguments`, `dependsOn`, `timeout`, and `onFailure`
  fields. Only `onFailure` is implemented (`continue` downgrades a failed
  step to a warning); `arguments`, `dependsOn` and `timeout` are parsed and
  then ignored: no step is given arguments, steps run in declaration order
  and are never timed out
- `parallel` and `maxConcurrent` on a workflow are likewise parsed and
  ignored; a composition runs its sub-workflows in sequence

**Configuration** (`src/accelerate/config/`):
- YAML config parsed with sections for directories and workflows
- `read_config` in `directories.nim` is the one place that makes directories
  absolute
- CLI options via docopt (`src/acc/cli.nim`)
- Default config file: `acc.yaml`
- Directories: `root`, `src`, `destination`, `content`, `config`, `work`, `scripts`, `build`

**Render State** (`src/accelerate/types/render_state/`):
- Tracks the pages to render: source path, output path, and the arena nodes
  behind `item` and `items`, which the engines render from
- `calculate.nim` computes render state from config, steps, and context
- The engine that renders a template names its output: the router asks the
  plugin for the template's extension (`output_namer` in `registry.nim`) for
  the file name as written, before bindings expand. Both built-in engines use
  `output_name.nim`: drop the engine's extension, keep a known output ending
  (`sitemap.xml.liquid` -> `sitemap.xml`), add `.html` otherwise
- `path_template.nim` parses a template path once into segments, and
  `file_router.nim` expands them against the context. A binding is
  `{[.]collection[(attribute = $key|$parent.x)][attribute[[]]]}`; the user
  documentation is `docs/routing.md` and the specification is
  `test/path_router_spec.nim`, which routes JSON through `test/routing.nim`.
  Scopes, elements and the chain `$parent` walks are NodeIds; the router
  copies nothing out of the arena for a page
- A static template outside any dynamic directory takes the mapping at its own
  path as `item` (`hosting/seo.liquid` -> `hosting.seo`; the last key is the
  output name less its extension, so `version-1.2.liquid` -> `version-1.2`),
  and the whole context when there is none. One
  named `index` below the root also takes its directory's mapping entries, but
  `index`, as `items`, by key. `content_lookup.nim` does both, and
  `page_overlays.nim` does it again while the page is tracked. A path that has
  a mapping is read like any value. One that has none is looked up untracked,
  since a miss in the arena depends on every key of the node it stops at (the
  root, mostly), which a shrinking list rebinds. The page reads an
  `@content:<path>` entry beside the partials' instead, and `compute_stale`
  writes it once a mapping is there (`change_content_paths`)
- `file_list.nim` generates relative file paths from source directory with glob filtering

**HTML post-processing** (`src/accelerate/types/html/`):
- `document.nim` - `tokenize` holds a rendered page as a flat array of
  spans into the rendered buffer, with a parent index per token. Edits
  are marks, not rewrites: a pass drops, writes a new value or inserts
  markup, each is logged on its part, and `serialize` copies the source
  between the logged edits in whole runs. Whatever no pass touched comes
  out byte for byte, inside an edited tag too. The `dropped` flags are
  read-only outside the module (`drop_token`, `drop_attributes`), since a
  flag set behind the log would never be written out.
  `serialize(minify = true)` walks every token instead, and writes
  each tag afresh. The tokenizer and the name lookups are compiled without
  runtime checks in a release build only, so run the tests without
  `-d:release`: that is where a bad index is caught
- Not a tree on purpose: Nim's `htmlparser` cannot round-trip a page
  (it drops the doctype, reorders attributes and escapes script), and a
  DOM allocates per element. A flat array gives ancestor queries as
  integer hops and serializes byte for byte
- A document is a small forest of **parts**: the page is part 0 and
  every insertion is a part of its own, tokenized once when it was
  handed over. So a later pass sees what an earlier one added — the URL
  hasher rewrites a `srcset` another pass just wrote — and passes
  compose in any order. A part's roots know which element they hang
  under, so `parent_of` crosses the seam
- An address is therefore a `Node` (part plus index), not an index, and
  nothing a pass does moves one: a `Node` stays good for the life of the
  document. `ordered` / `nodes` is the one definition of document order,
  which both traversal and serializing read from
- `insert` grows `tags_present` / `attrs_present` by what arrived. It
  has to: those sets are what every bail-out tests, so leaving them
  alone would make a pass skip the page before reaching the part
- `tags.nim`, `attrs.nim` - the vocabularies, resolved to an enum at
  parse time through a compile-time hash table, so later questions are
  set membership tests. `VoidTags` is load-bearing: an element with no
  end tag must never join the open-element stack, or the parent chain is
  wrong for the rest of the page
- `selector.nim` - CSS selectors over that forest, compiled once and run
  per page. Type, `*`, id, class, attribute (all six operators),
  compounds, grouping, descendant, child and `:not()`. Matching is right
  to left and allocates nothing; a selector whose tags or attributes the
  page lacks reads no tokens at all. The combinators walk `parent_of`,
  so an element a pass inserted matches `picture > source` exactly as
  one the template wrote does. Sibling combinators and the structural
  pseudo-classes need three more fields on a token — see
  `html-selectors.md`, which is the reference to update when adding to
  the syntax
- `picture_sources.nim` - the worked example of a pass: find every
  `picture > img`, derive a URL per format from the img's `src` or
  `srcset`, and insert a `<source>` for each in front of the img. The
  caller says which derived files exist; the img is never touched, so a
  page whose derived files never turned up still renders. What it
  inserts is ordinary document, so the URL hasher reaches it whichever
  order the two run in
- `set_attribute` adds an attribute by copying the element's run of attrs
  to the end of the part and appending to it, so everything that reads
  attributes is unaffected. Its name goes at the end of the part's `src`,
  past `page_len`, which is where the page itself stops
- `page_host.nim` puts a `Document` behind `script/types.PageHost`, the
  only thing a script engine sees of it. `@postprocess`
  (`src/accelerate/action/internal_functions/postprocess.nim`) takes each page this
  build rendered, runs the step's scripts over one document and puts it
  back if it changed. User documentation: `docs/modules.md`
- `script/state_host.nim` is the same for the build context. A script's
  reads are recorded under `@script <script> -> <output>`, which
  `compute_stale` turns back into the page to render. An engine may cache
  what it read for one `Pass.run` only: a hit on a later page would be a
  read that page never recorded

**Output** (`src/accelerate/output.nim`, `src/accelerate/build_id.nim`):
- `write_pages` and `copy_outputs` are the only code that knows the output
  mode: `overwrite` (the default for `acc dev`) or `rename` (the rest)
- No module writes a page. An engine hands it to `add_page`, `@postprocess`
  changes it in `state.pages`, and `write_pages` writes them all
  when the workflows are done
- What may look at the output on disk has to have the pages written first.
  `reads_output` in `run_workflow.nim` says which steps do, and a condition
  that tests a file does too. A step that reads another directory is added there
- The site's own files are read with `state.read_source`, once per build. After
  a command or a script it looks at their time and size again. Neither they nor the pages outlive the
  build: `release` in `action/build.nim` lets go of them
- `context.cache` describes one output directory. A build that saves it writes
  the same random id to `<work>/build-id` and `<destination>.build-id`, and a
  process loads the cache only while they agree. Both are deleted before a
  build or `acc run` writes output, and renewed when one has succeeded. A site
  that stays open compares them with its own `state.build_id` before each build,
  and starts over from the cache when another process has built there

**File Watcher** (`src/acc/fswatch.nim`):
- Native implementation using platform-specific APIs (FSEvent on macOS, inotify on Linux)
- No external fswatch dependency required

**Plugin System** (`src/accelerate/plugins/`):
- Template engines register via `registry.nim` by name and file extensions
- `shared_types.nim` defines `TemplateEnginePlugin` (name, extensions, run
  proc, and `output_name`, which names a template's output file)
- Built-in engines: `mustache_engine.nim` (`.mustache`), `liquid_engine.nim` (`.liquid`)
- `run_workflow.nim` checks the plugin registry before hardcoded module dispatch
- New engines can be added by implementing the plugin interface and calling `registerEngine`
- Every engine binds the same per-page context keys, defined in
  `src/accelerate/page_context.nim`: `item`, `items`, and `page` (currently `page.path`,
  the URL the page is served at, derived from its output path). Those names are
  reserved — a content file that would bind one of them is warned about by the
  YAML loader, since the render pass overwrites it.
- acc registers its own Liquid filters into pitchfork's shared filter registry:
  `git_filter.nim` adds `git_object_id` (a repository path's short object id at
  `HEAD`, which shallow and full clones agree on). Its shas live in the arena,
  in `ContextStore.files` — an object detached from the context root, so no
  template or whole-context read sees it — each written by an `@file <path>`
  consumer and read under the rendering page's consumer. `compute_stale` in
  `render_filter.nim` refreshes the shas of changed files, then asks
  `invalidatedBy` once for those writers and the `@load` writers of changed
  content together
- A Liquid filter is given no state. `git_object_id` finds its site through a
  thread-local store that `with_git_files` sets while `run_workflow.nim` runs
  an engine, and puts back after it. What git answered is kept for one build,
  in `ContextStore.git`
- A selective build loads only changed content (`can_load_changes_only` in
  `yaml_loader.nim`). What it loads, converts and lets scripts change goes to
  fresh nodes, while those the pages have read are set aside
  (`ContextStore.set_aside`). `settle_context` in `render_filter.nim` then brings
  the old nodes up to date before the first page step, so that only values that
  differ in the end make a page stale: `put_back` merges the fresh nodes into
  them and binds a fresh node where an old one has to go. `test/cached_content.nim`
  compares such builds with full ones
- Content is parsed into an arena of its own (`loadContent`) and merged into the
  context from there (`mergePath` with an arena, in `context_store.nim`), so a
  file that does not parse changes nothing. `test/direct_loaders.nim` compares
  what it loads with `direct_loaders.frozen.txt`, the output of the JsonNode
  path it replaced

**Template Engine** (`../pitchfork/`):
- One bytecode VM with per-language frontends ("tines") under `src/pitchfork/tines/`
- Both built-in engines run on it: `liquid_lib.nim` and `mustache_lib.nim` are
  the per-language convenience APIs. acc renders through them against the
  arena (an `Arena` and a root `NodeId`), lazily, so context reads are tracked
  by node identity rather than by dotted path. Each also takes a `JsonNode`,
  which acc does not use
- Both support pre-compilation via `CompiledTemplate` for reuse
- Partials are passed in as a name -> source table; acc collects them from the
  step's search and partial directories, resolved against the project root

**Script Execution** (`src/accelerate/script/`):
- `.js` and `.mjs` run on QuickJS-ng, compiled into the binary from the
  sources in the `quickjs` package, which also binds the C API. Nothing is
  loaded at run time
- `types.nim` is the contract between the engine and acc, in plain Nim types:
  `StateHost` is the build context (`state_host.nim` implements it over the
  arena), and `PageHost` a rendered page as a pass may touch it
  (`types/html/page_host.nim`, for `@postprocess`). `engine.nim` knows
  JavaScript and nothing about either
- One engine is one runtime, kept for a whole step. A pass is a module whose
  default export is called per page. There is one `page` object per engine,
  and it and the elements reach the current host through the engine, so
  nothing is bound again per page. An element carries the number of the call
  it was made in, and throws when it is used in a later one
- Passes share one global scope. `run_script` makes a new one per script and
  is the only place with `readFile`, `writeFile`, `exec` and `execOutput`
- `context` is a lazy Proxy over a `StateHost`, in passes and in scripts. The
  proxy's target is the cache, and the attributes of a property there say
  whether it was read, is missing, or is a known key with no value yet. The
  cache lasts for one `run` and no longer, since the arena records each host
  read against the page being worked on: a value carried over to the next
  page would be a dependency nobody recorded. For the same reason only what
  needs the length or the keys may ask the host for them
- Writes stay in the proxies' targets. When a script has ended, `changes`
  finds the top-level keys with a change somewhere below them and hands them
  to `StateHost.write` in one call
- Every callback from C is `raises: []`: a Nim exception must not pass
  through the engine's frames, so `guarded` turns it into a JavaScript one.
  A struct type bound from the header must list every field, since Nim leaves
  the ones it does not know uninitialized
- `settle` runs the pending jobs after every call, also a failed one, or
  they would run as part of the next page
- A build without `-d:release` aborts when an engine is closed with a value
  still held, so run the tests without it. With `-d:release` they print
  timings
- A script step that cannot run (missing file, another extension than `.js` or
  `.mjs`, an error in the script) fails like any other step, so
  `on_failure: continue` applies

**Logger** (`src/accelerate/logger.nim`):
- Importing it does nothing: the level is `lvlNone` until `init_logger` (the
  terminal, for the CLI) or `set_log_handler` (a callback, for a program that
  has acc inside it) is called. The two can be combined
- A log call is a template that compares one global with a constant before it
  evaluates its arguments. Keep it that way, calls sit in hot paths
- Entries are collected only for an output that writes a file, see `addOutput`
- A call of keyed values only, `notice {event: "step_end", status: "ok"}`, is an
  entry without text: only a log handler gets it. The build logs balanced
  `build_`, `workflow_` and `step_` `start`/`end` events; `docs/library.md`
  lists the events and the keys, which a new call should reuse
- `log_call` refuses at compile time a key a JSON line has of its own
  (`reserved_log_keys`: `time`, `level`, `thread`, `workflow`, `step`,
  `message`, `label`, `origin`) and a key given twice in one call
- `acc --log-format json` (`src/acc/json_log.nim`) is a log handler of the
  command's: one line per entry, built whole and written with one `write` under
  a lock, no queue and no thread for it. It moves stdout to a descriptor of its
  own and points fd 1 at stderr, so nothing else lands between the lines. It
  also opens the site without `owns_process`, so a command's output is read and
  logged as for a library host, and `env:` reaches commands through their
  environment rather than `putEnv`. The
  command's `start` and `end` records go past the level. Every way out of
  `build` and `run` goes through `leave` (`fail` does), so `end` is written
  once; a crash reaching `main` writes it through `crashed`, and SIGINT/SIGTERM
  through a thread that a signal handler wakes by a pipe, since the handler
  itself must not take the lock. The end is lost only to a segfault, `abort`
  or SIGKILL, and on Windows, which has no signal handling here, to any stop

### Dependencies

Dependencies are declared in `acc.nimble` and resolved by nimble — there is no
vendored `deps/` tree and no Atlas workspace. `nimble install -y` from a fresh
checkout is enough to build. The package installs the command, and
`accelerate.nim` with `accelerate/` for programs that use the library. Those do
not get `src/nim.cfg`, so a define set there has to be in `docs/library.md` too.

- Third party: glob, yaml (NimYAML), docopt, markdown, regex, ws. markdown is
  pinned to the head of nim-markdown's pull request 78 and matches with regex,
  chosen by a define in `src/nim.cfg`, so nothing loads pcre
- No external fswatch library needed (native implementation)
- No external mustache library needed (pitchfork renders both languages)

Three sibling projects are ours, declared by git URL in `acc.nimble` and also
listed as paths in `src/nim.cfg`, so a checkout that keeps them side by side
compiles against those working copies rather than an installed snapshot:
- `../pitchfork/` — the template engine
- `../arena_context_store/` — the build context store
- `../quickjs/` — QuickJS-ng and the binding to it

### Build Pipeline Flow

1. Parse CLI args and YAML config
2. Resolve directory paths (root, src, destination, build, etc.)
3. For the "build" workflow (or all workflows):
   - Calculate file list from source directory using step globs
   - Calculate render state (maps source files to output paths with context data)
   - Execute each step in order (module, script, or command)
4. Dev server watches for file changes and triggers rebuilds with WebSocket reload
