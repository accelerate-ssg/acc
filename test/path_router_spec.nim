## Executable specification for the path router.
##
## These tests define the routing grammar and the rules below, so a change
## to how templates route starts here.
##
##   nim c -r -p:src --threads:on --mm:orc test/path_router_spec.nim
##
## It routes a JSON context through test/routing.nim, which reads each page's
## item and items back from the arena nodes the router gives it.
##
## GRAMMAR
##
##   binding := "{" [ "." ] [ collection ] [ filter ] [ selector ] "}"
##
##   .            resolve inside the enclosing scope; omitted means the root
##   collection   dotted path to a collection
##   filter       "(" attribute.path = $reference ")"
##   selector     "[" attribute.path [ "[]" ] "]"; omitted names by key or index
##   []           trailing, inside a selector: flatten an array attribute
##
## RULES
##
##   1. Literal path segments never change scope. Only a binding does.
##   2. Elements whose name collides merge onto one page. `items` accumulates,
##      `key` holds the shared name, `item` is set only when exactly one
##      element produced the page.
##   3. Comparison treats both sides as sets, scalars being one-element sets,
##      and matches on non-empty intersection.
##   4. The normalisation that builds a name is the same one that compares in a
##      filter, so a name and its filter can never disagree.
##   5. $key is always available. $parent is available only when the enclosing
##      segment produced exactly one element. In $parent.a.b the atom parent
##      steps out to the element that one was bound under, while there is one.
##   6. The engine that renders a template names its output, from the file name
##      as written and before any binding expands. Both built-in engines drop
##      their extension and keep a known output ending (`sitemap.xml.liquid`
##      builds `sitemap.xml`), adding `.html` otherwise. A value's dots are
##      never an ending.
##   7. A static template outside any dynamic directory takes the mapping at
##      its own path as item: each directory a key, then its output name less
##      the output's extension (`posts/terms.liquid` reads `posts.terms`).
##      Without a mapping there, item is the whole context.
##   8. Such a template whose output is named index, below the root, takes
##      the mapping entries of its directory's node as items, in key order,
##      without the entry under `index`.

import json, unittest

import accelerate/output_name
import ./routing

proc liquid_name(file_name: string): string {.nimcall, raises: [].} =
  output_name(file_name, ".liquid")


proc isUnset(node: JsonNode): bool =
  node.isNil or node.kind == JNull

proc count(node: JsonNode): int =
  ## len() dereferences nil, which would abort the run rather than fail a test.
  if node.isNil: -1
  else: node.len


suite "path router: collections and selectors":

  test "C1 root collection named by an attribute":
    let ctx = %* { "pages": [ { "name": "about" }, { "name": "contact" } ] }
    let results = ctx.calculate_render_state_items_for("{pages[name]}.mustache")

    check results.paths == @["about.html", "contact.html"]

    let about = results.byPath("about.html")
    check about.item{"name"}.getStr == "about"
    check about.items.count == 1

  test "C2 a literal directory does not change scope":
    let ctx = %* { "products": [ { "id": "a" }, { "id": "b" } ] }
    let results = ctx.calculate_render_state_items_for("products/{products[id]}.mustache")

    check results.paths == @["products/a.html", "products/b.html"]

  test "C3 an object collection with no selector is named by key":
    let ctx = %* { "products": { "widget": { "name": "Widget" } } }
    let results = ctx.calculate_render_state_items_for("products/{products}.mustache")

    check results.paths == @["products/widget.html"]

    let widget = results.byPath("products/widget.html")
    check widget.item{"name"}.getStr == "Widget"

  test "C4 an array collection with no selector is named by index":
    let ctx = %* { "products": [ { "name": "A" }, { "name": "B" } ] }
    let results = ctx.calculate_render_state_items_for("products/{products}.mustache")

    check results.paths == @["products/0.html", "products/1.html"]

  test "C5 a selector may be a deep attribute path":
    let ctx = %* { "products": [
      { "metadata": { "from_cms": { "Name": "Alpha" } } }
    ] }
    let results = ctx.calculate_render_state_items_for(
      "products/{products[metadata.from_cms.Name]}.mustache")

    check results.paths == @["products/Alpha.html"]

  test "C6 elements missing the selector attribute are skipped, not fatal":
    let ctx = %* { "products": [
      { "id": "a" },
      { "title": "this one has no id" }
    ] }
    let results = ctx.calculate_render_state_items_for("products/{products[id]}.mustache")

    check results.paths == @["products/a.html"]


suite "path router: scope and parent":

  test "C7 a dot prefix resolves inside the enclosing scope":
    let ctx = %* { "manufacturers": [
      { "path": "kubota",   "products": [ { "id": "m5-092" } ] },
      { "path": "junkkari", "products": [ { "id": "hj172g" } ] }
    ] }
    let results = ctx.calculate_render_state_items_for(
      "produkter/{manufacturers[path]}/{.products[id]}.mustache")

    check results.paths == @[
      "produkter/kubota/m5-092.html",
      "produkter/junkkari/hj172g.html"
    ]

    let m5 = results.byPath("produkter/kubota/m5-092.html")
    check m5.item{"id"}.getStr == "m5-092"

  test "C8 without a dot prefix the root collection is used, never the scope":
    # The manufacturer carries its own `products`, but the binding asks for the
    # root one. Resolution must not silently prefer the nearer collection.
    let ctx = %* {
      "manufacturers": [ { "path": "kubota", "products": [ { "id": "nested" } ] } ],
      "products": [ { "id": "root" } ]
    }
    let results = ctx.calculate_render_state_items_for(
      "produkter/{manufacturers[path]}/{products[id]}.mustache")

    check results.paths == @["produkter/kubota/root.html"]

  test "C9 a scope nests through every level":
    let ctx = %* { "regions": [
      { "slug": "nordic", "manufacturers": [
        { "path": "kubota", "products": [ { "id": "m5-092" } ] }
      ] }
    ] }
    let results = ctx.calculate_render_state_items_for(
      "{regions[slug]}/{.manufacturers[path]}/{.products[id]}.mustache")

    check results.paths == @["nordic/kubota/m5-092.html"]

    check results.byPath("nordic/kubota/m5-092.html").item == %* { "id": "m5-092" }

  test "C10 a literal template takes the enclosing scope as its item":
    let ctx = %* { "manufacturers": [
      { "path": "kubota", "name": "Kubota", "products": [ { "id": "m5-092" } ] }
    ] }
    let results = ctx.calculate_render_state_items_for(
      "produkter/{manufacturers[path]}/index.mustache")

    check results.paths == @["produkter/kubota/index.html"]

    let index = results.byPath("produkter/kubota/index.html")
    check index.item{"name"}.getStr == "Kubota"
    check index.item{"products"}.count == 1


suite "path router: filters and joins":

  test "C11 a filter joins a root collection against the parent key":
    let ctx = %* {
      "manufacturers": [ { "path": "junkkari" }, { "path": "kubota" } ],
      "products": [
        { "id": "hj172g", "manufacturer": [ "junkkari" ] },
        { "id": "m5-092", "manufacturer": [ "kubota" ] }
      ]
    }
    let results = ctx.calculate_render_state_items_for(
      "produkter/{manufacturers[path]}/{products(manufacturer = $key)[id]}.mustache")

    check results.paths == @[
      "produkter/junkkari/hj172g.html",
      "produkter/kubota/m5-092.html"
    ]

    let hj = results.byPath("produkter/junkkari/hj172g.html")
    check hj.item{"id"}.getStr == "hj172g"

  test "C12 a scalar foreign key matches exactly like a single element array":
    let ctx = %* {
      "manufacturers": [ { "path": "junkkari" } ],
      "products": [ { "id": "hj172g", "manufacturer": "junkkari" } ]
    }
    let results = ctx.calculate_render_state_items_for(
      "produkter/{manufacturers[path]}/{products(manufacturer = $key)[id]}.mustache")

    check results.paths == @["produkter/junkkari/hj172g.html"]

  test "C13 a filter may reference a field of the parent":
    let ctx = %* {
      "manufacturers": [ { "path": "junkkari", "name": "Junkkari" } ],
      "products": [ { "id": "hj172g", "brand": "Junkkari" } ]
    }
    let results = ctx.calculate_render_state_items_for(
      "produkter/{manufacturers[path]}/{products(brand = $parent.name)[id]}.mustache")

    check results.paths == @["produkter/junkkari/hj172g.html"]

  test "C14 a filter attribute may be a deep path":
    let ctx = %* {
      "manufacturers": [ { "path": "junkkari" } ],
      "products": [ { "id": "hj172g", "meta": { "brand": { "slug": "junkkari" } } } ]
    }
    let results = ctx.calculate_render_state_items_for(
      "produkter/{manufacturers[path]}/{products(meta.brand.slug = $key)[id]}.mustache")

    check results.paths == @["produkter/junkkari/hj172g.html"]

  test "C15 a filter that matches nothing yields no pages":
    let ctx = %* {
      "manufacturers": [ { "path": "junkkari" } ],
      "products": [ { "id": "orphan", "manufacturer": [ "nobody" ] } ]
    }
    let results = ctx.calculate_render_state_items_for(
      "produkter/{manufacturers[path]}/{products(manufacturer = $key)[id]}.mustache")

    check results.len == 0


suite "path router: merging and grouping":

  test "C16 colliding names merge onto one page":
    let ctx = %* { "products": [
      { "id": "a", "manufacturer": [ "junkkari" ] },
      { "id": "b", "manufacturer": [ "junkkari" ] },
      { "id": "c", "manufacturer": [ "kubota" ] }
    ] }
    let results = ctx.calculate_render_state_items_for(
      "produkter/{products[manufacturer]}.mustache")

    check results.paths == @["produkter/junkkari.html", "produkter/kubota.html"]

    let junkkari = results.byPath("produkter/junkkari.html")
    check junkkari.items.count == 2
    # item is set only when exactly one element produced the page, so that its
    # type does not change as data grows.
    check junkkari.item.isUnset

    let kubota = results.byPath("produkter/kubota.html")
    check kubota.items.count == 1
    check kubota.item{"id"}.getStr == "c"

  test "C17 a trailing [] flattens an array attribute":
    let ctx = %* { "products": [
      { "id": "a", "types": [ "redskap", "traktor" ] },
      { "id": "b", "types": [ "redskap" ] }
    ] }
    let results = ctx.calculate_render_state_items_for(
      "produkter/{products[types[]]}.mustache")

    check results.paths.len == 2
    check "produkter/redskap.html" in results.paths
    check "produkter/traktor.html" in results.paths

    let redskap = results.byPath("produkter/redskap.html")
    check redskap.items.count == 2

    let traktor = results.byPath("produkter/traktor.html")
    check traktor.items.count == 1

  test "C18 a product appears under every type it belongs to":
    let ctx = %* { "products": [
      { "id": "a", "types": [ "redskap", "traktor" ] },
      { "id": "b", "types": [ "redskap" ] }
    ] }
    let results = ctx.calculate_render_state_items_for(
      "produkter/{products[types[]]}/{products(types = $key)[id]}.mustache")

    check results.paths.len == 3
    check "produkter/redskap/a.html" in results.paths
    check "produkter/traktor/a.html" in results.paths
    check "produkter/redskap/b.html" in results.paths
    check "produkter/traktor/b.html" notin results.paths

  test "C19 a dot with only a selector iterates the enclosing group":
    let ctx = %* { "products": [
      { "id": "a", "types": [ "redskap" ] },
      { "id": "b", "types": [ "redskap" ] }
    ] }
    let results = ctx.calculate_render_state_items_for(
      "produkter/{products[types[]]}/{.[id]}.mustache")

    check results.paths == @["produkter/redskap/a.html", "produkter/redskap/b.html"]

  test "C20 $parent after a merged segment is a template error":
    let ctx = %* { "products": [
      { "id": "a", "types": [ "redskap" ] },
      { "id": "b", "types": [ "redskap" ] }
    ] }

    # Two products merged onto the redskap page, so there is no single parent
    # to read a field from. Unioning their fields would silently widen the
    # filter, so this must fail loudly instead.
    expect ValueError:
      discard ctx.calculate_render_state_items_for(
        "produkter/{products[types[]]}/{products(id = $parent.id)[id]}.mustache")


suite "path router: $parent":

  test "P1 inside a nested binding $parent is the enclosing element":
    let ctx = %* { "manufacturers": [
      { "path": "kubota", "products": [
        { "id": "m5-092", "maker": "kubota" },
        { "id": "stray", "maker": "junkkari" }
      ] }
    ] }
    let results = ctx.calculate_render_state_items_for(
      "produkter/{manufacturers[path]}/{.products(maker = $parent.path)[id]}.mustache")

    check results.paths == @["produkter/kubota/m5-092.html"]

  test "P2 $parent.parent walks up one more bound element":
    let ctx = %* { "regions": [
      { "slug": "nordic", "manufacturers": [
        { "path": "kubota", "products": [
          { "id": "m5-092", "region": "nordic" },
          { "id": "stray", "region": "baltic" }
        ] }
      ] }
    ] }
    let results = ctx.calculate_render_state_items_for(
      "{regions[slug]}/{.manufacturers[path]}/" &
      "{.products(region = $parent.parent.slug)[id]}.mustache")

    check results.paths == @["nordic/kubota/m5-092.html"]

  test "P3 the atom parent shadows an attribute of that name while there is an enclosing element":
    let ctx = %* { "regions": [
      { "slug": "nordic", "manufacturers": [
        { "path": "kubota", "parent": { "slug": "decoy" }, "products": [
          { "id": "m5-092", "region": "nordic" },
          { "id": "stray", "region": "decoy" }
        ] }
      ] }
    ] }
    let results = ctx.calculate_render_state_items_for(
      "{regions[slug]}/{.manufacturers[path]}/" &
      "{.products(region = $parent.parent.slug)[id]}.mustache")

    check results.paths == @["nordic/kubota/m5-092.html"]

  test "P4 with no enclosing element parent is the attribute":
    let ctx = %* {
      "manufacturers": [ { "path": "kubota", "parent": { "slug": "group" } } ],
      "products": [ { "id": "m5-092", "owner": "group" }, { "id": "stray", "owner": "kubota" } ]
    }
    let results = ctx.calculate_render_state_items_for(
      "{manufacturers[path]}/{products(owner = $parent.parent.slug)[id]}.mustache")

    check results.paths == @["kubota/m5-092.html"]

  test "P5 the chain starts again after a segment that merged several elements":
    # Below the merged redskap page, {.[id]} binds one product, which has no
    # enclosing element to walk to: parent is that product's own attribute.
    let ctx = %* {
      "products": [
        { "id": "a", "types": [ "redskap" ], "parent": { "tag": "x" } },
        { "id": "b", "types": [ "redskap" ], "parent": { "tag": "y" } }
      ],
      "notes": [ { "id": "n1", "tag": "x" }, { "id": "n2", "tag": "y" } ]
    }
    let results = ctx.calculate_render_state_items_for(
      "{products[types[]]}/{.[id]}/{notes(tag = $parent.parent.tag)[id]}.mustache")

    check results.paths == @["redskap/a/n1.html", "redskap/b/n2.html"]

  test "P6 $parent in a top-level binding is an error":
    let ctx = %* { "products": [ { "id": "a" } ] }
    expect ValueError:
      discard ctx.calculate_render_state_items_for(
        "{products(id = $parent.id)[id]}.mustache")

  test "P7 a $parent path that is not there matches nothing":
    let ctx = %* {
      "manufacturers": [ { "path": "kubota" } ],
      "products": [ { "id": "a", "maker": "kubota" } ]
    }
    for reference in ["$parent.missing", "$parent.path.deeper", "$parent.parent.path"]:
      let results = ctx.calculate_render_state_items_for(
        "{manufacturers[path]}/{products(maker = " & reference & ")[id]}.mustache")
      check results.len == 0


suite "path router: normalisation":

  test "C21 names are stripped and filters compare the stripped form":
    let ctx = %* {
      "manufacturers": [ { "path": "  junkkari  " } ],
      "products": [ { "id": "hj172g", "manufacturer": [ "junkkari" ] } ]
    }
    let results = ctx.calculate_render_state_items_for(
      "produkter/{manufacturers[path]}/{products(manufacturer = $key)[id]}.mustache")

    # If naming stripped but comparison did not, this would produce an empty
    # produkter/junkkari/ directory and no warning.
    check results.paths == @["produkter/junkkari/hj172g.html"]

  test "C22 numbers and strings compare by their string form":
    let ctx = %* {
      "manufacturers": [ { "path": 1 } ],
      "products": [ { "id": "hj172g", "manufacturer": "1" } ]
    }
    let results = ctx.calculate_render_state_items_for(
      "produkter/{manufacturers[path]}/{products(manufacturer = $key)[id]}.mustache")

    check results.paths == @["produkter/1/hj172g.html"]

  test "C23 an empty or missing name skips the element":
    let ctx = %* { "products": [
      { "id": "a" },
      { "id": "" },
      { "id": nil }
    ] }
    let results = ctx.calculate_render_state_items_for("products/{products[id]}.mustache")

    check results.paths == @["products/a.html"]

  test "C24 a data value containing braces is inert":
    # Resolved values are data. The template is parsed once and then expanded,
    # so a value like this can never be re-parsed as a binding.
    let ctx = %* { "manufacturers": [ { "path": "{manufacturers[path]}" } ] }
    let results = ctx.calculate_render_state_items_for(
      "produkter/{manufacturers[path]}/index.mustache")

    check results.paths == @["produkter/{manufacturers[path]}/index.html"]

  test "C25 a data value containing parentheses is inert":
    let ctx = %* { "manufacturers": [
      { "path": "kubota (premium)", "products": [ { "id": "m5-092" } ] }
    ] }
    let results = ctx.calculate_render_state_items_for(
      "produkter/{manufacturers[path]}/{.products[id]}.mustache")

    check results.paths == @["produkter/kubota (premium)/m5-092.html"]


suite "path router: static templates":

  test "C26 a static template takes the content at its own path as item":
    let ctx = %* { "about": { "name": "About Us" } }
    let results = ctx.calculate_render_state_items_for("about.mustache")

    check results.paths == @["about.html"]

    let about = results.byPath("about.html")
    check about.item == %* { "name": "About Us" }
    check about.items.count == 0

  test "C26b with no content at its path, it takes the root context as item":
    let ctx = %* { "site": { "name": "Shop" } }
    let about = ctx.calculate_render_state_items_for("about.mustache").byPath("about.html")

    check about.item == ctx
    check about.items.count == 0

  test "C26c a list at its path is not its content":
    # A blog.yaml that is a list, beside blog.liquid.
    let ctx = %* { "blog": [ { "title": "a" } ] }
    let blog = ctx.calculate_render_state_items_for("blog.liquid",
      output_name = liquid_name).byPath("blog.html")

    check blog.item == ctx

  test "C26d each directory is a key":
    let ctx = %* { "brands": { "terms": { "title": "Terms" } }, "terms": { "title": "Other" } }
    let terms = ctx.calculate_render_state_items_for("brands/terms.liquid",
      output_name = liquid_name).byPath("brands/terms.html")

    check terms.item == %* { "title": "Terms" }

  test "C26e a dashed name is one key":
    let ctx = %* { "products": { "return-policy": { "title": "Returns" } } }
    let page = ctx.calculate_render_state_items_for("products/return-policy.liquid",
      output_name = liquid_name).byPath("products/return-policy.html")

    check page.item == %* { "title": "Returns" }

  test "C26f only the output's extension goes, so a dotted name is one key":
    let ctx = %* { "version-1.2": { "title": "1.2" }, "version-1": { "title": "1" } }
    let page = ctx.calculate_render_state_items_for("version-1.2.liquid",
      output_name = liquid_name).byPath("version-1.2.html")

    check page.item == %* { "title": "1.2" }

  test "C26g a template that names its output's extension reads the same key":
    let ctx = %* { "products": { "terms": { "title": "Terms" } } }
    for file in ["products/terms.liquid", "products/terms.html.liquid"]:
      let page = ctx.calculate_render_state_items_for(file,
        output_name = liquid_name).byPath("products/terms.html")
      check page.item == %* { "title": "Terms" }

  test "C27 a static template under literal directories keeps them in the path":
    let ctx = %* { "about": { "name": "About Us" } }
    let results = ctx.calculate_render_state_items_for("a/b/c/about.mustache")

    check results.paths == @["a/b/c/about.html"]
    # a.b.c.about is not there, so the whole context.
    check results.byPath("a/b/c/about.html").item == ctx

  test "C29 an index page lists its directory's entries as items, by key":
    let ctx = %* { "posts": {
      "index": { "title": "All posts" },
      "second": { "title": "B" },
      "first": { "title": "A" },
      "count": 2,
      "tags": [ "x" ]
    } }
    let index = ctx.calculate_render_state_items_for("posts/index.liquid",
      output_name = liquid_name).byPath("posts/index.html")

    # Its own content is the entry under index, which is not one of the items;
    # neither are the entries that are not mappings.
    check index.item == %* { "title": "All posts" }
    check index.items == %* [ { "title": "A" }, { "title": "B" } ]

  test "C29b an index page without an index entry still lists the entries":
    let ctx = %* { "posts": { "first": { "title": "A" } } }
    let index = ctx.calculate_render_state_items_for("posts/index.liquid",
      output_name = liquid_name).byPath("posts/index.html")

    check index.item == ctx
    check index.items == %* [ { "title": "A" } ]

  test "C29c an index page over a list or nothing has no items":
    for ctx in [%* { "posts": [ { "title": "A" } ] }, %* {}]:
      let index = ctx.calculate_render_state_items_for("posts/index.liquid",
        output_name = liquid_name).byPath("posts/index.html")
      check index.items.count == 0
      check index.item == ctx

  test "C29d the root index has its own content but no items":
    let ctx = %* { "index": { "title": "Home" }, "about": { "title": "About" } }
    let index = ctx.calculate_render_state_items_for("index.liquid",
      output_name = liquid_name).byPath("index.html")

    check index.item == %* { "title": "Home" }
    check index.items.count == 0

  test "C29e only an index lists its directory":
    let ctx = %* { "posts": { "first": { "title": "A" } } }
    let page = ctx.calculate_render_state_items_for("posts/archive.liquid",
      output_name = liquid_name).byPath("posts/archive.html")

    check page.items.count == 0

  test "C29f a static template in a grouped directory keeps its group":
    let ctx = %* {
      "products": [
        { "id": "a", "category": "tools" },
        { "id": "b", "category": "tools" }
      ],
      "tools": { "index": { "title": "not this" } }
    }
    let index = ctx.calculate_render_state_items_for("{products[category]}/index.liquid",
      output_name = liquid_name).byPath("tools/index.html")

    check index.items == %* [ { "id": "a", "category": "tools" }, { "id": "b", "category": "tools" } ]
    check index.item == index.items
    check not index.content.active

  test "C28 an unknown collection yields no pages and does not raise":
    let ctx = %* { "other": [ { "id": "a" } ] }
    let results = ctx.calculate_render_state_items_for("products/{products[id]}.mustache")

    check results.len == 0


suite "path router: output names":

  test "N1 a plain template builds html":
    let results = (%* {}).calculate_render_state_items_for("about.liquid",
      output_name = liquid_name)
    check results.paths == @["about.html"]

  test "N2 an html ending before the engine's is kept, not doubled":
    let results = (%* {}).calculate_render_state_items_for("om-oss/about.html.liquid",
      output_name = liquid_name)
    check results.paths == @["om-oss/about.html"]

  test "N3 a known ending names a non-html output":
    let results = (%* {}).calculate_render_state_items_for("sitemap.xml.liquid",
      output_name = liquid_name)
    check results.paths == @["sitemap.xml"]

  test "N4 a value with a dot in it is not an ending":
    let ctx = %* { "posts": [ { "slug": "leaving-node.js" }, { "slug": "feed.xml" } ] }
    let results = ctx.calculate_render_state_items_for("{posts[slug]}.liquid",
      output_name = liquid_name)
    check results.paths == @["leaving-node.js.html", "feed.xml.html"]

  test "N5 an ending after a binding is kept":
    let ctx = %* { "posts": [ { "slug": "a" } ] }
    let results = ctx.calculate_render_state_items_for("feeds/{posts[slug]}.json.liquid",
      output_name = liquid_name)
    check results.paths == @["feeds/a.json"]

  test "N6 a literal name's unknown ending gets html":
    let results = (%* {}).calculate_render_state_items_for("version-1.2.liquid",
      output_name = liquid_name)
    check results.paths == @["version-1.2.html"]
