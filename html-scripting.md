# Scripting the post-processing passes

A design for exposing `src/accelerate/types/html/` to script engines over a C ABI:
what the boundary looks like, what it costs, and what the Nim side has to
grow before it can stand behind one.

Partly superseded. What was built is an engine inside acc behind
`src/accelerate/script/types.nim`, not a C ABI, with `@postprocess` documented in
`docs/modules.md`. The rest is kept for the reasoning. What it calls today's
engine and runner is Duktape in a shared library, which acc no longer has.
`html-selectors.md` is the selector reference and
`picture_sources.nim` is the pass this API has to be able to express.


## Why a C ABI at all

The passes worth writing are site-specific. A picture's formats, a
preload hint, a link rewrite, stripping an attribute some CMS left
behind — none of that belongs in acc, and all of it belongs to whoever
owns the site. Nim is the wrong language to ask them for, and recompiling
acc is the wrong deployment story.

Duktape is the engine today and will not be the only one. So the
boundary has to be a C ABI rather than anything Nim-shaped: a runner for
QuickJS, Lua, Python or a WASM sandbox should need nothing from acc but
this header.


## What exists today, and why it cannot be extended as-is

`src/modules/script_runner/` loads a shared library per engine and
resolves five symbols:

```nim
name() -> cstring
supportedExtensions() -> cstring
create()
destroy()
eval(script: cstring, context: pointer) -> cstring
```

Two things about it decide most of this design.

**It is not language agnostic, despite the C signatures.** `context` is
a Nim `JsonNode` pointer, cast back to a `JsonNode` inside the runner.
That works only because both sides are Nim, compiled by the same
compiler, sharing one GC and one heap. A Lua runner cannot be handed
that pointer, and a Nim runner built against a different acc cannot
either. The HTML API must not repeat this: nothing but integers,
pointers to bytes, and opaque handles crosses the line.

**It is one-way.** The host calls into the runner; the runner has no way
to call back. Scripts that only mutate a context tree can live with
that, because the tree comes to them. A document cannot: it is large,
it is mutable, and the script touches a handful of nodes out of
thousands. Copying it across per script is the wrong trade twice over.

So the runner needs a table of host functions, and that is the central
piece of this design.

Two lesser notes, both worth fixing while we are here: `create()` and
`destroy()` are called around *every* script step, so a per-page pass
would build and tear down a JS heap per page; and the engine instance is
a module-level global in the runner, so there is one per process and no
concurrency.


## Principles

1. **The host owns everything.** A script holds opaque handles and
   borrowed bytes. It never owns memory the host allocated, and never
   frees anything it did not create.
2. **Only scalars, pointers and `(ptr, len)` pairs cross.** No structs
   by value, no enums whose numbering could shift, no null-terminated
   assumptions. A string is a pointer and a length, and may contain a
   zero byte.
3. **Pull, not push.** No host function takes a callback. Callbacks are
   the part of a C ABI that every binding gets wrong, and a `for` loop
   over a returned array is what every scripting language already has.
4. **Crossings are proportional to matches, not to tokens.** One call
   per selector, then a handful per match. A script never walks the
   token array.
5. **Nothing throws, nothing aborts.** Every function returns a status.
   A Nim exception that reaches the boundary is a bug in the shim, and
   the shim catches everything.
6. **Handles are validated, not trusted.** A stale or forged handle is a
   status code, not a crash.


## The two tables

**The host API** is a struct of function pointers that acc hands to the
runner. A struct rather than exported symbols the runner links against:
symbol resolution back into an executable is a platform-specific mess
(`-rdynamic`, two-level namespaces, Windows not doing it at all), while
a pointer to a struct works everywhere and versions by size.

**The runner ABI** grows two symbols. Both are optional, so an existing
runner keeps loading and keeps working:

```c
/* Called once after the library is loaded, before create().
   The table is owned by the host and outlives the runner. */
void acc_runner_bind(const acc_host_api *host);

/* Called per script. Replaces eval() for runners that implement it. */
int32_t acc_runner_eval(const char *script, size_t script_len,
                        const acc_call *call,
                        const char **out, size_t *out_len);
```

`acc_call` is what the script is being run *on*:

```c
typedef struct acc_call {
    uint32_t  struct_size;     /* sizeof as the host built it */
    acc_doc  *document;        /* the page being post-processed, or NULL */
    const char *source_path;   /* the template this page came from */
    size_t      source_path_len;
    const char *url;           /* the URL it will be served at */
    size_t      url_len;
} acc_call;
```

The build context does *not* travel in here as a JSON blob. It stays
behind `ctx_get` / `ctx_set` on the host table, addressed by dotted
path, so a script that reads `site.name` does not pay for serializing
the whole tree — which is what the current `eval` does on every call.


## The header

```c
/* acc_html.h — the post-processing API, ABI version 1. */

#ifndef ACC_HTML_H
#define ACC_HTML_H

#include <stddef.h>
#include <stdint.h>

#define ACC_ABI_VERSION 1u

typedef struct acc_doc acc_doc;   /* opaque */
typedef struct acc_sel acc_sel;   /* opaque, document independent */

/* A node of the build context: an arena NodeId, passed back as given. */
typedef uint32_t acc_ctx_node;
#define ACC_CTX_NONE UINT32_MAX

/* A node is a part and a position in it, packed. Opaque to the script:
   it is compared and passed back, never decomposed. */
typedef uint64_t acc_node;
#define ACC_NODE_NONE UINT64_MAX

typedef int32_t acc_status;
#define ACC_OK              0
#define ACC_ERR_BAD_HANDLE  1   /* freed, forged, or from another document */
#define ACC_ERR_BAD_NODE    2
#define ACC_ERR_SYNTAX      3   /* a selector that would not compile */
#define ACC_ERR_NOT_OWNED   4   /* freeing a handle the host lent you */
#define ACC_ERR_UNSUPPORTED 5   /* asking a node for what it does not have */
#define ACC_ERR_INTERNAL    6

/* Node kinds. Stable numbers: append only, never renumber. */
#define ACC_NODE_ELEMENT  1
#define ACC_NODE_TEXT     2
#define ACC_NODE_COMMENT  3
#define ACC_NODE_DOCTYPE  4
#define ACC_NODE_RAW      5   /* the contents of script or style */
#define ACC_NODE_END      6   /* an end tag */

#define ACC_BEFORE 0
#define ACC_AFTER  1

#define ACC_SERIALIZE_MINIFY 1u
#define ACC_DROP_SUBTREE     1u

typedef struct acc_host_api {
    uint32_t struct_size;
    uint32_t abi_version;

    /* ---- errors -------------------------------------------------- */
    /* The message for the last failing call on this thread. Valid
       until the next failing call on this thread. */
    void (*error_message)(const char **out, size_t *out_len);

    /* ---- documents ----------------------------------------------- */
    acc_status (*doc_parse)(const char *html, size_t len, acc_doc **out);
    /* Frees a document the script parsed. The page handed to the
       script is the host's, and this answers ACC_ERR_NOT_OWNED. */
    acc_status (*doc_free)(acc_doc *doc);
    acc_status (*doc_serialize)(acc_doc *doc, uint32_t flags,
                                const char **out, size_t *out_len);

    /* ---- selectors ----------------------------------------------- */
    /* Compiled once and run against any document. The host interns
       these by text, so compiling the same selector on every page
       costs a hash lookup. */
    acc_status (*sel_compile)(const char *text, size_t len, acc_sel **out);
    acc_status (*sel_free)(acc_sel *sel);

    /* ---- querying ------------------------------------------------ */
    /* The matches, in document order, as an array the document owns.
       Valid until the next select or any mutation of that document. */
    acc_status (*select)(acc_doc *doc, acc_sel *sel,
                         const acc_node **out, size_t *count);
    acc_status (*matches)(acc_doc *doc, acc_node node, acc_sel *sel,
                          int32_t *out);
    acc_status (*nodes)(acc_doc *doc, const acc_node **out, size_t *count);
    acc_status (*parent)(acc_doc *doc, acc_node node, acc_node *out);

    /* ---- reading a node ------------------------------------------ */
    acc_status (*node_kind)(acc_doc *doc, acc_node node, uint32_t *out);
    /* The element name as written. Not a tag id: the tag enum is
       alphabetical and renumbers whenever an element is added to it,
       so it must never be an ABI value. */
    acc_status (*node_name)(acc_doc *doc, acc_node node,
                            const char **out, size_t *out_len);
    /* The characters of a text, raw or comment node. */
    acc_status (*node_text)(acc_doc *doc, acc_node node,
                            const char **out, size_t *out_len);

    /* ---- attributes ---------------------------------------------- */
    acc_status (*attr_count)(acc_doc *doc, acc_node node, uint32_t *out);
    acc_status (*attr_at)(acc_doc *doc, acc_node node, uint32_t at,
                          const char **name, size_t *name_len,
                          const char **value, size_t *value_len);
    /* found is 0 for an absent attribute, which is not an error. */
    acc_status (*attr_get)(acc_doc *doc, acc_node node,
                           const char *name, size_t name_len,
                           const char **value, size_t *value_len,
                           int32_t *found);
    acc_status (*attr_set)(acc_doc *doc, acc_node node,
                           const char *name, size_t name_len,
                           const char *value, size_t value_len);
    acc_status (*attr_remove)(acc_doc *doc, acc_node node,
                              const char *name, size_t name_len);

    /* ---- changing the document ----------------------------------- */
    acc_status (*node_drop)(acc_doc *doc, acc_node node, uint32_t flags);
    /* Markup is parsed and becomes part of the document. out_first is
       the first node of what was inserted, so a script can go on
       working with what it just added instead of selecting for it. */
    acc_status (*insert)(acc_doc *doc, acc_node at, uint32_t where,
                         const char *markup, size_t markup_len,
                         acc_node *out_first);

    /* ---- the build context --------------------------------------- */
    /* Node by node, never a materialized tree — see "The context".
       Every call below maps onto the arena operation of the same name,
       which is what records the access that invalidation is computed
       from. A read of site.name is a read of site.name and nothing
       more. */
    acc_status (*ctx_root)(acc_ctx_node *out);
    acc_status (*ctx_kind)(acc_ctx_node node, uint32_t *out);
    acc_status (*ctx_get)(acc_ctx_node node, const char *key, size_t key_len,
                          acc_ctx_node *out);          /* records one edge */
    acc_status (*ctx_at)(acc_ctx_node node, uint32_t index,
                         acc_ctx_node *out);           /* records one edge */
    acc_status (*ctx_len)(acc_ctx_node node, uint32_t *out);   /* iterates */
    acc_status (*ctx_key_at)(acc_ctx_node node, uint32_t index,
                             const char **out, size_t *out_len); /* iterates */
    acc_status (*ctx_str)(acc_ctx_node node, const char **out, size_t *out_len);
    acc_status (*ctx_int)(acc_ctx_node node, int64_t *out);
    acc_status (*ctx_float)(acc_ctx_node node, double *out);
    acc_status (*ctx_bool)(acc_ctx_node node, int32_t *out);
    /* Writes, recorded as writes by the step's own consumer. */
    acc_status (*ctx_set_str)(acc_ctx_node node, const char *key, size_t key_len,
                              const char *value, size_t value_len);
    acc_status (*ctx_set_json)(acc_ctx_node node, const char *key, size_t key_len,
                               const char *json, size_t json_len);
    /* The escape hatch, and honest about what it is: a copy of a
       subtree, and a recorded read of every node in it. */
    acc_status (*ctx_to_json)(acc_ctx_node node,
                              const char **out, size_t *out_len);

    /* ---- talking to the build ------------------------------------ */
    void (*log)(int32_t level, const char *message, size_t len);
} acc_host_api;

#endif
```


## Lifetimes

One rule, stated once and repeated in every binding: **bytes the host
returns are borrowed, and the binding copies them before it does
anything else.** They are not stable across the next call.

| What | Valid until |
|---|---|
| a string from `node_name`, `node_text`, `attr_get`, `attr_at`, `ctx_get` | the next call that returns a string on that document |
| the array from `select` / `nodes` | the next `select` or `nodes`, or any mutation of that document |
| the buffer from `doc_serialize` | the next `doc_serialize` or mutation |
| `error_message` | the next failing call on that thread |
| an `acc_node` | the life of the document — insertions never move one |
| an `acc_sel` | until freed; independent of any document |

A script-visible object therefore holds the handle, not the bytes. The
engine's own string is made at the moment of the call, which is what
every engine's `push_lstring` does anyway.

That an `acc_node` never goes stale is the one lifetime rule a script
author can rely on without thinking, and it comes from the document
model rather than from this API: parts are added, never spliced.


## Errors

Every function returns a status; nothing traps, and no Nim exception
reaches the boundary — the shim wraps every entry point and turns
whatever it catches into `ACC_ERR_INTERNAL` with a message.

`error_message` is thread-local, like `dlerror`. A binding turns a
non-zero status into whatever the engine calls an exception, with that
message attached, and scripts never see a status code.

A selector that will not compile is `ACC_ERR_SYNTAX` with the message
`compile` already produces — it names the character it gave up at, which
is worth carrying all the way to the script author.


## Handles are checked

A script can hold a handle past a free, or synthesize one. Neither may
crash a build.

A handle is a pointer into a host-side registry entry carrying a magic
word and a generation counter; freeing bumps the generation. Validation
is two compares, and a stale handle answers `ACC_ERR_BAD_HANDLE`.

A node carries its document implicitly — it is just a part and an index
— so `select`-ing on document A and reading on document B has to be
caught by bounds: the part index and token index are checked against the
document handed in, and a node from elsewhere answers `ACC_ERR_BAD_NODE`
rather than reading whatever is at that offset.

This is protection against mistakes, not against malice. A script runs
in the build's own process with the build's own privileges, which is
already true of `exec` in today's builtins. A sandbox is a WASM runner,
and this API is shaped to suit one.


## Threads

A document handle and everything reached through it is single-threaded:
one page, one thread, and acc renders pages in parallel by page.

`acc_sel` handles are immutable once compiled, and the host interns
them. Whether one can be shared across threads depends on Nim's
reference counting being atomic under `--threads:on`, which is worth
verifying rather than assuming. The safe default is an intern table per
thread, at the cost of compiling each selector once per thread — which
is nothing next to running it per page.

The host table itself is immutable and shareable.


## What a binding does with it

The C API is deliberately dull. The pleasant part is the binding's job,
and it is the same shape in every engine: wrap a handle in an object,
copy strings in, turn statuses into exceptions.

### The dialect this has to be written in

Duktape 2.2.1 is ES5.1 plus a set of ES2015 *built-ins*, and almost no
ES2015 *syntax*. Probed against the vendored copy rather than assumed:

| | |
|---|---|
| parses | `const`, `function () {}`, `Object.defineProperty` getters, `Object.keys`, `Object.assign`, `Array.isArray`, `forEach`, `map`, `filter`, `indexOf`, `startsWith`, `endsWith`, `trim`, `JSON`, `Proxy`, `Duktape.fin` |
| does not parse | `let`, arrow functions, template literals, `for...of`, classes, destructuring |
| missing built-in | `Array.prototype.find` |

So the surface below is ES5: `var`, `function`, string concatenation and
`forEach`. It is worth designing for that even once a newer engine
arrives — JerryScript is already in the tree — because a pass written
for one engine should run on the other, and the older dialect is the
subset.

### The surface

Two globals. `acc` is the host; `page` is the document from
`acc_call.document`, absent when a step binds none.

```js
// a document
page.select(selector)        -> Array of Node, in document order
page.selectFirst(selector)   -> Node or null
page.html([{ minify: true }])-> String
page.nodes()                 -> Array of Node, everything in order

// a node
node.name                    -> "img"      (getter)
node.kind                    -> "element" | "text" | "comment" | "doctype" | "raw" | "end"
node.text                    -> the characters of a text, comment or raw node
node.attr(name)              -> String, or null when it is not there
node.attrs()                 -> { name: value, ... }
node.setAttr(name, value)
node.removeAttr(name)
node.parent()                -> Node or null
node.matches(selector)       -> Boolean
node.before(markup)          -> Node — the first node of what was inserted
node.after(markup)           -> Node
node.remove([{ subtree: true }])
node.same(other)             -> Boolean

// the host
acc.parse(html)              -> Document, freed when the script ends
acc.log(...), acc.warn(...), acc.error(...)

// the build context, read lazily — see "The context"
context.site.name            -> a value, read node by node
acc.keys(context.site)       -> Array of String   (Object.keys will not work)
acc.count(context.pages)     -> Number
acc.toJson(context.site)     -> a copy of a subtree, and it says so
```

`page.select` takes a selector as a string every time; the host interns
compiled selectors, so there is nothing for a script to cache.

### A pass, written in it

The JS of `picture_sources.nim`, near enough to compare:

```js
var FORMATS = [
  { type: "image/avif", ext: ".avif" },
  { type: "image/webp", ext: ".webp" }
];

// One read of one edge: this script depends on the build's output list
// and on nothing else in the context.
var built = context.build.outputs;

page.select("picture > img[src]").forEach(function (img) {
  var src = img.attr("src");
  if (!src || src.indexOf("://") !== -1) return;

  var dot = src.lastIndexOf(".");
  if (dot < 0) return;
  var stem = src.slice(0, dot);

  FORMATS.forEach(function (format) {
    var url = stem + format.ext;
    if (url === src) return;
    if (!built[url]) return;           // what the build wrote, from the context

    img.before('<source type="' + format.type +
               '" srcset="' + url + '">');
  });

  img.setAttr("loading", "lazy");
});
```

Each line is one or two host calls, and nothing copies the page.

### What each line costs

| JS | C | notes |
|---|---|---|
| `page.select(s)` | `sel_compile` + `select` | compile is a hash lookup after the first page; the array is copied into a JS array of wrappers |
| `img.attr("src")` | `attr_get` | one `duk_push_lstring`; `found == 0` becomes `null` |
| `img.attrs()` | `attr_count` + `attr_at` × n | the one convenience that costs a crossing per attribute |
| `img.before(markup)` | `insert` | the returned `out_first` becomes the Node this answers with |
| `img.setAttr(n, v)` | `attr_set` | |
| `node.parent()` | `parent` | `ACC_NODE_NONE` becomes `null` |
| `page.html()` | `doc_serialize` | the host does this after the script returns; a script calling it is for inspection |

### How the wrapper behaves, and why

**A node is a number under the wrapper.** `acc_node` packs a part and an
index into 64 bits, and JS integers are exact to 2^53 — a part index
below 2^21 and a token index below 2^32 stay well inside that, so the
binding keeps the handle as a plain number and `same()` is `===`. No
buffer, no boxing, and it is the reason the packing is shaped that way.

**Strings are copies, taken at the moment of the call.** The C side
lends bytes that the next call may invalidate; the binding copies before
it returns. A script can hold a string as long as it likes and it means
nothing to the page — which is the behaviour anyone would assume.

**`select` is a snapshot, not a live list.** Inserting while iterating
does not grow the array being iterated, and does not disturb any node in
it. That is the document model showing through: nothing moves.

**A removed node's handle still works.** `remove` sets a flag; the node
is still addressable and still answers questions. It simply will not be
written out. A script that removes something and then reads it back gets
what was there, not an error — worth saying out loud, because the DOM
does the opposite.

**This is not the DOM, deliberately.** No `innerHTML`, no
`createElement`, no live collections. Adding markup means handing over
markup, which the host parses — and the node that comes back is how a
script goes on working with what it just added.

**Errors are exceptions.** A non-zero status becomes `throw new
Error(message)` with the host's own message, so a selector that will not
compile says where it gave up:

```
Error: expected a combinator, a comma or the end at character 12 of "picture > > img"
```

### The same thing elsewhere

A Lua or Python binding is this list of calls with different glue:
`page.select(...)` is `select` plus a table or list of wrappers, an
attribute is `attr_get` plus that language's string, and a status
becomes `error()` or a raised exception. Nothing in the table is
JavaScript-shaped, which is the point of it being flat, callback-free
and free of aggregates.

The sketch reads `context.build.outputs` to ask whether a derived file
was actually written. That is the useful shape: a pass asks the build
questions, and the answers are context lookups rather than a growing
set of host calls invented one question at a time. It needs the build
to publish what it wrote — see "What belongs in the context and is not
there yet".


## The context

The build context is not a JsonNode tree. It is an arena —
`ContextStore` over `arena_context_store` — and the reason it is an
arena is that **every read and write is attributed to a consumer**.
A loader writes under `@load <file>`, a page renders under
`@page <output>`, a step runs under `@step <module>`, and
`invalidatedBy` answers which consumers a set of writes made stale.
That is what makes a selective build selective.

The granularity is an edge, not a subtree: reading `site.name` records
a traversal of that one edge, and asking a container for its length or
its keys records a dependency on its whole edge set. A consumer that
reached a value by lookups has recorded every edge on the way, so
rebinding any of them invalidates it with no transitive walk.

**None of this reaches a script today, and the way it fails is worse
than not having it.** The script step does this:

```nim
let contextJson = state.context.toJson      # the whole root, materialized
let contextPtr = cast[pointer](contextJson)
let result = scriptRunner.eval(scriptContent, contextPtr)
state.context.applyScriptChanges(contextJson)
```

and it runs inside `track("@step " & stepLabel(step))`. So the walk that
materializes the tree is attributed to the step, and the step records a
read of *every node in the context*. The tracking is not switched off —
it is running, and producing the most pessimistic answer it can: any
change to any content file invalidates the script step, so a script
re-runs on every build no matter what it read. It pays a JsonNode per
node on the way in and a merge on the way out, for a script that
probably read four values.

So the arena has to extend across the ABI, and the shape it takes there
is the shape it already has: node handles and one call per step of a
path. Each maps onto the arena operation that records the right kind of
access, so tracking is not something the binding has to remember to do —
it is what the call *is*.

```
context.site.name       ->  ctx_get(root, "site")   records an edge
                            ctx_get(site, "name")   records an edge
                            ctx_str(name)           records a value read
```

A script that reads `site.name` becomes a consumer of `site.name`. Change
a blog post and it does not re-run; change the site title and it does.

### The lazy object, and the trap in it

A `NodeId` is a `uint32`, so the JS side can hold one in a number and
the context can be a lazy object: a `Proxy` whose `get` trap is
`ctx_get`, answering scalars as JS values and containers as another
`Proxy`. Nothing is materialized until something is asked for.

There is already a sketch of exactly this in `src/script/ducktape.nim`,
written against a hardcoded object. The engine supports it: Duktape
2.2.1 has `Proxy`, and `get`, `set` and `has` traps all fire.

**But `ownKeys` does not.** Probed rather than assumed: through a Proxy
in Duktape 2.2.1, `Object.keys` returns empty, `for (k in ctx)` yields
nothing and `JSON.stringify(ctx)` produces `{}`. No error, no warning —
the answer is silently wrong, which is the failure mode worth spending
effort to avoid.

So enumeration cannot be spelled the way JavaScript spells it. It is an
explicit call that goes to `ctx_len` / `ctx_key_at`:

```js
acc.keys(context.site).forEach(function (key) { ... });
acc.count(context.pages);
acc.toJson(context.site);        // a copy, and it says so
```

Which is honest in a second way: those are the three operations that
make a script depend on a container's whole edge set rather than on one
edge of it. A script author who can see that `acc.keys` is a different
kind of thing from a lookup has been told something true about what it
will cost them in rebuilds.

### What belongs in the context and is not there yet

A script should be able to ask the build what it built — which pages
were routed, which files were written, what a source path produced.
Today that lives on `State` (`source_files`, `routed_outputs`,
`rendered_outputs`, `removed_outputs`) and never reaches the context, so
a script cannot see it at all.

Publishing it — as `build.pages`, `build.outputs` and so on, written
under the step that produced it — costs nothing beyond the writes and
makes those questions ordinary context reads, answered by the same
lookups with the same invalidation. It also removes the need for the
`acc.exists` in the sketch above, which was an invented host call for a
question the context should already answer.


## What the Nim side has to grow

The API above asks for six things the document does not do yet. Five are
small; one is a real gap.

**`attr_set` on an attribute that is not there.** This is the gap. An
`Attr` today is a span into the source with an optional replacement, and
`serialize` splices the logged edits into the source — so a value can be
replaced or dropped, and nothing can be added. A script will want `loading="lazy"`
within the first hour.

The fix that keeps a token at 32 bytes: a per-part `added: seq[AddedAttr]`
of `(token index, name, value)`, and a bit on the token saying it has
some, each addition logged as an edit at the end of its tag, so `serialize`
pays nothing for the tokens that do not. Around
thirty lines, plus the same treatment in `find_attr` and `value_of` so
a set value reads back.

**`node_drop` with `ACC_DROP_SUBTREE`.** Dropping a token today drops
that token alone — an open tag goes and its contents stay, which is
almost never what a script means by "remove this element". Doing it
properly wants `subtree_end`, which is one of the three fields
`html-selectors.md` already costs out for Tier 2. Until then it is a
walk from the node to its matching close.

**`node_text` for an element.** Reading the characters of a text node is
free; the concatenated text of an element needs the same subtree bound.
Writing text needs an override on `Token`, which the type does not have
— a `string` field per token is 16 bytes on every token of every page,
so it belongs in a side table like the added attributes.

**The document has to survive the render step.** Post-processing today
would parse the rendered HTML, pass, and serialize; with several passes
and a script that is several parses of the same page. The document
belongs in the render state beside the rendered string, parsed once and
serialized once at write time.

**A process-wide selector intern table**, so `acc.select("picture >
img")` in a per-page script compiles on the first page and not on the
other two hundred.

**The runner ABI and loader** gain `acc_runner_bind` and
`acc_runner_eval`, and the engine instance stops being created and
destroyed per step. A runner that exports neither keeps working on the
old path.

**The context stops being materialized for scripts.** `toJson` on the
root and `applyScriptChanges` on the way back go away for runners on
the new ABI, replaced by the node calls. That is the change that makes
a script step a precise consumer instead of a consumer of everything,
and it is worth doing even if the HTML API never lands.

**The build publishes what it did** into the context, so a script can
ask. `source_files`, `routed_outputs` and `rendered_outputs` are on
`State` today and reach nothing.


## Where it runs in the build

A step module — `@postprocess` — with a script per step:

```yaml
- comment: "Modern image formats"
  module: "@postprocess"
  script: "pictures.js"
  glob: "**/*.html"
```

The step runs once per page that matches, with `call.document` bound to
that page's parsed document. The script mutates; the step serializes;
the writer writes. A script that wants to act on the site rather than on
a page is a separate step with no document bound, using `ctx_get`.

The ordering rule is the one the document model already gives: passes
compose in any order, because an insertion is document rather than text.
A script inserting a `srcset` and a later Nim pass hashing URLs do not
have to know about each other.


## Costs

Per page, for a script like the one above on a page with twenty images:

| | crossings |
|---|---|
| bind the document | 0 — it arrives in `acc_call` |
| compile the selector | 1, and it is a hash lookup after the first page |
| `select` | 1 |
| per match: `attr_get`, `insert`, `attr_set` | 3 × 20 = 60 |
| serialize | 1 by the host, not the script |

About sixty calls, none of which copies the page. The alternative worth
naming — handing the script the page as a string and taking a string
back — is two copies and a reparse per pass, and it throws away every
node identity the script had.


## Rejected

**Passing Nim objects, as `eval` does with `JsonNode`.** It is what
exists, it is why the current ABI only works for Nim runners built in
lockstep with acc, and extending it to documents would make that
permanent.

**The document as JSON, per page.** Trivially language agnostic and
wrong at every size: a 100KB page is a megabyte of JSON, the script
edits three nodes, and everything has to be parsed back. It also loses
byte-for-byte round-tripping, which is the property the whole token
array exists to provide.

**A callback-driven visitor** — the host walks, the script is called per
node. Fewer concepts, but it inverts control (a script cannot ask a
second question mid-walk), it is a crossing per token rather than per
match, and function pointers into a script engine are the hardest thing
in any FFI to get right.

**Declarative rules instead of a script** — a table of selector to
action in `acc.yaml`. It covers the first three passes anyone writes and
then stops: the picture pass needs a derived URL per format, and that is
code. Worth having *as well*, later, as a thin layer over this API.


## Rules for changing this

- `ACC_ABI_VERSION` rises when the meaning of anything changes. The
  runner checks it in `acc_runner_bind` and refuses politely.
- The host table grows only at the end, and `struct_size` says how far
  it goes. A runner built against an older header reads the prefix it
  knows and never past `struct_size`.
- Status codes and node kinds are appended, never renumbered.
- No tag or attribute enum value is ever an ABI value. They are
  alphabetical and they renumber whenever an element is added, so names
  cross the line and nothing else.
