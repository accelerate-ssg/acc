# HTML selectors

How a post-processing pass says which elements it is about, what the
implementation understands today, and what the parts it does not
understand would cost.

The companion to `src/accelerate/types/html/`: `document.nim` holds a rendered page
as a flat token array, `tags.nim` and `attrs.nim` are the vocabularies,
and `selector.nim` is this.


## Why selectors at all

A pass that wants "every `img` inside a `picture`" can walk the token
array itself — `find_tag` plus `has_ancestor` is four lines. The second
pass writes the same four lines. The fifth one writes them slightly
wrong, because by then the condition is "every `img` inside a `picture`
that is not inside a `noscript` and has a `src`", and that is no longer
four lines.

So the condition is written in the language everyone already knows, and
the matching is written once:

```nim
let hero = compile("picture > img[src]")     # once, at load

for img in doc.select(hero):                 # per page
  doc.insert_before(img, source_markup(doc, img))
```

A match is a `Node` — which part of the document holds the element, and
where in that part. It is not an index into one array, because a
document is a small forest: the page is part 0 and everything a pass
inserted is a part of its own. A `Node` stays good for the life of the
document, so a pass may hold one across any number of insertions.

What follows from that is the point of it: an element a pass inserted is
matched exactly like one the template wrote, `picture > source` included.
A part's roots know which element they stand under, so the combinators
walk out of a part and into the page without noticing the seam.

Selectors are also the natural place for a site to say what a pass
should act on, since a selector survives being written in `acc.yaml` and
a Nim closure does not.


## What it understands

Everything here is implemented, tested and final unless the CSS spec
says otherwise:

| Written | Means |
|---|---|
| `div` | elements of that type, name compared without regard to case |
| `*` | any element |
| `#hero` | `id` equal to `hero`, case sensitive |
| `.card` | `card` among the whitespace-separated words of `class` |
| `[href]` | the attribute is present |
| `[href=v]` | equal to `v` |
| `[rel~=v]` | `v` is one of the whitespace-separated words |
| `[lang\|=en]` | `en`, or `en` followed by a hyphen |
| `[href^=v]` `[href$=v]` `[href*=v]` | prefix, suffix, substring |
| `div.card[data-x]` | a compound: all of them, on one element |
| `a, b` | either |
| `a b` | `b` with `a` somewhere above it |
| `a > b` | `b` whose parent is `a` |
| `:not(a, .b)` | matches none of those compounds |

An attribute value may be quoted or bare: `[type=text]` and
`[type="text"]` are the same thing.

### Decisions inside that table

**A selector sees the document as it will be serialized.** A dropped
attribute does not match, and an attribute a pass has rewritten is
compared at its new value. The alternative — matching what the page said
before the pass touched it — means `select` and `serialize` disagree
about what the document contains, and every pass after the first has to
know which one it is talking to.

**A dropped element does not match, but its contents still do.** That
follows `serialize`, which skips the token and not the subtree.

**Names fold, values do not.** Element and attribute names are compared
case insensitively, the way HTML says; `id` and `class` values are
compared exactly, the way CSS says for standards-mode documents. The
selector's own side is folded at compile time, because `span_eq_ci`
folds the page's side alone.

**A missing value is the empty string.** `[disabled=""]` matches
`<input disabled>`, as it does in a browser.

**`data-` attributes are told apart by name.** `attr_of` resolves an
unknown `data-` attribute to `attrDataPrefix`, one kind for a whole
family, so a test carrying one of those kinds compares the name as
written too. Without that, `[data-turbo]` would match every `data-`
attribute on the page.

### What it rejects

`compile` raises `SelectorError` on anything it does not understand,
naming the selector and the character. That is deliberate: a selector
usually comes from configuration, and the failure worth having is a loud
one at load rather than a pass that quietly matches nothing for a month.


## How it performs

**Compiled once, run per page.** Parsing is the only part that
allocates. Matching allocates nothing at all: names and values are
compared where they sit, through `openArray[char]` over either the
source buffer or a value a pass wrote.

**A selector that cannot match reads no tokens.** Each complex selector
carries the tags and attributes the page must contain, and those are
tested against the document's own `tags_present` / `attrs_present` sets
before the scan starts. A pass about `<picture>` costs two bit tests on a
page that has none.

Those sets grow when a part is inserted, which is not an optimisation
detail but a correctness one: leave them alone and a selector for
`source` skips the page before reaching the sources another pass just
added.

**Right to left.** The rightmost compound is tested against the element
in hand, and only when it holds does anything walk leftwards through the
parent chain. Left to right would mean descending into subtrees that
were never going to match. This is what browsers do, for the same
reason.

**Document order is array order** while the page is the only part, which
is every page until a pass adds to one — `select` is then a linear scan
that allocates nothing. Once there are parts, order comes from `ordered`,
one recursive walk that both selecting and serializing read from. Two
definitions of document order is how a page comes out in an order
nothing matched in.

The cost of one element against one selector is: a byte compare for the
tag, one pass over that element's attribute slice per test, and — only
for a selector with combinators — a walk up the parent chain, which is
integer hops through one contiguous array.


## Tier 2: the parts that need more than the parser

Everything below is unimplemented. It is grouped by what it costs rather
than by what the spec calls it, because the cost is the whole question:
three of these need new state on a token, and the rest are parser work.

### The three fields

Sibling combinators and the structural pseudo-classes all need the same
thing — an element's place among its siblings — and the tokenizer
currently throws it away. Three `int32` on `Token` would keep it, per
part:

| Field | Means | Filled |
|---|---|---|
| `prev_sibling` | the previous element with the same parent, or -1 | while parsing, from a "last child seen" on each open-element stack frame |
| `child_index` | how many element siblings come before it | the same frame, as a counter |
| `subtree_end` | the token index its contents stop at | when the frame is popped |

All three fall out of the open-element stack the parser already keeps.
The stack frame grows from a single `int32` to a small object, and the
parser gains perhaps fifteen lines.

**The wrinkle worth knowing before you start.** `tokenize` pops to the
*matching* open tag, so one `</ul>` can discard several frames at once —
that is what keeps an unclosed `<li>` from desynchronising the stack.
Every frame discarded that way needs its `subtree_end` written on the way
out, not just the one that matched. Miss that and `:has()` silently
reads past the element it was asked about, on exactly the pages that
made the pop-to-match logic necessary in the first place.

Cost: twelve bytes per token. `tokenize` reserves `src.len div 24`
tokens, so a 100KB page goes from roughly 130KB of tokens to 180KB. One
page is held at a time.

**And the seam counts as siblings.** A part hung before an element
stands between that element and the one before it, so `+` and
`:nth-child` have to count across the boundary the way `parent_of`
already walks across it. Counting within a part alone would make an
inserted `<source>` the first child of the `<picture>` it was put in and
the sibling of nothing — right by the token array, wrong by the page. The
place to do it is `ordered`, which is the only thing that knows both.

### What each field buys

| Selector | Needs | Cost once it has it |
|---|---|---|
| `a + b` | `prev_sibling` | one hop |
| `a ~ b` | `prev_sibling` | a walk left along the siblings |
| `:first-child` | `child_index` | a comparison with 0 |
| `:last-child` | `prev_sibling` on the *next* sibling, or a `next_sibling` field | a comparison |
| `:nth-child(An+B)` | `child_index` | the modular arithmetic, and a parser for the `An+B` micro-syntax |
| `:only-child` | both of the above | two comparisons |
| `:has(...)` | `subtree_end` | a scan of one contiguous subtree, which is why `subtree_end` is worth having rather than re-deriving. Note an element's subtree may continue into a part hung inside it, so the scan is over `ordered`, not over one token array |
| `:is(...)`, `:where(...)` | nothing | a selector list inside a compound; `:not` already shows the shape. `:where` is `:is` without specificity, and specificity means nothing here |
| `:root` | nothing | the token whose parent is -1 |
| `:empty` | `subtree_end` | whether anything lies between |

`:is()` and `:where()` are the cheapest thing on this list and can be
had without touching the tokenizer at all — worth doing first if a pass
asks for them.

`:has()` is the expensive one to use, not to implement: it turns a
constant-time test into a subtree scan per candidate, so a selector like
`div:has(img)` on a page of nested `div`s does quadratic work. If it goes
in, it belongs behind the same "what must the page contain" bail-out as
everything else — `:has(img)` on a page with no `img` should cost
nothing.

### Ordering

`prev_sibling` and `child_index` pay for five selectors between them and
are the same fifteen lines of parser, so they go together. `subtree_end`
is separable and only earns its keep alongside `:has()` or `:empty()`.


## Tier 3: not planned

Not "hard" — just no payoff for a static site generator, and every one
of them is surface area in the parser:

- **Identifier escapes** (`.a\.b`, `#\3A x`). A class name with a colon
  in it is a Tailwind habit; if that ever matters it is a contained
  change to `parse_ident` alone.
- **Namespaces** (`svg|circle`). The tokenizer has no notion of a
  namespace, so this would be a lie rather than a feature.
- **The case-insensitivity flag** (`[type=text i]`). One flag on
  `AttrTest`, when something wants it.
- **`:nth-child(An+B of S)`**, `:nth-last-of-type` and the rest of the
  long tail of counting pseudo-classes.
- **State pseudo-classes** (`:hover`, `:checked`, `:visited`). These
  describe a browsing session, and a build has none.
- **Pseudo-elements** (`::before`). They select nothing that exists in
  the markup.
- **Specificity.** It orders competing declarations in a cascade. There
  is no cascade here; a pass either matches an element or does not.


## If you add to this

Two things keep the module honest, and both are cheap to preserve:

**A new syntax is a parser change and a matcher change, and they meet at
one type.** `AttrTest` and `Compound` are what the parser produces and
what the matcher consumes; anything that fits in those needs nothing
else.

**A new condition needs a line in the bail-out.** `parse_complex` ends by
collecting `needs_tags` and `needs_attrs` from the steps. A condition
that implies the page must contain something belongs there, or the
promise that an inapplicable pass costs nothing quietly stops being
true. Note that a negation implies nothing: `:not(.wide)` does not
require the page to have a `class` anywhere.
