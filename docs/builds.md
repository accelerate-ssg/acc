# Builds

```sh
acc build [ROOT_DIR]    # run the build workflow once
acc dev [ROOT_DIR]      # build, then watch and serve
acc run <workflow>      # run a single named workflow
acc clean               # remove generated output
acc init [ROOT_DIR]     # write a starting acc.yaml and its directories
```

`acc build` and `acc dev` run the workflow named `build`; see
[configuration](configuration.md#workflows).

## The development server

`acc dev` builds the site, serves it, and rebuilds when a file changes:

```sh
acc dev
acc dev --port 8080
```

Without `--port` it serves on the first free port from 1331 up to 1340, so
several sites can run at once, and logs which one it took. With `--port` it
uses that port or stops.

A request is answered from `destination`. `/about` serves `about.html`,
`/blog` serves `blog/index.html`, and a path with nothing in `destination`
falls back to the same path under `src`. HTML pages get a small script that
reloads the browser tab after each rebuild.

It watches `src` and `content`. Saving several files at once gives one
rebuild. A change to `acc.yaml` is not picked up; restart `acc dev` for that.

If a build fails, the server keeps serving what was last built and tries
again on the next change. That build also does what the failed one left
undone. After a first build that failed, everything is built each time until
one succeeds.

### Forwarding to another server

A site whose pages call a service on their own origin, such as `/api/`,
which its web server passes on to that service in production, can have
`acc dev` do the same. `dev_server.forward` in `acc.yaml` lists the paths
and where they go:

```yaml
dev_server:
  forward:
    - path: "/api/"
      to: "http://127.0.0.1:3000"
      headers:
        Service-Key: { env: SERVICE_KEY }
        Api-Version: "2"
```

A request whose path is `path` or under it is sent to `to` instead of being
answered from `destination`: `/api/orders?page=2` goes to
`http://127.0.0.1:3000/api/orders?page=2`. `to` is an `http://` server,
with no path of its own. A path matches whole segments, so `/api/` does not
catch `/apiary`, and the first entry that matches is used.

The request keeps its method, body and headers, `Host` and `Origin`
included, so the service sees the address the browser used. Each header
under `headers` is added, and replaces one the browser sent under the same
name. `{ env: NAME }` takes its value from an environment variable when
`acc dev` starts, which keeps a key out of `acc.yaml`:

```sh
SERVICE_KEY=... acc dev
```

What the service answers goes back to the browser as it is, redirects
included, once all of it has arrived: a response that streams, such as
server-sent events, does not get through, and a service that never finishes
answering leaves the browser waiting. While a variable a header needs is
unset, or the service cannot be reached, the browser gets a 502 that says
which, and the terminal says it too.
`acc build` ignores the section.

`/about:context` returns the whole build context as JSON, which shows what
the content files loaded as and the paths templates and routing can use:

```sh
curl http://localhost:1331/about:context
```

## Selective builds

By default `acc build` walks the whole source tree and renders everything.
On a site with a lot of pages that is wasteful when only a handful of files
have changed, so the build can instead be told what changed and render only
the pages affected by it.

`--using` picks how to find the changes:

```sh
acc build --using=git --since=origin/main
```

That asks git for everything that differs between `origin/main` and the
working tree, including untracked files, and builds only what those changes
affect. It is the mode a CI or deploy server wants: the baseline is whatever
the site looked like when it was last published, so a branch that touches one
content file rebuilds one page.

`--since` takes any ref git understands and defaults to `HEAD`, which means
"uncommitted work only". The strategy requires the site to be inside a git
repository.

The other strategies are `--using=mtime`, which rebuilds files in `src` and
`content` modified since the previous build's timestamp, and `--using=full`
(the default), which rebuilds everything. `mtime` looks at nothing else, so a
change to `acc.yaml` goes unnoticed under it.

`--using=mtime` needs the cache: the timestamp it compares against is the
previous build's, which is stored there, so `--using=mtime --no-cache`
reports that there is no baseline yet and exits without building.

A timestamp scan only finds files that still exist, so `mtime` takes
removals from the cache instead: a content file the previous build loaded
that is gone now counts as removed, and so does a template whose pages the
previous build produced. The cache stores whole seconds, so a file saved in
the second before a build may be counted as changed once more on the next
one.

### What a change renders

This applies to `--using=git`, `--using=mtime` and the rebuilds of
`acc dev`. A plain `acc build` renders everything.

| Change | Renders |
|---|---|
| A template | Every page it produces |
| A content file | The pages that read the data that changed in it, or had a [`@postprocess`](modules.md#postprocess) script read it |
| A new entry in a collection | The new page, and the pages that read the collection, such as an index that lists it |
| An entry removed from a list | The pages that read the list; the entry's page is deleted from `destination` |
| A removed content file | The pages that read it; when it was an entry of a [directory collection](content.md#a-directory-as-a-collection), its page is deleted from `destination` |
| Content at a static page's own path, new, changed or removed | That page, which takes it as `item` ([routing](routing.md#a-static-templates-own-content)) |
| An entry added to or removed from the directory of an index page | The index page, which lists the directory's entries as `items` |
| A removed template | Nothing; its pages are deleted from `destination` |
| A Liquid partial, changed, new or removed | The pages that include it, also through another partial or by a name from a variable, and those that asked for it while it was missing |
| An asset that `@copy` copies | That asset alone; the others are not looked at |
| A Mustache partial, `acc.yaml`, or any other file in the site, where the strategy sees it | Everything |

A partial is a file in a step's `partial_directories`, or any other file in
`src` that a template step can include and that no `@copy` or template step
takes as its own: an `.html` or `.liquid` file for `@liquid`, a `.mustache`
file for `@mustache`.

Since `@copy` trusts the change list, an asset deleted from `destination` by
hand comes back with the next full build, not with a selective one.

A content change is narrowed to the values that actually changed, so
editing one post in a file of fifty re-renders that post's page and not the
other forty-nine:

```
[INFO]: Rendering 1 page(s) for this change
```

Both template engines record what each page reads, so this holds for Liquid
and Mustache alike.

A `script:` step runs in every build that has something to do. What it writes to
`context` is compared with what the build before had there, and the pages that
read a value that differs are rendered again. A script that writes the same feed
as the last time renders nothing, and one that writes the current time renders
the pages that show it. That is the way to show the time on a page:

```js
// .acc/scripts/time.js
context.year = new Date().getFullYear();
```

### What is loaded

A selective build continues from the context in the cache, and loads only the
content files that changed. These are loaded along with them:

- files that share a key with one that changed, such as `shop.yaml` and
  `shop/list.yaml`
- files with a top-level key that a `script:` step changed in the build before,
  so that the script finds them as they are on disk

All content is loaded when that is not enough to go by:

- after a build that failed
- when a `command:` step runs before `@yaml`, since it may have written content
- when a `script:` step runs before `@yaml` or `@markdown`, or comes after a
  step that renders or processes pages, or is in the same workflow as one
- when more than one step is an `@yaml` step

So put scripts in a workflow of their own between the content and the pages.

A plain `acc build` loads everything, and leaves nothing of earlier builds in
the cache.

## How output is written

acc writes the files in `destination` in one of two ways, which `--output`
picks:

| Mode | Does | Default for |
|---|---|---|
| `overwrite` | Writes the file in place | `acc dev` |
| `rename` | Writes a new file beside the old one, then renames it over | `acc build`, `acc run` |

```sh
acc build --output overwrite
```

With `rename`, an output file is never half written, and one that is
read-only or hardlinked elsewhere is replaced instead of written through. A
deploy can therefore hardlink the output into a release, and later builds
leave that release as it was. On Windows, replacing a read-only file also
clears the read-only flag of its other hardlinks.

The new file has the name of the target with `.tmp` added, and is deleted if
writing fails. Only a build that is killed can leave one behind. A file whose
target does not exist yet, as in a first build, is written in place, since
there is nothing to replace; it is deleted if writing fails.

Pages are written, and assets copied, on several threads.

The mode covers the pages and what `@copy` copies. A `command:` or `script:`
step writes its own files, in its own way.

### When pages are written

Rendered pages are kept in memory, where `@postprocess` changes them, and
written when the workflows are done. Each page is written once, and a build
needs memory for the pages it renders.

They are written earlier when something may look for them in `destination`:

- before a `command:` or `script:` step, which can then read and change them as
  files. A later `@postprocess` reads a page from there, and writes it again if
  it changes it
- before a workflow whose `if:` tests for a file or a directory
- before a template or `@yaml` step that reads from a directory inside
  `destination` or around it, such as a partial directory

So put commands that do not need the pages before the steps that render them.

Templates, partials, content files and scripts are read once per build, however
many steps use them. After a `command:` or `script:` step, those whose
modification time or size has changed are read again. A command that changes a
file and keeps both, as `cp -p` can, is not noticed until the next build.

When two steps produce the same path, the last one wins. A build that fails
still writes the pages that did render. A page that cannot be written fails the
build, also when the step after it has `on_failure: continue`, and the next
build renders it again.

## Build cache

Selective builds and `--using=mtime` build on the persisted build context,
which acc saves to `context.cache` in the work directory after every build
and loads on the next one. It holds the previous build's content, the record
of which page read which data, the pages it produced, and its timestamp.

```
[INFO]: Continuing from the cached context of the previous build.
```

Pass `--no-cache` to neither load nor save it. A build without the cache
has no previous build to compare with, so it deletes no stale pages or
assets. A plain `acc build --no-cache` renders everything. With
`--using=git` it renders everything only when content changed: a change
to templates alone renders just their pages, and the rest of the site is
not written.

### One cache, one output directory

The cache describes what is in `destination`, so a build with the wrong pair
of directories would skip pages that needed rendering. When a build has
saved its cache, it writes the same new random id to two files: `build-id` in
the work directory, and one next to the output directory, named after it.
For a `destination` of `public` that is `public.build-id`. It sits outside
the output directory so that it is never deployed.

acc uses the cache only while the two ids agree. If they differ, or one is
missing, it says why and builds everything, whatever `--using` asks for:

```
[INFO]: Ignoring the cached context: its build id differs from the output directory's, so it describes another build.
```

Both files are deleted when a build starts. The next build is therefore a
full one after a build that failed or was interrupted, after
`--no-cache`, and after `acc run`. The rebuilds of a running `acc dev`
continue from memory instead, also after one that failed. They look at the
ids too: when `acc build` has built the same directories meanwhile, `acc dev`
continues from that, and after `acc run` or `acc clean` it builds everything. Like any build without the cache, that full
build deletes no stale pages or assets.

`--using=git` also builds everything when there is no cache yet. With
`--no-cache` it does not check, and narrows as described above.

Sites with several output directories, such as one per branch, need a work
directory for each; set both with `--destination` and `--work`. The ids do
not depend on paths, so a new pair can start as a copy of another, as long as
the id file next to the output directory is copied with it under its new name.

Add the id file to `.gitignore`. `--using=git` does not count it as a
change to the site, but git would still list it:

```
public/
public.build-id
.acc/work/
```

### Building from nothing

Because the cache carries the previous build's content, a template that only
works when that content is already present can pass with the cache and fail
without it. Before trusting a change to routing or workflows, and to produce
a complete site from nothing, run a plain build with `--no-cache`:

```sh
acc build --no-cache
```

## The build manifest

After each build, `manifest.json` in the work directory lists what the build
wrote and what it removed, which is what a deploy needs to upload and
delete:

```json
{
  "rendered": ["index.html", "blog/hello-world.html", "assets/site.css"],
  "removed": ["blog/old-post.html"]
}
```

Assets that `@copy` skipped because they had not changed are not listed.

## Cleaning up

`acc clean` deletes the `work`, `build` and `destination` directories,
and the id file next to `destination`. The cache goes with them, so the next
build is a full one. They are deleted wherever they are, so
`acc clean --destination /srv/www/example` deletes `/srv/www/example` and
`/srv/www/example.build-id`.

## Inspecting the setup

`--show-me` prints internal state as JSON and exits without building:

```sh
acc build --show-me config   # the config as acc read it
acc build --show-me files    # source files each workflow's globs match
```

`files` lists every workflow with steps that `acc build` runs, in the order
it runs them, with the files under `src` that the workflow's globs match:

```json
{
  "load": ["assets/site.css"],
  "render": ["index.liquid", "blog/{posts[slug]}.liquid"]
}
```

The log is written to the same output, so add `--log silent` to get only
the JSON:

```sh
acc build --show-me files --log silent
```

`--log` sets how much is logged: `all`, `debug`, `info` (the default),
`warning`, `error`, `fatal` or `silent`.

## The log as JSON lines

`acc build` and `acc run` can write the log as one JSON object per line
instead of coloured text, for a build server that collects it:

```sh
acc build --log-format json
```

Text is the default, and `json` is refused with any other command and with
`--show-me`. `--log` sets the level for both formats. In JSON, stdout has the
lines and nothing else. What a `command:` step or a script's `exec` prints is
in the log, one `info` entry per line of output, with the text as `line` and
`stream: "combined"` (stdout and stderr are read as one), under the step it
ran in. The command then has nothing to read on stdin, and a workflow's `env:`
is its environment rather than acc's. Anything else that writes to stdout goes
to stderr instead, as do the messages of a failed build.

A short build gives lines like these (shortened):

```json
{"time":"2027-01-01T10:46:43.597Z","level":"notice","thread":2327,"workflow":[],"event":"start","action":"build","version":"0.5.0","root":"/srv/site","strategy":"full","pid":21730}
{"time":"2027-01-01T10:46:43.599Z","level":"notice","thread":2327,"workflow":[],"event":"build_start","action":"build","requested":"full","changed":0,"removed":0}
{"time":"2027-01-01T10:46:43.601Z","level":"notice","thread":2327,"workflow":["build"],"message":"Workflow: build","name":"build","event":"workflow_start","depth":0}
{"time":"2027-01-01T10:46:43.601Z","level":"notice","thread":2327,"workflow":["build","load"],"message":"Workflow: load","name":"load","event":"workflow_start","depth":1}
{"time":"2027-01-01T10:46:43.603Z","level":"notice","thread":2327,"workflow":["build","load"],"step":"@yaml","message":"Running module: yaml","module":"yaml","event":"step_start","kind":"module"}
{"time":"2027-01-01T10:46:43.606Z","level":"notice","thread":2327,"workflow":["build","load"],"step":"@yaml","message":"Parsing: posts.json","file":"posts.json"}
{"time":"2027-01-01T10:46:43.606Z","level":"notice","thread":2327,"workflow":["build","load"],"step":"@yaml","event":"step_end","status":"ok","duration_ms":3}
{"time":"2027-01-01T10:46:43.617Z","level":"notice","thread":2327,"workflow":[],"event":"build_end","status":"ok","full":true,"pages":6,"removed":0,"duration_ms":18}
{"time":"2027-01-01T10:46:43.617Z","level":"notice","thread":2327,"workflow":[],"event":"end","status":"ok","exit_code":0,"duration_ms":20}
```

Every line has these keys first, in this order:

| Key | What |
|---|---|
| `time` | When, in UTC, to the millisecond (RFC 3339) |
| `level` | `debug`, `info`, `notice`, `warn`, `error` or `fatal` |
| `thread` | The id of the thread that logged |
| `workflow` | The workflows it was logged in, outermost first; `[]` outside of any |
| `step` | The step it was logged in; left out outside of one |
| `message` | The text, as the terminal shows it but without indentation; left out for an entry of values only |
| `label` | The entry's own label, such as `[fswatch]`; left out when it has the level's |
| `origin` | Where in acc's source, for a `debug` entry only |

Then the entry's values, each under its key and with its type: a count is a
number, a name a string. The events among them and their keys are listed in
[the library's Logging section](library.md#logging); no value uses one of the
keys above.

**The first and the last line are the command's own.** They are written
whatever `--log` says, so `--log silent` leaves exactly these two:

- `start`: `action` (`build` or `run`, as in `build_start`), `version`, `root`, `strategy` for
  `build` or `run_workflow` for `run`, and `pid`.
- `end`: `status`, `exit_code`, `duration_ms`, and `error` when there is one.
  `status` is `ok`; `failed` for a build that failed or a command that stopped
  with an error (exit code 1); `interrupted` for SIGINT or SIGTERM (exit code
  130 or 143); `crashed` for an error in acc itself, with its message (exit
  code 1, and the trace on stderr). Nothing is written after it.

Each line is written and flushed as it is logged, so a process that dies
has lost none it wrote. **A stream without `end` means the process died** in
a way nothing can catch: a segmentation fault, `abort` or SIGKILL. The last
`step_start` without a `step_end` says where it was. A command step that was
running when acc was stopped is not stopped with it.

**The last line may be incomplete.** Every line is written whole and ends
with a newline, but a process killed in the middle of a write, which a long
line makes possible, can leave a last line without one that may not parse as
JSON. A consumer has to handle that line without discarding it, for example
by keeping its text as it is beside the parsed records. Such a log has no
`end`, so the run counts as one that did not finish.

On Windows acc catches no signals: a build stopped there, by Ctrl-C or by
another process, writes no `end`.

To fold the lines into a tree, put each under the path of its `workflow`, and
inside that under its `step`: `workflow_start` and `workflow_end` are inside
the workflow they mark, and a step's `step_start` and `step_end` have the
step's label as `step`. Lines of another `thread` are not part of the step on
the thread that builds.
