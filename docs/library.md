# Acc as a library

> **This is a design.** The module `accelerate` does not exist yet. What
> already holds is marked *in place*: a site's state is its own, importing
> acc's modules does nothing, and a program can take the log. The rest is
> written down here to be built, and may still change.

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
or prints. Finding out what changed, the terminal, `--show-me`, exit codes and
the dev server belong to the command.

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
Do not build in a callback from a C library: its
threads often have 512 kB or less.

## Compiling a host

```nim
requires "https://github.com/accelerate-ssg/acc.git"
```

The package gives both the `acc` command and the module `accelerate`. Compile
the host with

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
