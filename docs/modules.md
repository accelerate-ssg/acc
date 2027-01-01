# Modules

A step runs a built-in module with `module:`. Every key on the step other
than those [every step takes](configuration.md#steps), such as `comment` and
`on_failure`, is an option for that module.

```yaml
- module: "@liquid"
  glob: "**/*.liquid"
  partial_directories:
    - "src/partials"
```

| Module | Does |
|---|---|
| [`@copy`](#copy) | Copies files from `src` to `destination` unchanged |
| [`@yaml`](#yaml) | Loads YAML content files into the build context |
| [`@json`](#json) | Loads JSON content files into the build context |
| [`@markdown`](#markdown) | Converts Markdown strings in the context to HTML |
| [`@liquid`](#liquid-and-mustache) | Renders `.liquid` templates |
| [`@mustache`](#liquid-and-mustache) | Renders `.mustache` templates |
| [`@postprocess`](#postprocess) | Runs scripts over the HTML pages the build rendered |

An unknown module name fails the step, and with it the build:

```
Build failed: Unknown module: @yml
```

Globs follow the usual rules: `*` matches within one directory, `**` across
directories, and `{a,b}` either alternative. They match case sensitively and
with `/` on every platform.

## @copy

Copies every file under `src` that matches `glob` to the same path under
`destination`.

```yaml
- module: "@copy"
  glob: "**/*.{css,js,svg,webp,woff2,ico,txt,xml}"
```

`src/assets/css/site.css` is copied to `public/assets/css/site.css`.

| Option | Default | |
|---|---|---|
| `glob` | `**/*` | Relative to `src` |

Always set `glob`. Without it the step copies everything, templates included.

A file whose copy already exists with the same size and an equal or newer
time is skipped, so a rebuild copies only what changed. A file that the
previous build copied and that no longer exists in `src` is deleted from
`destination`. That needs the previous build's record, so it does not happen
under `--no-cache`; see [builds](builds.md).

## @yaml

Loads content files from the `content` directory into the build context,
where templates and [routing](routing.md) read them.

```yaml
- module: "@yaml"
  glob: "**/*.{yml,yaml}"
```

| Option | Default | |
|---|---|---|
| `glob` | `**/*.{yml,yaml}` | Relative to `content`. JSON files are loaded by [`@json`](#json) |
| `context_path_prefix` | none | A dotted path to load every file under |

Each file is loaded at a key taken from its path, so `content/sv/about.yaml`
becomes `sv.about`. [Content](content.md) covers how paths become keys and
how files merge.

With a prefix, the same file lands one level further down:

```yaml
- module: "@yaml"
  glob: "**/*.yaml"
  context_path_prefix: "data"
```

`content/sv/about.yaml` is then `data.sv.about`.

Files ending in `.json` are parsed as JSON and everything else as YAML. A
file that does not parse stops the build.

## @json

Loads JSON content files, as `@yaml` loads YAML ones: the same keys, options
and merging, with the default glob `**/*.json`.

```yaml
- module: "@yaml"
- module: "@json"
```

| Option | Default | |
|---|---|---|
| `glob` | `**/*.json` | Relative to `content` |
| `context_path_prefix` | none | A dotted path to load every file under |

`@json` is the step for JSON. An `@yaml` step whose own `glob` names `.json`
files still loads them, parsed as JSON, as before.

The two steps load their files one after the other, not as one list in the
order of their paths. Where a YAML and a JSON file set the same key, the file
of the later step wins: with `@yaml` before `@json`, `a.json` wins over
`a.yaml`, where one `@yaml` step naming both loads `a.json` first and lets
`a.yaml` win.

So replacing one `@yaml` step whose glob names `.json` files by `@yaml` and
`@json` can change which file wins such a key. Like any change to `acc.yaml`,
the switch goes unnoticed by `--using=mtime` and by a running `acc dev`: build
once without `--using`, or restart `acc dev`.

A rebuild with both steps still loads only the files that changed and those
that share a key with them, whichever step loads them; see
[builds](builds.md#what-is-loaded).

## @markdown

Replaces each matching value with the HTML its Markdown produces. It changes
values in place, so a template reads the HTML at the same key the Markdown was
loaded at. An entry of a list is replaced where it is too, so
`[ "# One", "*two*" ]` becomes the two HTML versions, in the same order.

The Markdown is not lost: the HTML keeps the value it replaced, and a program
that uses acc as a library reads it with `converted_from` on the build
context, a `ContextStore`. Templates see the HTML only.

```yaml
- module: "@yaml"
  glob: "**/*.yaml"
- module: "@markdown"
  path_contains: "-markdown"
```

A string is converted when either test matches:

| Option | Default | Matches a string when |
|---|---|---|
| `path_contains` | `-markdown.` | its path contains this text |
| `content_starts_with` | `[//]:` | its value starts with this text |

`*` makes a test match every string, and an empty value turns it off.

The path is the string's place in the context, written with dots and a
leading dot, and `[n]` for a list entry. With this content:

```yaml
# content/post.yaml
body-markdown: "Some *emphasis*"
intro-markdown:
  text: "Some *emphasis*"
flagged: "[//]: # (markdown)\nSome *emphasis*"
plain: "Some *emphasis*"
```

the paths are `.post.body-markdown`, `.post.intro-markdown.text`,
`.post.flagged` and `.post.plain`, and the default settings convert:

- `intro-markdown.text`, because its path contains `-markdown.`,
- `flagged`, because it starts with `[//]:`, a Markdown comment that renders
  as nothing.

`body-markdown` is not converted, because its path ends at `-markdown`
without a dot after it. `path_contains: "-markdown"` converts it as well. A
whole file named `about-markdown.yaml` matches the default too, since every
string in it has `.about-markdown.` in its path.

The values it looks at are those stored in this build before it runs: what
`@yaml` loaded and what `script:` steps wrote. `@yaml` tests each value as it
parses it, and what a script wrote is tested once the script has ended, so the
step does not search the context. A value that is not a string, such as
a number, is tested and converted as its text. A build that loads only the
content that changed converts only that; the rest is in the context as an
earlier build converted it. A workflow run on its own (`acc run`) converts
only what it loads itself.

A value that a `@markdown` step has converted is left alone by every later
`@markdown` step of the build, whatever its options. A value stored at the
same place afterwards, by `@yaml` loading the file again or by a script, is
tested like any other and converted again.

Run `@markdown` after the `@yaml` step that loads the content.


## @liquid and @mustache

Render templates from `src` into `destination`, one HTML file per page.
[Routing](routing.md) describes which pages a template produces, and
[templates](templates.md) what a template can read.

```yaml
- module: "@liquid"
  glob: "**/*.liquid"
  partial_directories:
    - "src/partials"
```

| Option | Engine | Default | |
|---|---|---|---|
| `glob` | both | `**/*.liquid`, `**/*.mustache` | Relative to `src` |
| `partial_directories` | both | none | Directories partials are loaded from, relative to the site root |
| `search_dirs` | Mustache | none | More partial directories, as one comma-separated string |

Without a `glob`, the step renders every template with its extension under
`src`. Set one to render only part of the tree, such as `*.liquid` for the
templates directly in `src`.

A template step must be in a later workflow than the `@yaml` step whose
content it pages over; [configuration](configuration.md#load-in-one-workflow-render-in-a-later-one)
explains why.

### Partials

A file inside a directory listed in `partial_directories` is a partial, not a
page: it can be included from a template but produces no output of its own.
Any other template under `src` that matches the glob is rendered as a page,
even if it is also included as a partial somewhere.

The two engines name partials differently.

**Liquid** names a partial by its path, with the extension, relative to `src`
or to a partial directory. `.liquid` and `.html` files can be partials. With
`partial_directories: ["src/partials"]`, `src/partials/head.liquid` can be
included as either of these:

```liquid
{% render 'partials/head.liquid', title: about.title %}
{% render 'head.liquid', title: about.title %}
```

**Mustache** names a partial by its path without the extension, relative to
`src`, to the site root, to each `search_dirs` entry or to a partial
directory. When two files would take the same name, the first directory in
that order wins:

```mustache
{{> partials/head}}
{{> head}}
```

### Failed pages

A page that fails to render is logged and skipped, and the rest of the
template's pages still render. At the end the step fails and lists the pages
that did not render, so the build fails too.

### Options acc does not read

`blur_hash` appears in some older sites' configs. acc does not read it, so it
has no effect and can be removed.

## @postprocess

Runs JavaScript over the pages the build has rendered, to change their HTML
after the templates are done with it. Put it after the steps that render:

```yaml
- module: "@liquid"
  glob: "**/*.liquid"
- module: "@postprocess"
  scripts:
    - "lazy-images.js"
    - "external-links.js"
  options:
    skip: ["example.com"]
```

| Option | Default | Meaning |
|---|---|---|
| `script`, `scripts` | | One script, or a list run in order. Resolved against `directories.scripts` |
| `glob` | `**/*.html` | Which pages, by their path in `destination` |
| `options` | | Anything the scripts need, as `page.options` |

A script is a JavaScript module whose default export is called once for every
page:

```js
// lazy-images.js
export default function (page) {
  for (const img of page.select("img:not([loading])")) {
    img.setAttr("loading", "lazy");
  }
}
```

```js
// external-links.js
export default function (page) {
  for (const link of page.select('a[href^="http"]')) {
    const href = link.attr("href");
    if (page.options.skip.some((host) => href.includes(host))) continue;
    link.setAttr("rel", "noopener");
    link.after("<small>(external)</small>");
  }
}
```

### The page

| | |
|---|---|
| `page.select(selector)` | An array of the elements that match, in document order |
| `page.selectFirst(selector)` | The first of them, or `null` |
| `page.path` | The URL the page is served at, as in templates |
| `page.output` | The file it is written to, relative to `destination` |
| `page.options` | The step's `options` |

Selectors can use elements, `*`, `#id`, `.class`, attributes, `:not()`, the
descendant and child (`>`) combinators and lists. Anything else is an error.

### An element

| | |
|---|---|
| `element.name` | Its name, as written |
| `element.attr(name)` | The attribute's value as text, or `null` when it is not there |
| `element.setAttr(name, value)` | Changes the attribute, or adds it |
| `element.removeAttr(name)` | Removes it |
| `element.matches(selector)` | Whether the selector matches it |
| `element.parent()` | The element around it, or `null` |
| `element.before(markup)`, `element.after(markup)` | Puts HTML in front of the element, or behind its end tag |

Attribute values are plain text and are escaped for you. Markup is inserted as
it is given, so escape what you put in it.

Scripts of one step work on the same page in turn, so a later one sees what an
earlier one changed. Everything that was not changed is written back exactly
as the template rendered it.

### The site's state

`context` is the state your content was loaded into, the same one templates
read:

```js
// canonical.js
export default function (page) {
  const head = page.selectFirst("head > title");
  head?.after(`<link rel="canonical" href="${context.site.url}${page.path}">`);
}
```

It is read-only here. A value is fetched when the script asks for it, and acc
records which script read it for which page. That is how a
[selective build](builds.md#selective-builds) knows to render a page again, and
run its scripts, when something only a script read has changed. So:

- Read what you need where you need it. `context.site.url` ties the page to
  that one value. `JSON.stringify(context)` ties it to everything.
- Read it inside the function, every time. A value kept in a variable outside
  it is not seen as read by the pages that come after, and they go stale.

### What it costs

Acc finds and changes what the script asks for, and the page stays in memory
[until all are written](builds.md#when-pages-are-written), so the cost follows
the number of elements a script looks at. Let the selector do the work:
`img:not([loading])` is cheaper than selecting every `img` and checking each
one. The log says how long each script took.

### Which pages

Only pages rendered by this build. A [selective build](builds.md#selective-builds)
leaves the others as the previous build finished them, and renders those where
a script read something that has changed. Changing a script is a
change to a file in the site, so `--using=git` renders everything;
`--using=mtime` looks at `src` and `content` only and does not notice it.

A page that fails is written as it was rendered. The rest are still processed, and
the step then fails, naming the pages.
