# Acc as libraries

> **This is a design.** Neither `accelerate` nor `devserver` exists as a module
> yet. What already holds is marked *in place*: a site's state is its own,
> importing acc's modules does nothing, and a program can take the log. The rest
> is written down here to be built, and may still change.

Acc becomes two libraries and a command:

```
accelerate   builds sites           imports std, the template, YAML, JavaScript and markdown packages
devserver    serves built folders   imports std, ws and glob
acc          the command            imports accelerate and devserver, and docopt
```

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
| `open_site(root, options)` | Reads the config and the cached context. Raises `SiteError` when the config is missing or wrong. |
| `site.build()` | Builds every page. |
| `site.build(changed, removed)` | Builds what the named files affect, as `acc build --using=git` does with the files git names. |
| `site.close()` | Drops the site. The next `open_site` continues from the cache. |

`SiteOptions` has `config`, `source`, `destination`, `work`, the output mode,
`use_cache`, `env`, `working_directory`, `on_log` and `log_level`. What is left
out comes from `acc.yaml`.

`build` returns a `BuildResult` with `written`, `removed` and `failures`, and
does not raise for anything that is wrong with the site. Each failure has the
step, the message, and the page if it was one page that failed. The lists are
what `manifest.json` has: paths relative to the destination, and only what this
build wrote or removed.

The library never ends the process, parses arguments, installs signal handlers
or prints. Finding out what changed, the terminal, `--show-me` and exit codes
belong to the command.

## After a failed build

The site is still open and can be built again, and so can every other site (*in
place*). Pages that did render are written and listed. The changes of a failed
build are kept and added to the next one, so a host that only passes what is new
does not have to remember them. After a full build that failed, the next one is
full.

## What is per site, and what the process shares

Each site has its own config, context, dependency records, environment and
results (*in place*, except for `@copy`). These are shared by every site in the
process:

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
be reading it (*in place*). One effect is that a variable acc itself would react
to, like `TZ` for dates in a template, has to be set by the host. The `acc`
command still sets the variables in its own process, as it always has.

**Working directory.** It belongs to the process, so the library does not change
it. Commands and scripts run in `working_directory`, by default the site's root.
The `acc` command passes the directory it was started from, which is what it
does today. Nim's `startProcess` cannot be given the directory, since on some
platforms it changes that of the whole process for a moment. The command is
started through the shell with a `cd` in front instead, and `readFile` and
`writeFile` in a script resolve their paths themselves.

**Commands.** A `command` step and a script's `exec` are processes started by the
host. Their output goes to the log, one entry per line, and not to the host's
own output. There is no timeout, so a command that hangs holds the build.

**Logging.** Acc is silent until it is given a handler (*in place*). A handler
gets a `LogEntry` with the level, label, message and time, and for a debug entry
the place in the source. It is called at once on the thread that builds, so it
should do no more than put the entry in a queue. It must not raise, which the
compiler checks, and must not log through acc.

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
| `ChangeSet` | passing on what the watcher saw | Two lists of paths. |
| `State`, `Config` | folders, port, build, context | Arguments, and the rest is in the command. |

So nothing has to be shared. The level is the one thing both define, as an enum
of their own.

# Keeping them apart

One script, `test/imports.sh`, compiles a file that only imports `accelerate` and
one that only imports `devserver` and `devserver/watcher`. It has the compiler list
every module they pull in (`nim genDepend`), and fails if it finds

- for `accelerate`: `asynchttpserver`, `asyncdispatch`, `asyncnet`, `ws`, the
  watcher, `docopt`, or anything from `devserver`
- for `devserver`: `pitchfork`, the arena store, `yaml`, `quickjs`, `markdown`,
  `docopt`, or anything from `accelerate`

It also looks at `acc` itself and fails if it does *not* find them there, so that
a renamed module cannot make the check pass by finding nothing.

Tried on today's modules, the build already pulls in no HTTP, websocket or watcher
code, only `docopt` through `config.nim`. The packages and the watcher that
`devserver` is to be made from pull in none of the build's.

# Compiling a host

```nim
requires "https://github.com/accelerate-ssg/acc.git"
```

The package gives the `acc` command and both libraries. Nimble fetches what all
of it needs, but only what a host imports is compiled into it. Compile a host that
uses `accelerate` with

```
--threads:on --mm:orc -d:"features.markdown.regex"
```

The define cannot be set by the package. Without it markdown is matched with
PCRE, which the host then has to have installed. Build with `-d:release` in
production: a debug build aborts the process if the JavaScript engine is closed
with a value still held. With `--panics:on` a bug in acc ends the process instead
of failing the build.

Acc's own modules have names like `config`, `logger` and `state`. Nim looks
them up in one list of directories for the whole program. A host with a module
of the same name gets acc's, or acc gets the host's, depending on which path
comes first. So they are moved into a directory of their own, and imported by
relative path, before the library is released.
