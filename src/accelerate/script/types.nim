## What acc and its script engine agree on.
##
## The engine knows JavaScript and nothing about HTML; the document knows
## HTML and nothing about JavaScript. This is all that passes between
## them, so either side can be replaced without the other noticing.

import std/json

type
  ScriptError* = object of CatchableError
    ## Anything that goes wrong in a script: a syntax error, an exception
    ## it let out, a pass with no function to call. `msg` names the script.
    stacktrace*: string

  NodeHandle* = int64
    ## An element of the page. Always below 2^53, so it is exact as a
    ## JavaScript number, and good for as long as the page is.

const NoNode* = NodeHandle(-1)

type
  StateNode* = uint32
    ## An object or array in the site's state.

  StateKind* = enum
    skMissing   ## not there: `undefined` to a script
    skNull, skBool, skInt, skFloat, skString
    skArray, skObject

  StateValue* = object
    case kind*: StateKind
    of skMissing, skNull: discard
    of skBool: flag*: bool
    of skInt: whole*: int64
    of skFloat: number*: float64
    of skString: text*: string
    of skArray, skObject: node*: StateNode

  StateHost* = ref object
    ## The site's state, read a step at a time: `context.site.name` is a
    ## `get` of "site" and a `get` of "name" on what came back. Every call
    ## is recorded as a read by whoever is running, a script working on a
    ## page, and that record is what renders the page again when the value
    ## changes. So an engine may keep what it has read for as long as one
    ## `Pass.run` and no longer: a value carried over to the next page is a
    ## read that page never recorded.
    root*: proc (): StateNode
    get*: proc (node: StateNode, key: string): StateValue
      ## Of an object. A key that is not there is recorded too, so the
      ## page is rendered again once it appears.
    at*: proc (node: StateNode, index: int): StateValue
      ## Of an array; missing when out of range.
    len*: proc (node: StateNode): int
      ## These two record a read of the whole set of keys or elements.
    keys*: proc (node: StateNode): seq[string]
    write*: proc (changes: JsonNode)
      ## Merge an object of changed top-level keys, each with its whole new
      ## value. Nil where state is read-only, which it is for a pass.

type
  PageHost* = ref object
    ## The page a pass works on. One host serves a whole step: what it
    ## points at changes between calls, never during one.
    ##
    ## Any of these may raise a CatchableError (a selector that does not
    ## compile, say), which the engine turns into a JavaScript exception.
    select*: proc (selector: string): seq[NodeHandle]
      ## Every match, in document order.
    matches*: proc (node: NodeHandle, selector: string): bool
    parent*: proc (node: NodeHandle): NodeHandle
      ## The element around it, or NoNode.
    name*: proc (node: NodeHandle): string
      ## The element's name as written.
    get_attribute*: proc (node: NodeHandle, name: string,
                          value: var string): bool
      ## False when the attribute is not there. One with no value is
      ## there, and empty.
    set_attribute*: proc (node: NodeHandle, name, value: string)
      ## `value` is the plain text; the host escapes it.
    remove_attribute*: proc (node: NodeHandle, name: string)
    insert_before*, insert_after*: proc (node: NodeHandle, markup: string)
      ## Beside the element: after means after its end tag.

  PageInfo* = object
    path*: string      ## the URL it is served at, as `page.path` in templates
    output*: string    ## where it is written, relative to the destination
    options*: JsonNode ## the step's `options`, or nil
    context*: StateHost ## the site's state, or nil
