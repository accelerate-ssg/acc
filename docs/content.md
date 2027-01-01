# Content

Content is the data a site is built from: YAML and JSON files in the
`content` directory, loaded by the [`@yaml`](modules.md#yaml) and [`@json`](modules.md#json) steps into one
tree, the build context. Templates read from that tree and
[routing](routing.md) pages over it.

## From file to key

A file is loaded at a key made from its path inside `content`, without the
extension. Each directory is one level:

| File | Key | Read in a template as |
|---|---|---|
| `content/general.yaml` | `general` | `{{ general.title }}` |
| `content/sv/general.yaml` | `sv.general` | `{{ sv.general.title }}` |
| `content/sv/services.json` | `sv.services` | `{% for service in sv.services %}` |
| `content/blog/posts/first.yaml` | `blog.posts.first` | `{{ blog.posts.first.title }}` |

What the file holds becomes the value at that key. A mapping is a mapping:

```yaml
# content/about.yaml
title: About us
intro: We build things.
```

```liquid
<h1>{{ about.title }}</h1>
<p>{{ about.intro }}</p>
```

and a list is a list, which routing can page over:

```yaml
# content/posts.yaml
- slug: hello-world
  title: Hello world
- slug: second-post
  title: Second post
```

```liquid
{% for post in posts %}
  <a href="/blog/{{ post.slug }}">{{ post.title }}</a>
{% endfor %}
```

A YAML file with several documents, separated by `---`, loads as a list of
them. An empty file loads as an empty list.

An alias (`*name`) loads as a copy of what its anchor (`&name`) is on. An alias
of an anchor that is not defined, or one inside the node its own anchor is on,
is an error. A file that does not load fails its step, and leaves the content it
had loaded before as it was.

## A directory as a collection

Because each directory is a level, a directory of files is a mapping keyed by
file name:

```
content/services/consulting.yaml
content/services/training.yaml
```

A template can produce a page for each file; see
[routing](routing.md#collections). Looping over a mapping in Liquid gives
name and value pairs rather than the values, in the order the files load
in (see [Load order](#load-order)):

```liquid
{% for service in services %}
  <a href="/services/{{ service[0] }}">{{ service[1].title }}</a>
{% endfor %}
```

An index page in the matching directory, `src/services/index.liquid`, gets
the files as `items` instead, as values and ordered by name, and
`content/services/index.yaml` as its own `item`, which is not one of them
([routing](routing.md#index-pages)):

```liquid
<h1>{{ item.title }}</h1>
{% for service in items %}
  <a href="/services/{{ service.slug }}">{{ service.title }}</a>
{% endfor %}
```

Any static template finds the file at its own path the same way:
`src/about.liquid` has `content/about.yaml` as `item`
([routing](routing.md#a-static-templates-own-content)).

The other way to hold a collection is one file with a list, like
`posts.yaml` above. A list keeps its order and loops over its entries
directly, so it suits content that is listed as well as paged over. Pick the
shape that matches where the content comes from.
Content written by a CMS sync usually arrives as one list per type, and a
template written against that shape keeps working when the sync takes over
from hand-written files.

## Files and directories merge

A file and a directory with the same name load into the same key:

```yaml
# content/blog.yaml
title: Our blog
```

```yaml
# content/blog/first.yaml
title: First post
```

`blog` now holds both: `blog.title` is "Our blog" and `blog.first.title` is
"First post". That is fine for reading, but a template that pages over
`{blog}` produces a page for `title` as well as for `first`. Keep a
collection's directory free of anything that is not one of its entries.

If `blog.yaml` also had a `first:` key, the directory would win and the
file's value would be dropped. A build says nothing about it; `acc dev` warns
(see [Two files, one value](#two-files-one-value)). Do not give a directory
the same name as a key in its sibling file.

## Load order

Content files load in the order of their paths inside `content`, written
with `/` and compared byte by byte, whatever the platform or locale. So
every platform builds the same context:

- A directory's entries are in that order: `services/consulting.yaml`
  before `services/training.yaml`. Capitals come before lower case, and
  `-` before `.`, so `b-x.yaml` comes before `b.yaml`.
- Where two files load into the same key, the later one wins: `blog.yaml`
  loads before `blog/first.yaml`, which is why the directory wins above.

That is the order within one step. With more than one step that loads content,
such as [`@yaml`](modules.md#yaml) and [`@json`](modules.md#json), each step
loads all its files before the next one starts, so a file of a later step wins a
key it shares with one of an earlier step, whatever their paths.

## Two files, one value

Two files can set the same value: `posts.yaml` and `posts.json`, which both
load at `posts`, or `shop.yaml` with a `list:` key and `shop/list.yaml`. The
later one in the [load order](#load-order) wins, and the other's value is
dropped. Where the later file has a value of another kind, or a mapping
with other keys or the same keys in another order, or a shorter list, it replaces the earlier one's whole value
there; otherwise the two are merged value by value, and the later file's
values win where both have one.

`acc build` says nothing about it. `acc dev` warns about each value after its
first build:

```
content/shop.yaml and content/shop/list.yaml both set shop.list.title; the value from content/shop/list.yaml is used
```

After a rebuild it warns only about those that are new, and says which are
gone:

```
content/shop.yaml and content/shop/list.yaml no longer both set shop.list
```

It is not a warning when two files add different keys to one mapping, as
`blog.yaml` and `blog/first.yaml` do above, nor when `@markdown` or a script
writes over a loaded value.

What it cannot see:

- Two files that give the same value. Nothing is lost, so nothing is said.
- What scripts and `@markdown` do to the values: they are read as the files
  have them.

A rebuild loads the changed file again, and every file that shares a key
with it, and keeps no record of which of them wrote a value that both have.
So `acc dev` parses those files once more, on their own, after the browser
has been told to reload. On a large site that is about as long as loading
them was: a file at a key that thousands of files sit below, such as
`catalog.yaml` beside `catalog/`, has them all parsed again on each change.
If one of them no longer parses by then, `acc dev` says so, and says nothing
about what that file overlaps until it parses again; the build and the
server carry on.

## Names to avoid

**Dots in file names.** `content/a.b.yaml` is loaded at a single key named
`a.b`, which `a.b` in a template or a binding cannot reach: that path means
the key `b` inside `a`. Use `-` or `_` instead.

**`item`, `items` and `page`.** These are set on every page by the render
step (see [templates](templates.md)), so a top-level file with one of these
names is hidden behind them. acc warns when it loads one:

```
[WARN]: Content file page.yaml binds the reserved context key 'page'; ...
```

The same names one level down, like `content/sv/page.yaml`, are fine.

## Seeing what was loaded

Each file `@yaml` loads is logged:

```
[INFO]: Parsing: sv/services.json
```

and `acc dev` serves the whole build context as JSON at `/about:context`, for
example `http://localhost:1331/about:context`.
