# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- An `@json` step loads JSON content files, as `@yaml` loads YAML ones, with
  the default glob `**/*.json`. An `@yaml` step whose glob names `.json` files
  still loads them.

### Changed

- Behaviour change: a `@yaml` step without `glob` loads every `.yml` and
  `.yaml` file under `content`. Its default was matched against the wrong
  kind of path, so such a step loaded nothing, silently.
- A build that continues from an earlier one loads only the content that
  changed also when more than one step loads content: the files of all of
  them are chosen together before the first one loads. It used to load
  everything. A script or command between two such steps, or such a step
  after one that renders pages, still loads everything.
  The cache records the keys each content file was bound at, so its format
  changes and the first build after updating loads everything.

### Fixed

- With more than one step that loads content, each file is loaded, unloaded
  when removed, and compared for `acc dev`'s overlap warnings at the key its
  own step gives it. The last step's `context_path_prefix` was used for every
  file, so a removed file of another step stayed in the context.
- An unknown `--log` value stops `acc` with exit code 1 and a message naming
  the accepted ones. It used to be taken for `all`.
- `acc run` with a workflow the config does not define exits with code 1 and
  says so on stderr, also under `--log silent`. It used to exit 0.
- `acc dev` serves `.xml` as `application/xml`, `.mjs` as `text/javascript` and
  `.webmanifest` as `application/manifest+json` instead of
  `application/octet-stream`.
- The kqueue file watcher (macOS, BSD) hands the event kinds a watch asks for
  on to the watches it makes for subdirectories. No caller sets them, so
  nothing behaves differently today.
- `read_config` is exported by `accelerate`, as `docs/library.md` says. A host
  program had to import `accelerate/config` to call it.
- A content file that does not load fails the build with a message that names
  the file and says what went wrong, and for one that cannot be merged, the
  key. A malformed JSON file or a key below one that holds a scalar used to
  end it with only "Unknown exception!" in the log.

## [0.5.0] - 2026-12-31

### Added

- `test/run_all.sh` runs every test, the library's import check and, given a
  binary in `ACC`, the smoke site, and says which failed. New test files are
  found without editing it. CI runs it on Linux, macOS (ARM and Intel) and
  Windows, and a release is made only when it passes everywhere.
- `test/run_all.sh` compiles and runs the test files one per core at a time,
  each with a temporary directory of its own, and still reports them in order.
  `JOBS` sets how many run at once; `JOBS=1` runs them one after another. Each
  of those slots compiles into one cache of its own, which the programs it runs
  in turn reuse, so nim and the C compiler redo only what differs.
- CI links the prebuilt QuickJS library of the quickjs release (now 0.2.0)
  into the release binaries and the tests instead of compiling the engine,
  checked against `tools/quickjs.sha256`. `tools/fetch_quickjs.sh` fetches it
  for local builds too; a failed download compiles the engine in, with a warning.
- `acc dev` warns when more than one content file sets the same value, such
  as `shop.yaml` with a `list:` key and `shop/list.yaml`, naming the files
  and the one whose value is used. After a rebuild it warns about new ones
  only and says which are gone. `acc build` does not look. After a rebuild,
  `acc dev` parses the files it loaded again a second time, on their own, to
  see values that two of them merge one by one: see `docs/content.md`. For a
  program using the library, `site.content_overlaps(parse_unseen)`.

### Changed

- Behaviour change: content files are loaded in sorted order of their path
  instead of the order the filesystem lists them, so a build gives the same
  result on every platform. A template that loops over a directory of
  content files may see its entries in another order than before on the
  same machine.
- Breaking: `manifest_version: v1` is required in `acc.yaml`. A config
  without it, or with another value, is an error that names the file and the
  supported version.
- The engine that renders a template names its output file, not the router.
  Both built-in engines drop their extension and keep what is left when it
  ends in an output extension, adding `.html` otherwise: `sitemap.xml.liquid`
  builds `sitemap.xml` instead of `sitemap.xml.html`, and `about.html.liquid`
  builds `about.html`. `about.liquid` still builds `about.html`, and a page
  named by a value with a dot in it, `{posts[slug]}.liquid` with
  `leaving-node.js`, still builds `leaving-node.js.html`. A template engine plugin
  names its outputs with `output_name`; one without it, and a file no engine
  claims, keeps the old rule.
- Behaviour change: an absolute path given to `--src`, `--destination`,
  `--work` or `--build` is used as given, as the same path in `acc.yaml`
  already was. Until now the flags put it below the site root, so
  `acc build -d /tmp/out site` wrote to `site/tmp/out`. A relative path is
  below the site root as before. This reaches `acc clean` too:
  `acc clean -d /tmp/out` now deletes `/tmp/out` and `/tmp/out.build-id`, and
  the build id of an absolute destination is written next to it, outside the
  site.
- A static template outside any dynamic directory gets the content at its own
  path as `item`, instead of the whole build context: `src/about.liquid` has
  `content/about.yaml`, and `src/products/return-policy.liquid`
  `content/products/return-policy.yaml`. Only a mapping counts; without one
  `item` is the whole context as before. A template that read its content
  through `item` by name, `{{ item.about.title }}`, now reads
  `{{ item.title }}`, or `{{ about.title }}` as before. A template that
  assigns `item` itself is not affected.
- A static template named `index` below the root, like
  `src/posts/index.liquid`, gets the mapping entries of `posts`, but `index`,
  as `items`, ordered by key. They used to be empty.
- Behaviour change: `@markdown` converts two cases differently, both of
  which went wrong before. A value under a key with a dot in it,
  `"a.b": {intro-markdown: {text: …}}`, is converted where it is, instead of
  at a new `a` → `b` path beside it. A list inside a list has its entries
  converted where they are, instead of getting their HTML at a new key named
  after its path.
- Behaviour change: `@markdown` replaces an entry of a list with its HTML,
  as it does a key's value. A list used to keep its Markdown entries and get
  their HTML added at the end, so `["# One", "*two*"]` became four entries;
  it now becomes two. A template that read the HTML from the end of a list
  reads it at the entry's own place.
- Behaviour change: a value that one `@markdown` step converted is left
  alone by every later `@markdown` step of the build, whatever its options,
  instead of being tested and converted again. A value stored at the same
  place afterwards, by loading the file again or by a script, is converted
  as before.
- The Markdown a value was converted from stays readable behind its HTML,
  for a program that uses the library: `ContextStore.converted_from`, which
  gives nothing for a value `@markdown` did not write. A script's changes
  test only the values it wrote, so one it left is not converted again. This
  needs the arena_context_store release with `replacedNode`.
- The context cache format is at version 6, as the arena's saved layout
  changed and an old cache holds lists with HTML added. A cache written
  before is ignored with a warning, and the next build builds everything.
- `@yaml` tests each value for `@markdown` as it parses it, instead of
  walking everything at a file's key once the file is merged. It uses the
  visitor `loadJson` takes since arena_context_store 0.3.0. What is
  converted is unchanged.
- Requires arena_context_store 0.3.0 and pitchfork 0.8.0. The arena's saved
  layout changed, so a context cache written by an earlier acc is ignored
  with a warning and the next build builds everything. Nothing else changes
  for a site: what both removed, acc no longer used.

### Removed

- Breaking: a config from before acc 0.2 no longer builds. acc used to convert
  a top-level `build:` list of plugins into workflows, with the 0.1 directory
  defaults, `content_root` and the old route grammar, where `{a.b}` in a
  template name grouped collection `a` by `b` when there was no `a.b`. Such a
  config is now an error that says what it is; write its steps as a workflow
  and the grouping as `{a[b]}`. `acc init` no longer ignores an empty
  `accelerate.json` left by acc 0.2.1 and earlier. For a program that uses
  the library, `Config.legacyPaths` is gone, and `build` is no longer
  removed from `genericConfig`.
- The router no longer copies each page's `item`, `items` and parent out of
  the context as JSON: a page carries the context nodes the engines already
  rendered from, and `$parent` in a filter is read from the nodes of the
  enclosing entries. What a page receives is unchanged. Routing a site whose
  static templates take the whole context no longer copies it either.
- Breaking for programs that `import accelerate`: the JsonNode entry points
  of the build context, left from before it was held in an arena, are gone.
  On `ContextStore`: `setPlainPath`, the `{}` and `{}=` operators, `$`, and
  `mergePath` with a JsonNode (merge an arena instead, as content loading
  does: `loadContent`, then `mergePath(keys, arena, root)`). From the content
  loader: `yamlToJson`, `jsonToJson`, `contentToJson`, `yamlLoad` and
  `registerContentLoaders`, which registered a loader with the arena that
  nothing called. Also `runWorkflowByName` (use `runWorkflow` with
  `findWorkflow`), and the unused `ContextKeyFormatError` and
  `ContextNodeAssignmentError`. A build gives the same output as before.
- Breaking for programs that `import accelerate`: `@markdown` no longer
  reads and writes the context through paths written as text, and what did
  is gone: `setAccPath` and `getPath` on `ContextStore`, the `{}` and `{}=`
  operators on `State`, and `State.markdown_sources` and
  `markdown_sources_complete`, with `note_markdown_sources`. A step declares
  a test on values instead (`ContextStore.value_tests`), and what stores a
  value runs it (`test_values`). `@markdown` no longer copies the context to
  JSON to look for its values.
- Dead code and files: an unfinished config reader that nimble installed
  with the library (`accelerate/types/config/file_v2.nim`), an empty module,
  a dangling `script_runners/` symlink, unused helpers in the config, logger
  and path modules, the file watcher's unused callback and `startWatching`,
  and the command's unreachable test action. The library no longer exports
  `getGenericConfig`, `split_config_path`, `keeps_build_id`, `write_output`,
  `copy_output`, `posInfo` or `echo_with_line_info`; `write_pages` and
  `copy_outputs` write the output.
- `logger.nim` no longer marks itself `{.used.}`, so a module that imports
  the logger without logging is warned about.
- A build no longer prints every routed file and output path as warnings
  (`[FILTERED FILE LIST]`, `[CALCULATE_RENDER_STATE]`). The router is handed
  only the files the template engines render, not those of `@copy` or
  `@yaml` too; what a build writes and records is unchanged.
- For contributors: `--deepcopy:on` and `-d:nimDebugDlOpen` are gone from the
  build and test commands, since nothing uses `deepCopy` or loads a library;
  `tasks/release.nims`, which the release workflow replaced, and three design
  notes in the repository root are deleted. `LICENSE` now holds the GPL-3.0
  text that `acc.nimble` declares, and `test/test_config.nim` runs on its own
  instead of being included by the config module.

## [0.4.0] - 2026-12-29

### Added

- `acc dev` can forward requests under a path to another server, as a site's
  web server does in production, configured under `dev_server.forward` in
  `acc.yaml`. The request keeps its method, body and headers, `Host` and
  `Origin` included, and a header can be added from an environment variable,
  so a key stays out of the config.
- JavaScript is built into acc: `.js` and `.mjs` script steps run on
  [QuickJS-ng](https://github.com/quickjs-ng/quickjs) 0.18.0, compiled into
  the binary, so they need nothing installed and may use current JavaScript.
- A script reads the build context as it asks for it instead of getting a copy
  of all of it, and its changes are written in one go when it has ended. A
  script that fails writes none of them.
- `@postprocess`, a module that runs JavaScript over the pages a build has
  rendered: it selects elements with CSS selectors, reads and changes their
  attributes and adds markup around them. Whatever no script touched is
  written byte for byte as the template made it. The scripts read the build
  context too, and a page is rendered again when something its script read
  has changed.
- `--output MODE` picks how output files are written. `rename` writes a new
  file beside the target and renames it over, so an output file that is
  read-only or hardlinked into an earlier release is replaced and the release
  keeps its content. `overwrite` writes in place. What `command:` and
  `script:` steps write is not affected.
- A build id ties the cache to the output directory it describes. It is
  written to the work directory and next to the output directory, as
  `public.build-id` for a `destination` of `public`; add that file to
  `.gitignore`. When the two differ or one is missing, acc ignores the cache
  and builds everything, whichever `--using` was asked for. That covers a work
  directory used with another output directory, and the build after one that
  failed, was interrupted, or ran with `--no-cache` or as `acc run`.
  `acc clean` removes the file.

- Acc can be used as a library. A Nim program that requires this package can
  `import accelerate`, open any number of sites and build them, selectively or
  in full, without starting a process for each. It gets lists of what was
  written and removed, what failed as data, and the log through a callback. See
  [docs/library.md](docs/library.md).

### Changed

- A first build writes each page and asset straight to its place instead of
  through a temporary file, and pages and assets are written on several
  threads.
- `@markdown` converts the values `@yaml` noted while loading instead of
  walking the whole context, unless a step that can write the context ran
  in between.
- A `@copy` asset that cannot be copied no longer stops the others; the step
  fails afterwards with the names of those that could not.
- Mustache templates read the build context lazily, as Liquid ones do, instead
  of each page converting all of it. A site of 290 Mustache pages builds in a
  seventh of the time, and a content change renders only the pages that read
  what changed rather than every Mustache page.
- Requires arena_context_store 0.2.0. Clearing a page's records before it
  is rendered no longer scans the access log, the cache is saved and loaded
  as blocks of memory, and an object with many keys, such as a directory of
  content files, finds a key through an index. A cold build of a site with
  1,800 pages and 1,900 content files took 3.2 seconds and now takes 1.8. A
  cache written by an earlier acc is ignored with a warning and written
  again by the first build.
- Requires pitchfork 0.7.0. Since 0.5.0 it shares compiled partials between
  renders and reports the partials a render used; a Liquid filter registered
  under a name already in use fails, and `date_now` is gone. 0.6.0 fixes
  Liquid where it differed from Ruby Liquid, so some pages render
  differently: `and` and `or` no longer bind tighter than comparisons,
  `first` and `last` of nothing are nil, a comparison with nil is false
  instead of an error, `date` keeps a time's own UTC offset, and an
  include's parameters reach the includes nested in it. 0.7.0 goes further
  the same way: `blank` is a keyword, and a variable of that name can no
  longer be read whole; nil is not `empty`, so use `blank` for a test that
  nil should pass; nothing `contains` nil or false; and an unknown operator
  in a condition or a comment that is not closed fails the page instead of
  rendering something else. It adds the `has`, `reject`, `find`,
  `find_index` and `squish` filters and the `doc` tag, and `break` and
  `continue` no longer hang or lose the rest of a page. See pitchfork's
  changelog for each.
- A change to a Liquid partial renders the pages that include it instead of
  the whole site. Pages record every partial they ask for, nested ones, those
  named by a variable and those that were missing, so a new partial renders
  the pages that wanted it. Mustache partials still render everything.
- In a build that continues from the cache, `@copy` copies the assets that
  changed and looks at no other, instead of comparing every asset with its
  copy.
- A selective build loads only the content files that changed, and those that
  share a key with them or that a script changed, instead of all of them. On an
  1,800-page site a change to a stylesheet takes 0.7 seconds. See
  [What is loaded](docs/builds.md#what-is-loaded).
- A plain `acc build` starts from an empty context, so the cache no longer grows
  with every build.
- Editing one entry in a content file no longer renders the pages that show the
  Markdown of the other entries.
- Pages are written when the workflows are done, or before a step that may look
  for them as files, instead of one by one as they render. A page that
  `@postprocess` changes is written once instead of twice. A page that cannot
  be written fails the build, also when its template step has
  `on_failure: continue`. See
  [When pages are written](docs/builds.md#when-pages-are-written).
- Templates, partials, content files and scripts are read once per build, not
  once per step. After a `command:` or `script:` step, those that changed are
  read again.
- A build that fails ends with one line that says why, also with
  `--log silent`, where it used to end with Nim's stack trace. The exit code is
  1, as before.
- `acc dev` looks at the build id before it rebuilds. When `acc build` has built
  to the same directories meanwhile it continues from there, and after
  `acc clean` or `acc run` it builds everything.
- `acc build` and `acc run` write with `rename`; `acc dev` still overwrites.
- `--using=git` builds everything when there is no cached build to continue
  from. It used to render only the changed templates' pages, and the build
  after it took the rest for rendered. With `--no-cache` it still narrows.
- The first build after upgrading is a full one, since the existing cache has
  no build id.
- Content files are parsed straight into the build context's store, without a
  JSON tree in between, and compared with what is loaded there node by node.
  A selective build compares what it loaded with the last build's content the
  same way, and asks once which pages its changes affect instead of once per
  changed file. What is loaded and which pages a change renders are as before.

### Fixed

- Editing or removing a partial outside a declared `partial_directories`
  folder, such as `src/partials/header.html` included by `{% include %}`,
  rendered no page again in a build that continues from the cache.
- A page that shows what a `script:` step wrote is rendered again when that
  changes. A selective build left it as it was.
- Editing one of two content files that share a key, such as `shop.yaml` and
  `shop/list.yaml`, renders the pages that read the other. A selective build
  could leave them as they were.
- `acc dev` does what a failed rebuild left undone. When a step failed, the
  pages of the steps after it kept their old content, also once the error was
  gone, until something they use was changed again. After a first build that
  failed, everything is built until one succeeds.
- `@copy` no longer deletes a page that the same build rendered, or skips a
  file that is to replace one. The manifest no longer lists a file as removed
  that another step of the same build wrote.
- A content file that is deleted in the same change as a partial, a script or
  `acc.yaml` no longer stays in the site when `--using=git` or `acc dev` then
  builds everything.
- A mapping given as a step option is loaded as data. It used to become one
  string with the YAML library's own rendering of it.
- A YAML content file with an alias of an anchor that is not defined, or an
  alias inside the node its own anchor is on, fails the build with an error.
  acc used to crash on it.

### Removed

- Script runner libraries, and with them the Duktape one. acc no longer looks
  for a `script_runners/` directory, which can be deleted. Only `.js` and
  `.mjs` files can be a `script:` step; use a `command:` for anything else.

## [0.3.0] - 2026-12-15

### Added

- A `git_object_id` Liquid filter for cache-busting asset URLs —
  `{{ "src/assets/css/fonts.css" | git_object_id }}` renders the file's short object id in
  the checked-out commit (its blob id at `HEAD`, first 7 characters). It
  changes exactly when a commit changes the file, and needs no history, so a
  shallow clone renders the same id as a full one. The path is a repository
  path, from the repository root, whichever directory of the repository the
  site lives in; a directory gives its tree id. Uncommitted edits do not
  change the id. A file that exists but is not in the checked-out commit
  renders an empty id with a warning, while a path that does not exist, or a
  site outside a git repository, fails the page. The ids live in the arena,
  each written by its file's own consumer and read by the page that renders
  it, so dependency tracking covers them like any content: a selective build
  (`--using=git`, `--using=mtime`, or a dev server rebuild) whose changes alter
  a file's id re-renders exactly the pages that read it — an `index.html` that
  cache-busts its stylesheets re-renders when one of them is committed, and not
  for an uncommitted edit, which leaves the id as it was.

### Changed

- The context cache format is version 3, to persist the file ids.
  The first build after upgrading ignores the old cache with a warning and
  builds everything.
- `@markdown` no longer uses pcre, so acc neither loads it at startup nor
  needs it to build. The Markdown parser is the same one, matching with the
  `regex` package instead.
- Building acc requires Nim 2.4.4.
- Requires pitchfork 0.4.2, which no longer uses pcre. It also fixes a
  nested `else` ending its outer block, and `case` rendering its `else` along
  with a matching `when`.

## [0.2.6] - 2026-11-29

### Added

- `docs/` documents acc one topic per page: configuration, modules,
  content, routing, templates and builds, each with examples built on a
  test site. The README keeps the overview and links each page.

### Changed

- A script step that cannot run fails the build. A missing file, a file with
  no runner for its extension, a `.nims` script (Nimscript steps are not
  implemented yet) and an error raised inside the script were logged and the
  build exited 0, so a site whose script generates content published without
  it. `on_failure: continue` turns the failure into a warning, as for any
  other step.
- A step naming a module acc does not have, such as a misspelt `@yml`, fails
  the build with `Unknown module: @yml`. It used to log an error, do nothing
  and exit 0.
- An `@liquid` or `@mustache` step without a `glob` renders every template
  with its engine's extension under `src` (`**/*.liquid`, `**/*.mustache`).
  It rendered nothing before: the engines fell back to a glob that routing
  never saw, so no file reached them. `--show-me config` shows the glob a
  step got.
- Requires arena_context_store 0.1.2 and pitchfork 0.4.1.

### Fixed

- Deleting a content file from a directory removes its page. Unloading the
  file bound null at its key, so the directory kept an entry for it: a
  template paging over the directory went on writing an empty page for it on
  every build until `acc clean`, and loops over the directory still met it.
  The key is now removed, and pages listing the directory re-render without
  it.
- `--using=mtime` notices deleted content files. A timestamp scan only finds
  files that exist, so a deleted file's data, its page and its place in
  listings all stayed. A file the previous build loaded that is gone now
  counts as removed, as under `--using=git`.
- `@copy` skips a `destination` or config directory inside `src`, as template
  discovery already did. With `destination: src/public` it copied the output
  into itself, one level deeper on every build.
- `--show-me files` lists every workflow a build runs, keyed by name. It
  showed only the first workflow with steps, which in the usual setup is the
  loading one, so no templates were listed.

## [0.2.5] - 2026-11-17

### Fixed

- `acc-windows.exe` starts on a machine without pcre. Only the macOS and Linux
  builds were linked against a static archive; the Windows one looked for
  `pcre64.dll` at startup. CI now builds pcre 8.45 from source with the gcc
  Nim compiles with, and links it and the MinGW runtime statically, so the exe
  is the whole install.
- Sites build on Windows. Paths relative to the source and content
  directories came back from the OS with `\`, and everything downstream
  assumes `/`: content in `content/sv/pages.yaml` landed at the context key
  `sv\pages`, a partial was registered as `partials\header` so
  `{{> partials/header}}` did not resolve, and the glob library switches to
  DOS mode on Windows. Relative paths are now written with `/` on every
  platform and globs match the same way everywhere, case sensitively. Hidden
  files are recognised by their leading dot on Windows too, so `.git` is no
  longer walked as source. Debug logging no longer crashes on Windows, where
  it looked for `/src/` in a path written with `\`. And `--using=git` sees
  what changed: on Windows the NUL-separated output it asks git for came
  back with every NUL turned into a newline, so no modified or deleted file
  was recognised. Nor is a line-ending warning from git, common on Windows,
  read as part of that output any longer, where it could turn a deleted file
  into a changed one.
- A workflow's `if:` no longer shells out to `test`, which Windows does not
  have, and which refuses `==` wherever `/bin/sh` is dash (Debian, Ubuntu).
  acc evaluates it itself: `$VAR` and `${VAR}` expand from the
  environment, and `=`, `==`, `!=`, `-n`, `-z`, `-e`, `-f`, `-d` and a bare
  value behave as `test` defines them. Anything else is an error rather than
  a silently false condition, and that includes what the shell would have
  expanded before `test` saw it: `$(...)`, backticks, `${VAR:-default}` and
  `~`.
- `--using=git` finds the changes of a site that is not at the top of its
  repository. git names the files it diffs from the top level, and acc joined
  them to the site root, so every change looked like one outside the site and
  the build fell back to a full one.

## [0.2.4] - 2026-10-09

### Added

- `acc dev` takes the first free port at or above 1331 instead of insisting on
  1331, and `--port` pins one explicitly. Serving a second site meant stopping
  the first, because the port was a `const` and a clash surfaced as an
  unhandled `OSError` traceback — after the initial build had already run. The
  scan covers 1331-1340 and logs the port it settled on, so the banner names
  where each site is being served. An explicit `--port` is deliberately not
  scanned from: it is used or the run stops, since a pinned port is usually one
  something else has to reach. Either way the port is bound before the build,
  so a clash costs a line instead of a full render.

### Fixed

- Live reload survives a non-default port. The injected reload script dialled
  `ws://localhost:1331/ws` literally, so a page served anywhere else loaded
  fine and then never reloaded. It now derives the socket URL from the page's
  own location, which also repairs reload for a site opened over the LAN — the
  server has always bound `0.0.0.0`, but `localhost` in the script meant a
  phone or tablet resolved the socket to itself.
- Released binaries no longer print a `dlopen` failure for a library they go on
  to load. pcre is linked in at build time (`-d:usePcreHeader` against the
  static archive) rather than resolved at startup through Nim's
  `libpcre(.3|.1|).dylib` fallback list, whose first candidate is the Debian
  soname and never exists on macOS. 0.2.2 and 0.2.3 were also built with
  `-d:nimDebugDlOpen`, which reported that successful fallback as a seven-line
  error ahead of acc's own output; that flag is gone from the release builds
  too. The binaries no longer need a pcre installed at all.

## [0.2.3] - 2026-10-08

Packaging only. The source tree is identical to 0.2.2, so there is no
behaviour change and the fleet output verified against 0.2.2 still holds.

### Fixed

- Release assets are named for the platform they were built for. All four
  matrix jobs uploaded their binary as plain `acc` (`acc.exe` on Windows), and
  a GitHub release is a flat namespace, so the three Unix builds collided in
  it: the release action keeps the first and appends a content hash to the
  rest. v0.2.2 therefore shipped `acc`,
  `acc-48d984d64309c7b2ae31626e3c4f8659` and
  `acc-6d9145401579a37159f6c0f5ecae6de1`, and nothing short of running one
  revealed which platform it was for. Each job now renames its binary to the
  matrix artifact name before upload, so a release carries `acc-linux`,
  `acc-osx-arm64`, `acc-osx-x86` and `acc-windows.exe`. That is what lets a
  consumer pin a download URL rather than compile acc itself — the
  `build-accelerate` Docker image drops its Nim toolchain stage because of it.

## [0.2.2] - 2026-10-08

### Added

- A page's own URL in the template context as `page.path`, in both the Mustache and Liquid engines. Derived from the page's routed output path — `.html` stripped, a trailing `index` collapsed, leading slash, no trailing slash — so `index.html` is `/`, `om-oss/film.html` is `/om-oss/film`, and a dynamic template follows the slug it was routed by rather than its own filename. This lets a shared `head` partial default the canonical URL to `{{general.url}}{{page.path}}` instead of every page hand-writing a `slug:` field, where a forgotten override silently claimed the site root. The `$url` block stays overridable, for pages served at a path `acc` cannot see (an internal nginx rewrite).
- `page`, alongside `item` and `items`, is now a reserved top-level context key: the render pass binds it per page. The content loader warns when a content file would bind one of them, instead of the file being silently shadowed as it was before.
- Arena-backed build context: the context tree lives in `arena_context_store` instead of a `JsonNode` tree, with per-file origins and an always-on access log. Every context read is attributed to the consumer that made it.
- Incremental rebuilds: a change reaches only the pages that read the data it touched. Reloading a content file merges node by node, so editing one post in a shared file re-renders that post's page and nothing else.
- Change-set strategies chosen by the caller: `acc build --using=git --since=REF` (diff plus untracked files, renames as remove+change), `--using=mtime` against the cached build stamp, and the default full walk. The dev server feeds watcher events through the same classifier.
- Persisted build context, on by default (`--no-cache` opts out): the tree, origins, access log and consumer labels are saved to the work directory, so a cold process has the previous build's dependency knowledge.
- Route-set diffing: pages that appeared since the last build are rendered, and pages that ceased to exist have their outputs unlinked.
- Build manifest (`manifest.json` in the work directory) listing rendered and removed outputs — the delta a deploy needs to transfer and delete.
- Liquid templates read the arena lazily by node, so `{% assign s = site %}` followed by `s.name` records the same single dependency `site.name` would.
- Performance benchmark suite in `arena_context_store` (`nimble bench`).
- Template engine plugin system: engines register by name and file extensions via `registerEngine()`, replacing hardcoded dispatch.
- Liquid template engine integration via the `liquid_lib` library (lexer -> compiler -> bytecode VM with JsonNode bridge).
- `--show-me` / `-m` CLI flag to dump internal state as JSON and exit. Supports `config` and `files` aspects.
- Comprehensive test suites: file routing (55 tests), config loading (19 tests), CLI/config precedence (19 tests).
- JSON serialization for Config/Directories/Step/Workflow types.
- CLAUDE.md with build commands, test commands, and architecture documentation.

### Changed

- Replaced Plugin system with Step/Workflow architecture for more flexible build pipelines.
- Replaced external libfswatch dependency with native file watcher implementation (FSEvent on macOS, ReadDirectoryChanges on Windows, inotify on Linux).
- Replaced old logger with multi-format structured logger.
- Unified config to single workflow type with optional `if`/`steps`/`workflows` fields.
- Added Duktape JavaScript runner integration for script execution.
- Added CLI parser with `init`, `build`, `dev`, `run <workflow>`, and `clean` commands.
- Dependencies are now vendored in `deps/` directory.
- Mustache renderer extracted from internal function into a plugin wrapper.
- Workflow step module dispatch now checks plugin registry before built-in modules.

- Dev server rewritten around a single async thread and a client list: every open tab reloads, not just the most recent one. Change events batch into one rebuild, a save during a build is no longer dropped, and a broken template no longer stops the server from starting.
- A page that fails to render is logged and skipped so the rest of the site still builds; the step then fails with a summary naming the failed pages, unless it declares `on_failure: continue`.
- Assets are cloned rather than copied where the filesystem supports it (APFS), and unchanged assets are skipped entirely.

### Fixed

- Ported dynamic template item population fix from v0.1.1 for object-based collections.
- Fixed file router test cases to use correct relative paths (matching production file_list behavior).
- Percent-encoded request paths are decoded by the dev server, so pages with non-ASCII names are served instead of 404ing (ported from the legacy line).
- The development server no longer serves pages in quirks mode. The live reload script is injected after `<!DOCTYPE html>` instead of before it, so layout in `acc dev` matches what `acc build` produces (ported from the legacy line).
- Only a rendering step's pages are recorded as routes. The router names
  every file it is handed `<name>.html`, whichever step's glob pulled it in,
  and the whole render state was recorded — so a `@copy`-only workflow, which
  is what `convertLegacyConfig` produces for every pre-0.2 site, filled the
  route table and the persisted cache with pairs like
  `(assets/images/a.jpg, assets/images/a.html)` that nothing ever writes.
- Deleting an asset removes it from the output. `@copy` only ever walked the
  source, there was no route-set diff as there is for pages, and a build does
  not clean the destination first — so a removed image, font or script stayed
  on disk, stayed in the serving image (which is built from the whole output
  directory), and was absent from `removed_outputs`. The step now diffs the
  assets it would copy against the previous build's and unlinks what is gone.
- `acc init` creates the directories its generated config declares. It read
  them from `state.config.directories`, but init runs before any config is
  loaded, so every field was empty and all six guards skipped: the scaffold
  wrote `acc.yaml` naming seven directories and created none of them. The
  defaults now sit beside the template they have to agree with, and a fresh
  `acc init` followed by `acc build` renders.
- The dev server no longer serves files outside the directories it is given.
  The decoded request path was joined straight onto the destination and source
  roots, so `GET /../../../../etc/passwd` read whatever the process could —
  and the server listens on every interface, not just loopback, so anyone who
  could reach port 1331 could do it. Each candidate path is now made absolute,
  normalized, has its symlinks resolved where it exists, and is checked to be
  inside the root it was built from — which handles `..`, an absolute request
  path, and a symlink pointing out of the tree. A symlink *within* the tree
  still works. Verified with canary files for both the dot-segment and the
  symlink route: served before, 404 after, with normal pages unaffected.
- The Windows file watcher observes every configured path, one thread per
  watch, instead of only the first. `acc dev` registers a source watch and a
  content watch, so content edits were never seen on Windows. Untested on
  Windows like the rest of that backend — it cross-checks clean, nothing more.
- A renamed-away file is treated as removed rather than changed, so the output
  its template produced is unlinked. Watchers report a rename as two events,
  the old path and the new one, and both were classified as changes.
- Each log flush replaces the file instead of appending to it. The whole log
  is rendered every time, so a target flushed twice held two documents back to
  back and parsed as neither.
- A malformed `parallel` or `max_concurrent` reports a config-shape error
  instead of crashing. Both read `.content` off the YAML node, which on a
  mapping or list is a `FieldDefect` — not a `CatchableError`, so it escaped
  the CLI's handler as a stack trace.
- The Windows file watcher compiles. `include fswatch/file-change-notification`
  is not a legal Nim include — the dashes made it `Cannot use '-' in 'include'`
  — and behind that the backend had ten type errors: every Win32 constant was
  declared `'u32` while winlean's `DWORD` is `int32`, and a local `createFileW`
  binding shadowed winlean's with an incompatible string type. The module is
  spliced in only on Windows, so nothing else ever parsed it.
- `.json` content is parsed with `std/json` instead of being routed through
  NimYAML, which is about twice as fast on the content we host. Trees agree:
  verified over every `.json` file in the hosted sites (519 files, 5.6 MB)
  with no difference, and over the cases the two parsers could disagree on.
  An empty or whitespace-only file still loads as an empty array, as the YAML
  path gave it, rather than becoming the parse error `std/json` would raise.
- The build manifest lists copied assets, not only rendered pages. `@copy`
  wrote files without recording them in `rendered_outputs`, which is what
  `manifest.json` is built from, so every image, font, stylesheet and script
  was missing from it — on a small site, 4 entries for 31 output files. The
  manifest stays a delta: an asset skipped because it was already up to date
  is still omitted, since a deploy does not need to transfer it. Nothing
  consumes the manifest yet, so no deployment was affected.
- A scoped selector over a grouped collection expands a group of one. `{products[cat]}/{.[slug]}.mustache` only produced pages for categories holding two or more products, because the enclosing scope was treated as a collection only when it held more than one element; a single-element group was dug into for its fields instead. Routing therefore depended on how many rows happened to share a grouping value, so adding a second product to a category made its sibling's page appear.

### Reconciled with the legacy development line

The `development` branch published before this release forked at `3d6b1b3`
(June 2023) and evolved the pre-restructure architecture independently. It is
preserved as the `legacy/development-2026-01` tag. Every commit on it was
audited against this line; the outcome:

- The 0.1.1 release engineering, CI matrix, Windows build fixes, CHANGELOG and
  install/release documentation are all present here.
- `tasks/release.nims` is carried across unchanged. It is not wired up on
  either line: `acc.nimble` does not include it yet, and it expects a
  `## [Unreleased]` heading and `[Unreleased]: ` link definition in this file,
  plus a `main` release branch.
- Building fswatch from source on Linux is obsolete: the file watcher is now a
  native implementation with no external dependency.
- Two routing fixes from that line are obsolete under the current router
  contract, which is that **dynamic segments choose what in the context a page
  binds to, while static path segments only shape the output path**. A page
  produced by an all-literal template therefore binds the enclosing scope, and a
  page produced from an array attribute exposes the matched value as `key`,
  reserving `item` for the element itself so its type does not change as data
  grows. Templates written against the older behaviour address their data
  explicitly instead (`{{ item.training.content_html }}`).

## [0.1.1] - 2026-01-12

### Fixed

- Static templates now correctly populate `item` from matching context key. For example, `about.mustache` will have `item` set to the value of `about` in the context, allowing `{{item.name}}` to work as expected. This restores behavior that was broken in 0.1.0.
- Dynamic templates with object-based collections now correctly populate `item`. For example, `products/{products}.mustache` with context `{ "products": { "widget": { "name": "Widget" } } }` will have `item` set to the product object.

[Unreleased]: https://github.com/accelerate-ssg/acc/compare/v0.5.0...HEAD
[0.5.0]: https://github.com/accelerate-ssg/acc/compare/v0.4.0...v0.5.0
[0.4.0]: https://github.com/accelerate-ssg/acc/compare/v0.3.0...v0.4.0
[0.3.0]: https://github.com/accelerate-ssg/acc/compare/v0.2.6...v0.3.0
[0.2.6]: https://github.com/accelerate-ssg/acc/compare/v0.2.5...v0.2.6
[0.2.5]: https://github.com/accelerate-ssg/acc/compare/v0.2.4...v0.2.5
[0.2.4]: https://github.com/accelerate-ssg/acc/compare/v0.2.3...v0.2.4
[0.2.3]: https://github.com/accelerate-ssg/acc/compare/v0.2.2...v0.2.3
[0.2.2]: https://github.com/accelerate-ssg/acc/compare/v0.1.1...v0.2.2
[0.1.1]: https://github.com/accelerate-ssg/acc/releases/tag/v0.1.1
