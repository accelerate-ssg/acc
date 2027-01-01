# Acc as libraries

Acc is a library and a command, and is to become two libraries and a command:

```
accelerate   builds sites           imports std, the template, YAML, JavaScript and markdown packages
devserver    serves built folders   imports std, ws and glob
acc          the command            imports accelerate and devserver, and docopt
```

> `accelerate` exists and is what `acc` builds with. **`devserver` is a
> design.** Its part below may still change, and until it exists the
> development server is part of the command.

The two libraries do not import each other, and share no types. `acc dev` is
what connects them: a reported change is built by `accelerate`, and the command
then tells `devserver` to reload. A build server uses `accelerate` alone. A
service that shows built sites, such as one where people edit their pages, uses
`devserver` alone, and no build ever runs in it.

# Building: `accelerate`

The `acc` command builds one site and ends. A program that stays up, such as a
build server, can instead have acc inside it and build many sites, without
starting a process for each build and without losing between builds what a
selective build needs to know.

## The API

```nim
import accelerate

let site = open_site("/srv/sites/example", SiteOptions(
  destination: "/srv/output/example/main",
  work: "/srv/work/example/main",
  on_log: proc (entry: LogEntry) = queue.add(entry.message)))

var built = site.build()                      # everything
built = site.build(changed = ["content/posts/hello.yaml"],
                   removed = ["src/about.liquid"])

for path in built.written: echo "upload ", path     # posts/hello.html
for path in built.removed: echo "delete ", path     # about.html
for failure in built.failures: echo failure.step, ": ", failure.message

site.close()
```

| Name | What it does |
|---|---|
| `open_site(root, options)` | Reads the config. Raises `SiteError` when it is missing or wrong. |
| `site.build()` | Builds every page. |
| `site.build(changed, removed)` | Builds what the named files affect, as `acc build --using=git` does with the files git names. |
| `site.close()` | Drops the site. It cannot be used after that. |

These are for programs that do more of what the command does:

| Name | What it does |
|---|---|
| `read_config(root, file, overrides)`, `open_site(config, options)` | The two halves of `open_site(root, options)`, for a host that looks at the config or makes its own. `read_config` raises `SiteError` for a file without `manifest_version: v1`; a `Config` the host makes itself is taken as it is. |
| `site.run_workflow(name)` | Runs one workflow, as `acc run` does. It renders no pages. |
| `site.previous_build`, `site.cache_problem` | When the build in the cache was made, if it can be continued from, and if there is one that cannot, why. |
| `site.config`, `site.directories`, `site.context` | The config, its directories as absolute paths, and a copy of the site's state as JSON. |
| `site.loaded_content`, `site.is_own_file(path)` | The content files the site holds, and whether a path is the [build id](builds.md#one-cache-one-output-directory), for a host that finds changes itself. |
| `site.content_overlaps(parse_unseen = false)` | The values that more than one content file set, the files and which one's value is used, as far as the context records it; with `parse_unseen`, also by parsing again the files a selective build loaded ([Two files, one value](content.md#two-files-one-value)). `acc dev` asks after each build; a build never does, so it costs nothing unless asked. |

### Options

What is left out comes from `acc.yaml`, or is as the table says.

| Field | Default | |
|---|---|---|
| `config` | `acc.yaml` | The config file |
| `source`, `destination`, `work`, `build` | | Replace the directories in the config |
| `output` | `OutputRename` | [How output files are written](builds.md#how-output-is-written) |
| `use_cache` | `true` | Load and save the [cache](builds.md#build-cache) |
| `trust_output` | `false` | Let a change list narrow the build although there is no earlier one, see below |
| `env` | none | Variables for conditions and commands |
| `working_directory` | the root | Where commands and scripts run |
| `on_log`, `log_level` | silent, `lvlInfo` | Where the log goes |
| `owns_process` | `false` | The site is all the process is there for: commands use its input and output, and a workflow's variables are set in it. For programs like `acc`. |

### The result

`build` returns a `BuildResult`, and does not raise for anything that is wrong
with the site.

| Field | |
|---|---|
| `written`, `removed` | The output files this build wrote and deleted, as in [`manifest.json`](builds.md#the-build-manifest): relative to the destination, and only these |
| `failures` | What went wrong, empty when the build succeeded. Each has the `step`, the `message`, and the `page` if it was one page that failed. A step with `on_failure: continue` is not among them. |
| `message` | The same in one line. `built.failed` says whether there is one. |
| `full`, `full_reason` | Whether everything was built, and if that was not asked for, why |

The library never ends the process, parses arguments, installs signal handlers
or prints. Finding out what changed, the terminal, `--show-me` and exit codes
belong to the command.

## When a change list is enough

`site.build(changed, removed)` builds little only when it knows what is in the
output directory. Otherwise it builds everything, and the result has `full` set
and the reason in `full_reason`. That happens when

- there is no earlier build to continue from: the site was never built, the last
  build did not finish, `use_cache` was off, or the output directory belongs to
  another build. A [build id](builds.md#one-cache-one-output-directory) in the
  work directory and next to the output directory tells. It is looked at before
  every build, so two processes may build the same site in turns: the one that
  finds the other's build continues from its cache.
- a file changed whose effect is not tracked: a partial, a script, `acc.yaml`

The cache is read at the first build, or when `previous_build` is asked for, and
saved after every build that succeeded.

A host without the cache that knows the output to be that of the site before the
changes can set `trust_output`. Changed templates then build their own pages
only, as with `acc build --using=git --no-cache`. A content change still builds
everything, since nothing says which pages read it.

`acc.yaml` is read when the site is opened. After a change to it, close the site
and open it again.

A plain `site.build()` is what `acc build` is. It does not notice a content file
that was deleted since the previous build: name it in `removed`, or build
without the cache.

## After a failed build

The site is still open and can be built again, and so can every other site.
Pages that did render are written and listed.

What a failed build left undone is kept with the site and done by the next one,
so a host that only passes what is new does not have to remember it. The pages
that still have to be rendered are kept, not only the changed files, so the next
build is as small as it can be. `site.build([])` tries again with no new change.
After a full build that failed, the next one is full.

Nothing of this is saved. A site that is closed after a failed build, or whose
process ended in the middle of one, is built in full the next time. That build
does not know which files the earlier ones left in the output directory, so
outputs of pages that are gone stay there. Empty the directory first if that
matters.

## What is per site, and what the process shares

Each site has its own config, context, dependency records, environment and
results. These are shared by every site in the process:

- the template engines and the Liquid filters, which are registered once, before
  the first site is opened, and only read after that
- the log handler and level, which a site puts in place for as long as a call to
  it takes

**Paths.** The root is made absolute when the site is opened. The directories in
`SiteOptions` and in `acc.yaml`, and the paths in a change list, are relative to
the root unless they are absolute. Nothing is relative to the host's own working
directory. Two open sites must not share a destination or a work directory.

**Environment variables.** A workflow's [`env`](configuration.md#environment-variables)
is kept with its site. The site's conditions see it, as do the commands it
starts, those in a script included, and no other site does. Every build starts
without the variables of the one before it. The environment of
the process is read but never changed, because a C library in another thread may
be reading it. One effect is that a variable acc itself would react
to, like `TZ` for dates in a template, has to be set by the host. The `acc`
command sets the variables in its own process too, with `owns_process`.

**Working directory.** It belongs to the process, so the library does not change
it. Commands and scripts run in `working_directory`, by default the site's root,
and the file tests in a condition start there. The `acc` command passes the
directory it was started from. Nim's `startProcess` is not given the directory,
since on some platforms it changes that of the whole process for a moment. The
shell that runs the command does a `cd` first instead, and on Windows, where
there is no shell, the system starts the program in it.

**Commands.** A `command` step and a script's `exec` are processes started by the
host. Their output goes to the log, one entry per line, and not to the host's
own output, and they have nothing to read. There is no timeout, so a command that
hangs holds the build.

### Logging

Acc is silent until it is given a handler. A handler
gets a `LogEntry` with the level, label, message and time, and for a debug entry
the place in the source. It also has the id of the thread that logged
(`thread`), the workflows it was logged in, outermost first (`workflow`), the
step (`step`, empty outside of one), and the values the call gave by name
(`values`, pairs of a key and a `JsonNode`, in the order of the call): a number
stays a number, a string a string, and so do bools and lists of strings. The
message has the same text as before. It is called at once on the thread that builds, so it
should do no more than put the entry in a queue. It must not raise, which the
compiler checks, and must not log through acc.

Some entries have no text (`has_text` is false): the terminal never shows them,
and only a handler gets them. Together with the others, they describe a build
from its start to its end. An entry that marks a point in the build has an
`event` value:

| `event` | Level | Text | Values |
|---|---|---|---|
| `build_start` | notice | none | `action` (`build` or `run`); for `build`, `requested` (`full` or `changes`), `changed`, `removed` (counts of changed and removed files); for `run`, `run_workflow` |
| `build_scope` | notice | "Building everything: ...", "No changes detected, ..." or none | `scope`: `full`, `changes` or `nothing`; `reason` for `full`; for `changes`, `sources`, `content`, `removed_sources`, `removed_content` (counts) |
| `build_end` | notice | none | `status` (`ok` or `failed`), `full`, `pages` (written), `removed`, `duration_ms`; when it failed, `error` and `failures`, a list of `{step, page, error}` |
| `workflow_start` | notice | "Workflow: ..." | `name` (the workflow's, as the last element of `workflow`), `depth` |
| `workflow_end` | notice | none | `status` (`ok`, `skipped` or `failed`), `duration_ms`; `reason` when skipped (`condition not met`, `no page affected`) |
| `step_start` | notice | "Running module: ...", "Running command: ...", "Running script: ..." | `kind` (`module`, `command` or `script`) and the module, command or script under that name |
| `step_end` | notice | none | `status` (`ok`, `failed`, or `continued` for a failure that `on_failure: continue` let pass), `duration_ms`; `error` when it failed or continued |
| `step_result` | notice | "Post-processed ..." or none | `module`, and for `yaml` `files` and `changes_only`, `markdown` `values` (converted), `liquid` and `mustache` `pages` and `failed`, `copy` `files` and `removed`, `postprocess` `pages`, `changed` and `failed` |
| `pages_written`, `files_copied` | notice | none | `pages` or `files`, `failed`, `mode` (`overwrite` or `rename`), `duration_ms` |
| `cache_load` | notice, debug | "Continuing from the cached context ...", "Ignoring the cached context: ...", or none | `status` (`loaded`, `ignored`, `missing`, `off`); `reason` when ignored; `build_id` when loaded |
| `cache_save` | debug | "Saved the context cache in ..." | `file`, `build_id`, `duration_ms` |
| `build_id_changed` | notice | "The output directory is no longer as ..." | `build_id`, the one this site had |

The start and end entries balance, also when a step or workflow fails, and the
end has the same `workflow` and `step` as its start. The step's entries are
logged inside it, so `step` is its label there; `workflow_start` and
`workflow_end` are inside their workflow.

No value is named `time`, `level`, `thread`, `workflow`, `step`, `message`,
`label` or `origin`, and no call names two values the same: the compiler
refuses both, since `acc --log-format json` writes an entry's own fields under
those names and its values next to them, on one line
([builds.md](builds.md#the-log-as-json-lines)).

Other entries name their values with the same keys throughout:

| Key | What |
|---|---|
| `file` | A file as the message names it: a content file below the content directory, an asset below the source directory, or a path |
| `template` | A template, below the source directory |
| `page` | An output page, below the destination |
| `output` | An output file that is not a page, such as a removed asset |
| `outputs`, `templates` | Lists of pages, of templates (removed ones) |
| `changed_files`, `removed_files` | Lists of paths a watcher reported |
| `pages`, `files`, `removed`, `changed`, `failed`, `values` | Counts |
| `duration_ms` | Wall time, in milliseconds |
| `error` | The message of what went wrong |
| `reason` | Why something was skipped or done in full |
| `status` | How something ended |
| `module`, `command`, `script`, `engine`, `directory` | What the names say; `command` is always a shell command |
| `name`, `run_workflow` | A workflow: one the entry is about, or the one `acc run` was asked for |
| `line`, `stream` | A line of a command's output (`stream` is `combined`: stdout and stderr are read as one), or of a script's console (`source: console`) |
| `port`, `path`, `tab`, `status_code` | For `acc dev` |

## Threads

**Building from one thread while the host has others is safe**, whatever those
do, as long as they leave acc alone. Use one thread for acc: open, build and
close every site on it, one at a time, and let the other threads send it work
through a channel.

**Two sites must not be built at the same time in two threads.** The markdown
package keeps one shared object that every parser returns and counts references
to, and those counts are not atomic. ThreadSanitizer reports races on it within
a few builds, and that run ended in a segmentation fault. A release build came
through 600 rounds without visible harm, which is luck and not a guarantee.
Without an `@markdown` step the same test, with `@yaml`, `@liquid`, `@mustache`,
`@postprocess`, scripts and commands, gives no reports. That is not a supported
way to run it either: the log handler is shared too.

**A running build holds its pages in memory.** They are
[written when the workflows are done](builds.md#when-pages-are-written), so a full
build needs room for all of them, and a selective one for those it renders.
Nothing of them is kept between builds.

**A site stays on the thread that opened it.** This follows from how the memory
management works and has not been provoked in a test. Nim's ORC keeps its list of
possible cycles per thread, so an object that is handed over can be collected by
the thread that gave it away. A lock around the builds does not help against
that, for a site or for the markdown package's object.

To build in parallel, run one process per worker.

**Mind the stack of the thread.** The JavaScript engine lets a script use 1 MB
before it calls it endless recursion. On macOS that ends as an error on a thread
from Nim's `createThread`, which has 2 MB. Other platforms have not been tried,
and on Windows `acc` gives its main thread 8 MB because 2 was too little.
Do not build in a callback from a C library: its threads often have 512 kB or
less.

# Serving: `devserver`

It serves folders of built files and tells the open tabs to reload when the host
says so. It can also watch folders. It knows nothing of builds, `acc.yaml` or the
build context.

```nim
import std/[asyncdispatch, asynchttpserver]
import devserver

let server = new_server()
let site = server.add_site("/srv/builds/example/main")

server.on_request = proc (request: Request): Future[Action] {.async.} =
  if request.url.path == "/health":
    return answer(Http200, "ok")                       # a route of the host's
  if not await may_see(request.headers, site):
    return answer(Http403, "")                         # access control
  return serve(site)

server.listen(Port(8080))      # 127.0.0.1 unless told otherwise
async_check server.run()
# ... when the host hears that a new build is in place:
site.folder = "/srv/builds/example/main-2"
site.reload()
# ... and at the end:
server.stop()
```

| Name | What it does |
|---|---|
| `new_server(on_log)` | A server with no sites. Without `on_log` it is silent. |
| `server.add_site(folder, options)` | A folder to serve, with its own tabs. `server.remove_site(site)` closes them. |
| `server.on_request` | Runs before anything else for every request, the one that opens a tab's websocket included. Answers `serve(site)` or a response. Without it, a server with one site serves that. |
| `server.listen(port, address)` | Binds, or raises `PortInUse` or another `OSError`. It never tries another port. |
| `server.run()` | A future that completes after `stop`. |
| `server.stop()` | Stops listening and closes every tab's connection. |
| `site.folder` | Can be changed while serving, so that a new build is shown all at once. |
| `site.reload()` | Reloads the tabs of that site and no others. |
| `site.respond(path)` | The answer to a request as plain values, see below. |

Nothing calls `quit`. `listen` and `run` are apart because `acc dev` binds before
its first build.

## Several sites and users

Each site holds its own list of tabs, which is a module variable today. The host
decides in `on_request` which site a request is for, normally by host name
(`main.example.preview.test`). A path prefix does not work: built pages link to
`/assets/site.css`, which would miss it. The websocket is opened on the same host
name as the page, so it reaches the same site and passes the same access check.
Users are the host's business. To the server they are tabs.

## Without its HTTP server

`site.respond(path)` takes no request object and does no I/O on a socket. It
answers a status, headers and either a body or the path of a file to send. The
`asynchttpserver` part is a layer over it, so a host with another HTTP server can
call it directly. Such a host keeps its own list of connections and reloads them
itself. There is no further abstraction for it.

## Settings

The defaults are for a service on a network. `acc dev` sets what it needs to
behave as it does today.

| Setting | Default | `acc dev` |
|---|---|---|
| Address | `127.0.0.1` | every interface, as today |
| `fallback_folders`, tried after the site's folder | none | `src` |
| `list_files`, on the page for a missing file | off, a plain 404 | on |
| `reload_script`, added to HTML pages | on | on |
| `reload_path`, where the script connects | `/ws` | `/ws` |

The list of files also shows the absolute path of the folder, so it has to be off
outside a developer's machine. `/about:context` is not a setting: it needs the
build context, so it is a route that `acc dev` adds in `on_request`.

A path that leads out of a folder is refused, also through `..` or a symlink, as
today. Two things change in the reload script. It connects with `wss:` from a page
served over `https:`, which browsers require. It also waits longer between
attempts, where today it asks twice a second for as long as the page does not
answer 200, which a tab without access never gets.

A built page can contain any JavaScript its author wrote. Serve previews from
another origin than the host's own pages, and do not let the host's session cookie
reach it.

## Watching folders

```nim
import devserver/watcher

let watch = watch_folders(@[src, content], proc (changed, removed: seq[string]) =
  echo changed.len, " changed, ", removed.len, " removed")
watch.stop()
```

A module of its own, so a host that does not watch does not get its code. Events
that come close together are reported as one batch, and a rename as one removed and
one changed path, as `acc dev` does now. The paths are absolute. The platform
watchers wait on a thread with no way to stop it, so `stop` needs each of them to
learn to wake up and end. They also print a few errors, which go to the log
instead.

## Async and threads

The server is async and runs on the dispatcher of the thread that made it. Every
call on it, `reload` included, belongs on that thread, and the callbacks run there
too. A host with threads keeps the server on one of them. To reload from another,
for example from a messaging client's callback, send the site's name through a
`Channel` and trigger an `AsyncEvent`, which may be done from any thread.

The host must not block that thread. `acc dev` does, since it builds on it, and so
answers no request during a build. That is how it works today, and for one
developer it also means no page is seen half built.

## What the command keeps

`acc dev` is the only place where both libraries meet:

1. `open_site`, then `listen` on the first free port from 1331 to 1340, or only on
   `--port`. The messages and exit codes for a taken port are here.
2. Build, then `run` the server and watch `src` and `content`.
3. On a change, `site.build(changed, removed)`, save the cache, then `reload`. If
   the build failed, log it and do not reload.

Whether a build succeeded is never a question for `devserver`. The command has
the `BuildResult`, and another host learns it from whatever runs its builds.

# What both use today

| | Used for | Instead |
|---|---|---|
| `logger.nim` | debug, info, warnings and errors | `devserver` has an `on_log` callback with a level, a message and a context. The command passes the entries to the logger. |
| `portable_path.nim` | one call, `portable`, which turns `\` into `/` on Windows | That one line, written in `devserver`. |
| `Site` | folders, build, context, and telling the build id from a change | Arguments, and the rest is in the command. |

So nothing has to be shared. The level is the one thing both define, as an enum
of their own.

# Keeping them apart

`test/imports.sh` takes a file that only imports `accelerate` and has the compiler
list every module it pulls in (`nim genDepend`). It fails if it finds
`asynchttpserver`, `asyncdispatch`, `asyncnet`, `ws`, `docopt`, or any module of
the command, such as the file watcher. It also looks at `acc` itself and fails if
it does *not* find them there, so that a renamed module cannot make the check
pass by finding nothing.

With `devserver` it gets a second half, for a file that only imports `devserver`
and `devserver/watcher`. That one must not find `pitchfork`, the arena store,
`yaml`, `quickjs`, `markdown`, `docopt`, or anything from `accelerate`. The
packages and the watcher it is to be made from pull in none of these.

# Compiling a host

```nim
requires "https://github.com/accelerate-ssg/acc.git"
```

The package gives the `acc` command and the library. Nimble fetches what both
need, but only what a host imports is compiled into it. It takes Nim 2.4.4 and
the nimble that comes with it. Compile a host with

```
--threads:on --mm:orc -d:"features.markdown.regex"
```

The define cannot be set by the package. Without it markdown is matched with
PCRE, which the host then has to have installed. Build with `-d:release` in
production: a debug build aborts the process if the JavaScript engine is closed
with a value still held. With `--panics:on` a bug in acc ends the process instead
of failing the build.

Import `accelerate` and nothing below it. The modules in `accelerate/` are its
own and may change at any time. They do not get in the way of a host's modules
with the same names, such as `config` or `logger`.
