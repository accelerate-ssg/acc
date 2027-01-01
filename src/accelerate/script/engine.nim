## The embedded JavaScript engine: QuickJS-ng, compiled into acc.
##
## A pass is an ES module whose default export is called once per page:
##
##   export default function (page) {
##     for (const img of page.select("img:not([loading])"))
##       img.setAttr("loading", "lazy");
##   }
##
## Nothing is built per page but the elements a pass selects. The `page`
## object is made once and its methods ask the engine which page it is on,
## and an element is a native object holding the host's handle, with its
## methods on the prototype. An element also carries the number of the call
## it was made in: a pass that keeps one for a later page gets an error when
## it uses it, where a handle alone would address whatever sits at the same
## place in the new page.
##
## Passes and `script:` steps share a runtime and nothing else. A script
## gets a global scope of its own, and the functions that reach the file
## system and the shell exist only there.

import std/[json, math, os, sets, strutils, tables]

import quickjs
import ../logger
import ../run_command
import ./types
export types

when defined(windows):
  # The engine lets a script use 1 MB of stack before it calls it too much
  # recursion. The 2 MB a Windows program gets leaves too little for acc.
  {.passL: "-Wl,--stack,8388608".}

type
  Rejection = object
    ## A promise that was rejected with nobody listening, so far.
    promise, reason: JSValue

  PassState = ref object
    path: string
    function: JSValue
    options_source: JsonNode ## what `options` was made from
    options: JSValue

  ScriptEngine* = ref object
    runtime: ptr JSRuntime      ## nil once closed
    pass_context: ptr JSContext ## nil until a pass is loaded
    element_class: JSClassID
    page: JSValue
    passes: seq[PassState]
    rejections: seq[Rejection]
    defect: ref Exception
      ## A bug in the host, raised again once the engine is out of the way.

    # What the running pass works on. The host is nil between calls.
    host: PageHost
    info: PageInfo
    current: PassState
    call: int64
    running: bool

    # The site's state, as it is read by the running pass or script. All of
    # it is dropped when that ends: see StateHost.
    state: StateHost
    state_class: JSClassID
    state_root: JSValue  ## undefined until `context` is used
    replacement: JSValue ## what a script assigned to `context` itself
    changed_keys: HashSet[string] ## of the root
    commands: CommandSetup ## for what a script runs, reads and writes
    changes_files*: bool
      ## A script has written a file or run a command, which can do that.
    exact: Table[(StateNode, string), JsonNode]
      ## Numbers JavaScript cannot tell from others, to be written unchanged.

    # Kept between calls, so that passing a string to the host allocates
    # nothing once they have grown.
    first, second: string

  Pass* = ref object
    engine: ScriptEngine
    state: PassState

  Element = object
    ## What a JavaScript element object points at.
    node: NodeHandle
    call: int64

  StateRecord = object
    ## What the handler of a proxy for a part of the state points at.
    node: StateNode
    call: int64
    length: int64 ## elements that are still the host's, once counted
    is_array, is_root: bool
    counted: bool ## the length or the keys are known
    dirty: bool   ## the script changed something directly in it

const
  MaxDepth = 500
    ## How deeply nested a value may be when it comes back from a script.
    ## Anything deeper almost certainly contains itself.
  MaxSafe = 9007199254740991 ## 2^53 - 1
  NoDefault = "a pass needs a default export that is a function: " &
    "export default function (page) { ... }"

# ─── Strings and errors ──────────────────────────────────────────────

proc new_string(ctx: ptr JSContext, s: string): JSValue {.raises: [].} =
  let data = if s.len > 0: unsafeAddr s[0] else: nil
  JS_NewStringLen(ctx, data, s.len.csize_t)

proc copy_string(ctx: ptr JSContext, value: JSValue,
                 into: var string): bool {.raises: [].} =
  ## False when the value cannot be made a string, which leaves a
  ## JavaScript exception pending.
  var len: csize_t
  let chars = JS_ToCStringLen(ctx, addr len, value)
  if chars == nil:
    return false
  into.setLen(len.int)
  if len > 0:
    copyMem(addr into[0], chars, len)
  JS_FreeCString(ctx, chars)
  true

proc drop_exception(ctx: ptr JSContext) {.raises: [].} =
  JS_FreeValue(ctx, JS_GetException(ctx))

proc string_or(ctx: ptr JSContext, value: JSValue,
               fallback: string): string {.raises: [].} =
  if not ctx.copy_string(value, result):
    ctx.drop_exception()
    result = fallback

proc stack_of(ctx: ptr JSContext, thrown: JSValue): string {.raises: [].} =
  if not JS_IsError(thrown):
    return
  let stack = JS_GetPropertyStr(ctx, thrown, "stack")
  if JS_IsException(stack):
    ctx.drop_exception()
  elif JS_IsString(stack):
    result = ctx.string_or(stack, "").strip(leading = false)
  JS_FreeValue(ctx, stack)

proc script_error(path, message: string, stacktrace = ""): ref ScriptError =
  result = newException(ScriptError, path & ": " & message)
  result.stacktrace = if stacktrace == "": "    at " & path else: stacktrace

proc error_from(ctx: ptr JSContext, path: string,
                thrown: JSValue): ref ScriptError =
  ## Takes `thrown`.
  result = script_error(path, ctx.string_or(thrown, "unknown error"),
                        ctx.stack_of(thrown))
  JS_FreeValue(ctx, thrown)

proc pending_error(ctx: ptr JSContext, path: string): ref ScriptError =
  error_from(ctx, path, JS_GetException(ctx))

proc throw(ctx: ptr JSContext, message: string): JSValue {.raises: [].} =
  ## An ordinary Error, which a script can catch.
  let error = JS_NewError(ctx)
  if JS_IsException(error):
    return error
  discard JS_DefinePropertyValueStr(ctx, error, "message",
                                    ctx.new_string(message),
                                    JS_PROP_C_W_E xor 4) # not enumerable
  JS_Throw(ctx, error)

proc engine_of(ctx: ptr JSContext): ScriptEngine {.inline, raises: [].} =
  cast[ScriptEngine](JS_GetContextOpaque(ctx))

template guarded(ctx: ptr JSContext, body: untyped): JSValue =
  ## Runs the host's side of a call. What it raises becomes a JavaScript
  ## exception here, since nothing may be raised through the engine's own
  ## frames. A Defect is a bug in acc and not the script's to handle, so it
  ## also ends the pass when control is back in Nim.
  var value: JSValue
  try:
    value = body
  except CatchableError as e:
    value = ctx.throw(e.msg)
  except Exception as e:
    ctx.engine_of.defect = e
    value = ctx.throw(e.msg)
  value

proc string_argument(ctx: ptr JSContext, value: JSValue, what: string,
                     into: var string): bool {.raises: [].} =
  ## Reads an argument that has to be a string. A missing one, or a null,
  ## would otherwise become the text "undefined" and end up in a page.
  if not JS_IsString(value):
    discard ctx.throw(what & " must be a string")
    return false
  ctx.copy_string(value, into)

# ─── The page and its elements ───────────────────────────────────────

proc new_element(ctx: ptr JSContext, engine: ScriptEngine,
                 node: NodeHandle): JSValue {.raises: [].} =
  result = JS_NewObjectClass(ctx, engine.element_class)
  if JS_IsException(result):
    return
  let element = cast[ptr Element](js_malloc(ctx, sizeof(Element).csize_t))
  if element == nil:
    JS_FreeValue(ctx, result)
    return JS_EXCEPTION
  element.node = node
  element.call = engine.call
  discard JS_SetOpaque(result, element)

proc free_opaque(rt: ptr JSRuntime, value: JSValue) {.cdecl, raises: [].} =
  var class: JSClassID
  js_free_rt(rt, JS_GetAnyOpaque(value, addr class))

proc page_engine(ctx: ptr JSContext): ScriptEngine {.raises: [].} =
  ## The engine, when there is a page to work on. Otherwise nil, with an
  ## exception pending.
  result = ctx.engine_of
  if result.host == nil:
    discard ctx.throw("there is no page here: page and its elements can " &
                      "only be used while a pass is called for a page")
    result = nil

proc element_of(ctx: ptr JSContext, engine: ScriptEngine,
                this: JSValue): ptr Element {.raises: [].} =
  ## Nil, with an exception pending, unless `this` is an element of the
  ## page being worked on.
  result = cast[ptr Element](JS_GetOpaque(this, engine.element_class))
  if result == nil:
    discard ctx.throw("this method was called on something that is not " &
                      "an element")
  elif engine.host == nil or result.call != engine.call:
    discard ctx.throw("this element belongs to an earlier page: select it " &
                      "again for the page the pass is called with")
    result = nil

template with_element(ctx: ptr JSContext, this: JSValue,
                      body: untyped): untyped =
  ## Binds `engine`, `host` and `node` for a method of an element.
  let engine {.inject, cursor.} = ctx.engine_of
  let element = ctx.element_of(engine, this)
  if element == nil:
    return JS_EXCEPTION
  let host {.inject, cursor.} = engine.host
  let node {.inject, used.} = element.node
  body

proc page_select(ctx: ptr JSContext, this: JSValue, argc: cint,
                 argv: JSArguments): JSValue {.cdecl, raises: [].} =
  let engine = ctx.page_engine
  if engine == nil or
      not ctx.string_argument(argv[0], "the selector", engine.first):
    return JS_EXCEPTION
  guarded(ctx):
    let nodes = engine.host.select(engine.first)
    var elements = newSeq[JSValue](nodes.len)
    var made = 0
    while made < nodes.len:
      elements[made] = ctx.new_element(engine, nodes[made])
      if JS_IsException(elements[made]):
        break
      inc made
    if made < nodes.len:
      for i in 0 ..< made:
        JS_FreeValue(ctx, elements[i])
      JS_EXCEPTION
    else:
      JS_NewArrayFrom(ctx, made.cint,
                      if made > 0: addr elements[0] else: nil)

proc page_select_first(ctx: ptr JSContext, this: JSValue, argc: cint,
                       argv: JSArguments): JSValue {.cdecl, raises: [].} =
  let engine = ctx.page_engine
  if engine == nil or
      not ctx.string_argument(argv[0], "the selector", engine.first):
    return JS_EXCEPTION
  guarded(ctx):
    let nodes = engine.host.select(engine.first)
    if nodes.len > 0: ctx.new_element(engine, nodes[0])
    else: JS_NULL

proc page_path(ctx: ptr JSContext, this: JSValue, argc: cint,
               argv: JSArguments): JSValue {.cdecl, raises: [].} =
  let engine = ctx.page_engine
  if engine == nil: JS_EXCEPTION
  else: ctx.new_string(engine.info.path)

proc page_output(ctx: ptr JSContext, this: JSValue, argc: cint,
                 argv: JSArguments): JSValue {.cdecl, raises: [].} =
  let engine = ctx.page_engine
  if engine == nil: JS_EXCEPTION
  else: ctx.new_string(engine.info.output)

proc element_name(ctx: ptr JSContext, this: JSValue, argc: cint,
                  argv: JSArguments): JSValue {.cdecl, raises: [].} =
  with_element(ctx, this):
    guarded(ctx): ctx.new_string(host.name(node))

proc element_attr(ctx: ptr JSContext, this: JSValue, argc: cint,
                  argv: JSArguments): JSValue {.cdecl, raises: [].} =
  with_element(ctx, this):
    if not ctx.string_argument(argv[0], "the attribute name", engine.first):
      return JS_EXCEPTION
    guarded(ctx):
      engine.second.setLen(0)
      if host.get_attribute(node, engine.first, engine.second):
        ctx.new_string(engine.second)
      else:
        JS_NULL

proc element_set_attr(ctx: ptr JSContext, this: JSValue, argc: cint,
                      argv: JSArguments): JSValue {.cdecl, raises: [].} =
  with_element(ctx, this):
    if not ctx.string_argument(argv[0], "the attribute name", engine.first):
      return JS_EXCEPTION
    let value = argv[1]
    if not (JS_IsString(value) or JS_IsNumber(value) or JS_IsBool(value)):
      return ctx.throw("the attribute value must be a string, a number or " &
                       "a boolean")
    if not ctx.copy_string(value, engine.second):
      return JS_EXCEPTION
    guarded(ctx):
      host.set_attribute(node, engine.first, engine.second)
      JS_UNDEFINED

proc element_remove_attr(ctx: ptr JSContext, this: JSValue, argc: cint,
                         argv: JSArguments): JSValue {.cdecl, raises: [].} =
  with_element(ctx, this):
    if not ctx.string_argument(argv[0], "the attribute name", engine.first):
      return JS_EXCEPTION
    guarded(ctx):
      host.remove_attribute(node, engine.first)
      JS_UNDEFINED

proc element_matches(ctx: ptr JSContext, this: JSValue, argc: cint,
                     argv: JSArguments): JSValue {.cdecl, raises: [].} =
  with_element(ctx, this):
    if not ctx.string_argument(argv[0], "the selector", engine.first):
      return JS_EXCEPTION
    guarded(ctx): JS_NewBool(ctx, host.matches(node, engine.first))

proc element_parent(ctx: ptr JSContext, this: JSValue, argc: cint,
                    argv: JSArguments): JSValue {.cdecl, raises: [].} =
  with_element(ctx, this):
    guarded(ctx):
      let parent = host.parent(node)
      if parent == NoNode: JS_NULL
      else: ctx.new_element(engine, parent)

proc element_before(ctx: ptr JSContext, this: JSValue, argc: cint,
                    argv: JSArguments): JSValue {.cdecl, raises: [].} =
  with_element(ctx, this):
    if not ctx.string_argument(argv[0], "the markup", engine.first):
      return JS_EXCEPTION
    guarded(ctx):
      host.insert_before(node, engine.first)
      JS_UNDEFINED

proc element_after(ctx: ptr JSContext, this: JSValue, argc: cint,
                   argv: JSArguments): JSValue {.cdecl, raises: [].} =
  with_element(ctx, this):
    if not ctx.string_argument(argv[0], "the markup", engine.first):
      return JS_EXCEPTION
    guarded(ctx):
      host.insert_after(node, engine.first)
      JS_UNDEFINED

# ─── The site's state ────────────────────────────────────────────────
#
# `context` is a Proxy, as is every object and array read from it. A Proxy
# because only that is an array to Array.isArray, JSON.stringify and concat
# without being one. Its target is an ordinary object or array that fills up
# with what has been read, so a value is asked for once and the target is the
# cache. Its handler is a native object holding a StateRecord, with the traps
# on the prototype.
#
# The attributes of a property in the target say what is known about it. The
# target is never seen by a script, so they are free to mean this:

const
  Loaded = JS_PROP_C_W_E
  Missing = JS_PROP_CONFIGURABLE or JS_PROP_WRITABLE
    ## Asked for and not there, or deleted by the script.
  Unread = JS_PROP_CONFIGURABLE
    ## A key that is there, whose value has not been asked for.
  ReadOnly = "the site's state cannot be changed here: only a script: step " &
    "may do that"

proc type_error(ctx: ptr JSContext, message: string): JSValue {.raises: [].} =
  JS_ThrowTypeError(ctx, "%s", message.cstring)

proc new_state(ctx: ptr JSContext, engine: ScriptEngine, node: StateNode,
               is_array: bool): JSValue {.raises: [].} =
  let handler = JS_NewObjectClass(ctx, engine.state_class)
  if JS_IsException(handler):
    return handler
  let record = cast[ptr StateRecord](
    js_malloc(ctx, sizeof(StateRecord).csize_t))
  if record == nil:
    JS_FreeValue(ctx, handler)
    return JS_EXCEPTION
  record[] = StateRecord(node: node, call: engine.call, is_array: is_array)
  discard JS_SetOpaque(handler, record)
  let target = if is_array: JS_NewArrayFrom(ctx, 0, nil) else: JS_NewObject(ctx)
  result = JS_NewProxy(ctx, target, handler)
  JS_FreeValue(ctx, target)
  JS_FreeValue(ctx, handler)

proc to_js(ctx: ptr JSContext, engine: ScriptEngine,
           value: StateValue): JSValue {.raises: [].} =
  case value.kind
  of skMissing: JS_UNDEFINED
  of skNull: JS_NULL
  of skBool: JS_NewBool(ctx, value.flag)
  of skInt: JS_NewInt64(ctx, value.whole)
  of skFloat: JS_NewFloat64(ctx, value.number)
  of skString: ctx.new_string(value.text)
  of skArray, skObject:
    ctx.new_state(engine, value.node, value.kind == skArray)

proc state_of(ctx: ptr JSContext, engine: ScriptEngine,
              handler: JSValue): ptr StateRecord {.raises: [].} =
  ## Nil, with an exception pending, for what an earlier page left behind.
  result = cast[ptr StateRecord](JS_GetOpaque(handler, engine.state_class))
  if result == nil or engine.state == nil or result.call != engine.call:
    discard ctx.throw("this part of context was read for an earlier page: " &
                      "read it again from context")
    result = nil

proc record_behind(ctx: ptr JSContext, engine: ScriptEngine,
                   value: JSValue): ptr StateRecord {.raises: [].} =
  ## The record of a value that is part of the state, or nil. Good for as
  ## long as the value is.
  if not JS_IsProxy(value):
    return nil
  let handler = JS_GetProxyHandler(ctx, value)
  result = cast[ptr StateRecord](JS_GetOpaque(handler, engine.state_class))
  JS_FreeValue(ctx, handler)

proc array_index(ctx: ptr JSContext, engine: ScriptEngine,
                 key: JSValue): int64 {.raises: [].} =
  ## The element a key names, or -1. Leaves the key itself in `first`.
  result = -1
  if not ctx.copy_string(key, engine.first):
    ctx.drop_exception()
    return
  let text {.cursor.} = engine.first
  if text.len notin 1 .. 10 or (text[0] == '0' and text.len > 1):
    return
  var index = 0'i64
  for c in text:
    if c notin {'0' .. '9'}: return
    index = index * 10 + (c.ord - '0'.ord)
  if index < 0xFFFFFFFF: result = index

proc known(ctx: ptr JSContext, record: ptr StateRecord, target: JSValue,
           atom: JSAtom, index: int64, value: var JSValue): cint {.raises: [].} =
  ## Loaded, Missing or Unread. `value` is set, and owned, when Loaded.
  var property: JSPropertyDescriptor
  if JS_GetOwnProperty(ctx, addr property, target, atom) > 0:
    if property.flags == Loaded:
      value = property.value
    else:
      JS_FreeValue(ctx, property.value)
    property.flags
  elif record.counted and (not record.is_array or index >= record.length):
    Missing
  else:
    Unread

proc define(ctx: ptr JSContext, target: JSValue, atom: JSAtom, value: JSValue,
            state: cint) {.raises: [].} =
  ## Takes `value`.
  discard JS_DefinePropertyValue(ctx, target, atom, value, state)

proc read(ctx: ptr JSContext, engine: ScriptEngine, record: ptr StateRecord,
          target: JSValue, atom: JSAtom, index: int64,
          found: var bool): JSValue =
  ## One key or element, from the target or else from the host. The name of
  ## a key is expected in `first`. `index` is for an array only.
  result = JS_UNDEFINED
  let state = ctx.known(record, target, atom, index, result)
  found = state == Loaded
  if state != Unread:
    return
  let value = if record.is_array: engine.state.at(record.node, index.int)
              else: engine.state.get(record.node, engine.first)
  found = value.kind != skMissing
  result = ctx.to_js(engine, value)
  if JS_IsException(result):
    return
  ctx.define(target, atom, JS_DupValue(ctx, result),
             if found: Loaded else: Missing)
  # JavaScript has one number type. What it cannot hold is remembered, so
  # that a value the script only passes on is written as it was.
  if engine.state.write != nil:
    let key = if record.is_array: $index else: engine.first
    if value.kind == skFloat and value.number == value.number.trunc:
      engine.exact[(record.node, key)] = newJFloat(value.number)
    elif value.kind == skInt and value.whole notin -MaxSafe .. MaxSafe:
      engine.exact[(record.node, key)] = newJInt(value.whole)

iterator own_names(ctx: ptr JSContext, target: JSValue, flags: cint): JSAtom =
  var names: ptr UncheckedArray[JSPropertyEnum]
  var count: uint32
  if JS_GetOwnPropertyNames(ctx, addr names, addr count, target,
                            JS_GPN_STRING_MASK or flags) == 0:
    defer: JS_FreePropertyEnum(ctx, names, count)
    for i in 0 ..< count.int:
      yield names[i].atom

proc atom_name(ctx: ptr JSContext, atom: JSAtom): string {.raises: [].} =
  let name = JS_AtomToString(ctx, atom)
  discard ctx.copy_string(name, result)
  JS_FreeValue(ctx, name)

proc count(ctx: ptr JSContext, engine: ScriptEngine, record: ptr StateRecord,
           target: JSValue) =
  ## Learn how long an array is, or which keys an object has. Only what
  ## cannot be answered without goes through here: the host records it as a
  ## read of the whole collection.
  if record.counted:
    return
  if record.is_array:
    record.length = engine.state.len(record.node)
    discard JS_SetLength(ctx, target, record.length)
  else:
    let keys = engine.state.keys(record.node)
    # What is there already goes back in the host's order, and what a script
    # added comes last.
    var before: OrderedTable[string, (cint, JSValue)]
    for atom in ctx.own_names(target, 0):
      var value = JS_UNDEFINED
      let state = ctx.known(record, target, atom, 0, value)
      before[ctx.atom_name(atom)] = (state, value)
    for name in before.keys:
      let atom = JS_NewAtomLen(ctx, name.cstring, name.len.csize_t)
      discard JS_DeleteProperty(ctx, target, atom, 0)
      JS_FreeAtom(ctx, atom)
    template put(name: string, state: cint, value: JSValue) =
      let atom = JS_NewAtomLen(ctx, name.cstring, name.len.csize_t)
      ctx.define(target, atom, value, state)
      JS_FreeAtom(ctx, atom)
    for key in keys:
      var entry = (Unread, JS_UNDEFINED)
      discard before.pop(key, entry)
      put(key, entry[0], entry[1])
    for name, entry in before:
      if entry[0] == Loaded: put(name, entry[0], entry[1])
  record.counted = true

template with_state(ctx: ptr JSContext, handler: JSValue,
                    body: untyped): untyped =
  ## Binds `engine` and `record` for a trap.
  let engine {.inject, cursor.} = ctx.engine_of
  let record {.inject.} = ctx.state_of(engine, handler)
  if record == nil:
    return JS_EXCEPTION
  guarded(ctx): body

template with_atom(ctx: ptr JSContext, key: JSValue, body: untyped): untyped =
  let atom {.inject.} = JS_ValueToAtom(ctx, key)
  defer: JS_FreeAtom(ctx, atom)
  body

proc get_state(ctx: ptr JSContext, engine: ScriptEngine,
               record: ptr StateRecord, target, key: JSValue): JSValue =
  ctx.with_atom(key):
    if JS_IsSymbol(key):
      return JS_GetProperty(ctx, target, atom)
    let index = ctx.array_index(engine, key)
    if record.is_array and index < 0:
      # `length`, or a method of every array.
      if engine.first == "length":
        ctx.count(engine, record, target)
      return JS_GetProperty(ctx, target, atom)
    var found: bool
    result = ctx.read(engine, record, target, atom, index, found)
    if not found and not record.is_array:
      # `toString` and the rest of what every object has.
      let prototype = JS_GetPrototype(ctx, target)
      result = JS_GetProperty(ctx, prototype, atom)
      JS_FreeValue(ctx, prototype)

proc state_get(ctx: ptr JSContext, this: JSValue, argc: cint,
               argv: JSArguments): JSValue {.cdecl, raises: [].} =
  with_state(ctx, this):
    ctx.get_state(engine, record, argv[0], argv[1])

proc has_own(ctx: ptr JSContext, engine: ScriptEngine,
             record: ptr StateRecord, target: JSValue, atom: JSAtom,
             index: int64): bool =
  ## Reads the value unless the keys are known already.
  var value = JS_UNDEFINED
  let state = ctx.known(record, target, atom, index, value)
  JS_FreeValue(ctx, value)
  if state != Unread or record.counted:
    return state != Missing
  JS_FreeValue(ctx, ctx.read(engine, record, target, atom, index, result))

proc has_state(ctx: ptr JSContext, engine: ScriptEngine,
               record: ptr StateRecord, target, key: JSValue): bool =
  ctx.with_atom(key):
    if JS_IsSymbol(key):
      return JS_HasProperty(ctx, target, atom) > 0
    let index = ctx.array_index(engine, key)
    if record.is_array and index < 0:
      return JS_HasProperty(ctx, target, atom) > 0
    if ctx.has_own(engine, record, target, atom, index):
      return true
    let prototype = JS_GetPrototype(ctx, target)
    result = JS_HasProperty(ctx, prototype, atom) > 0
    JS_FreeValue(ctx, prototype)

proc state_has(ctx: ptr JSContext, this: JSValue, argc: cint,
               argv: JSArguments): JSValue {.cdecl, raises: [].} =
  with_state(ctx, this):
    JS_NewBool(ctx, ctx.has_state(engine, record, argv[0], argv[1]))

proc length_of(ctx: ptr JSContext, target: JSValue): int64 {.raises: [].} =
  discard JS_GetLength(ctx, target, addr result)

proc state_keys(ctx: ptr JSContext, this: JSValue, argc: cint,
                argv: JSArguments): JSValue {.cdecl, raises: [].} =
  with_state(ctx, this):
    let target = argv[0]
    ctx.count(engine, record, target)
    var names: seq[JSValue]
    template add_name(atom: JSAtom, at: int64) =
      var value = JS_UNDEFINED
      if ctx.known(record, target, atom, at, value) != Missing:
        names.add JS_AtomToString(ctx, atom)
      JS_FreeValue(ctx, value)
    if record.is_array:
      for i in 0 ..< ctx.length_of(target):
        let atom = JS_NewAtomUInt32(ctx, i.uint32)
        add_name(atom, i)
        JS_FreeAtom(ctx, atom)
      names.add ctx.new_string("length")
    else:
      for atom in ctx.own_names(target, 0):
        add_name(atom, 0)
    JS_NewArrayFrom(ctx, names.len.cint,
                    if names.len > 0: addr names[0] else: nil)

proc describe_state(ctx: ptr JSContext, engine: ScriptEngine,
                    record: ptr StateRecord,
                    target, key: JSValue): JSValue =
  ## A property descriptor. Object.keys asks for one per key only to see
  ## that it is enumerable, and that must not be recorded as a read of every
  ## value. So when the keys are known and the value is not, the value in the
  ## descriptor is undefined. Only a script that reads descriptors itself can
  ## tell: everything else that wants the value goes on to read the property.
  ## (A getter would say it better, but QuickJS drops one given by a proxy.)
  if JS_IsSymbol(key):
    return JS_UNDEFINED
  ctx.with_atom(key):
    let index = ctx.array_index(engine, key)
    let is_length = record.is_array and index < 0
    var value = JS_UNDEFINED
    if is_length:
      if engine.first != "length":
        return JS_UNDEFINED
      ctx.count(engine, record, target)
      value = JS_NewInt64(ctx, ctx.length_of(target))
    else:
      if not ctx.has_own(engine, record, target, atom, index):
        return JS_UNDEFINED
      discard ctx.known(record, target, atom, index, value)
    result = JS_NewObject(ctx)
    discard JS_SetPropertyStr(ctx, result, "value", value)
    discard JS_SetPropertyStr(ctx, result, "writable", JS_NewBool(ctx, true))
    for name in [cstring"enumerable", "configurable"]:
      discard JS_SetPropertyStr(ctx, result, name,
                                JS_NewBool(ctx, not is_length))

proc state_descriptor(ctx: ptr JSContext, this: JSValue, argc: cint,
                      argv: JSArguments): JSValue {.cdecl, raises: [].} =
  with_state(ctx, this):
    ctx.describe_state(engine, record, argv[0], argv[1])

proc mark_changed(engine: ScriptEngine, record: ptr StateRecord) =
  record.dirty = true
  if record.is_root:
    engine.changed_keys.incl engine.first

proc assign(ctx: ptr JSContext, engine: ScriptEngine, record: ptr StateRecord,
            target, key, value: JSValue): JSValue =
  ## A write stays in the target, where the script reads it back. What has
  ## changed is worked out from the records when the script has ended.
  if engine.state.write == nil:
    return ctx.type_error(ReadOnly)
  if JS_IsSymbol(key):
    return ctx.type_error("a key in context must be a string")
  let index = ctx.array_index(engine, key)
  ctx.with_atom(key):
    if record.is_array:
      let is_length = engine.first == "length"
      if index < 0 and not is_length:
        return ctx.type_error("an array in context can only hold elements")
      ctx.count(engine, record, target)
      if is_length:
        let before = ctx.length_of(target)
        # Converts and checks the value as for any array.
        if JS_SetProperty(ctx, target, atom, JS_DupValue(ctx, value)) < 0:
          return JS_EXCEPTION
        let now = ctx.length_of(target)
        record.length = min(record.length, now)
        if now != before: record.dirty = true
        return JS_NewBool(ctx, true)
    var current = JS_UNDEFINED
    let same = ctx.known(record, target, atom, index, current) == Loaded and
               JS_IsSameValue(ctx, current, value)
    JS_FreeValue(ctx, current)
    if not same:
      ctx.define(target, atom, JS_DupValue(ctx, value), Loaded)
      engine.mark_changed(record)
    JS_NewBool(ctx, true)

proc state_set(ctx: ptr JSContext, this: JSValue, argc: cint,
               argv: JSArguments): JSValue {.cdecl, raises: [].} =
  with_state(ctx, this):
    ctx.assign(engine, record, argv[0], argv[1], argv[2])

proc state_define(ctx: ptr JSContext, this: JSValue, argc: cint,
                  argv: JSArguments): JSValue {.cdecl, raises: [].} =
  with_state(ctx, this):
    let getter = JS_GetPropertyStr(ctx, argv[2], "get")
    let setter = JS_GetPropertyStr(ctx, argv[2], "set")
    let plain = JS_IsUndefined(getter) and JS_IsUndefined(setter)
    JS_FreeValue(ctx, getter)
    JS_FreeValue(ctx, setter)
    if engine.state.write != nil and not plain:
      ctx.type_error("context can only hold values, not getters and setters")
    else:
      let value = JS_GetPropertyStr(ctx, argv[2], "value")
      let answer = ctx.assign(engine, record, argv[0], argv[1], value)
      JS_FreeValue(ctx, value)
      answer

proc delete_state(ctx: ptr JSContext, engine: ScriptEngine,
                  record: ptr StateRecord, target, key: JSValue): JSValue =
  if engine.state.write == nil:
    return ctx.type_error(ReadOnly)
  result = JS_NewBool(ctx, true)
  if JS_IsSymbol(key):
    return
  let index = ctx.array_index(engine, key)
  if record.is_array:
    if index < 0:
      return JS_NewBool(ctx, engine.first != "length")
    ctx.count(engine, record, target)
    if index >= ctx.length_of(target):
      return
  ctx.with_atom(key):
    var current = JS_UNDEFINED
    let state = ctx.known(record, target, atom, index, current)
    JS_FreeValue(ctx, current)
    if state != Missing:
      ctx.define(target, atom, JS_UNDEFINED, Missing)
      engine.mark_changed(record)

proc state_delete(ctx: ptr JSContext, this: JSValue, argc: cint,
                  argv: JSArguments): JSValue {.cdecl, raises: [].} =
  with_state(ctx, this):
    ctx.delete_state(engine, record, argv[0], argv[1])

proc state_refuse(ctx: ptr JSContext, this: JSValue, argc: cint,
                  argv: JSArguments): JSValue {.cdecl, raises: [].} =
  ctx.type_error("context cannot be frozen, sealed or given a prototype")

proc context_get(ctx: ptr JSContext, this: JSValue, argc: cint,
                 argv: JSArguments): JSValue {.cdecl, raises: [].} =
  let engine = ctx.engine_of
  if engine.state == nil:
    return ctx.throw(
      if engine.running: "there is no context here"
      else: "there is no page here: context can only be read while a pass " &
            "is called for a page")
  if not JS_IsUndefined(engine.replacement):
    return JS_DupValue(ctx, engine.replacement)
  if JS_IsUndefined(engine.state_root):
    let root = guarded(ctx):
      ctx.new_state(engine, engine.state.root(), is_array = false)
    if JS_IsException(root):
      return root
    ctx.record_behind(engine, root).is_root = true
    engine.state_root = root
  JS_DupValue(ctx, engine.state_root)

proc context_set(ctx: ptr JSContext, this: JSValue, argc: cint,
                 argv: JSArguments): JSValue {.cdecl, raises: [].} =
  let engine = ctx.engine_of
  if engine.state == nil or engine.state.write == nil:
    return ctx.type_error(ReadOnly)
  if not JS_IsObject(argv[0]) or JS_IsFunction(ctx, argv[0]):
    return ctx.type_error("context must be an object")
  JS_FreeValue(ctx, engine.replacement)
  engine.replacement =
    if JS_IsStrictEqual(ctx, argv[0], engine.state_root): JS_UNDEFINED
    else: JS_DupValue(ctx, argv[0])
  JS_UNDEFINED

proc is_changed(ctx: ptr JSContext, engine: ScriptEngine,
                value: JSValue): bool =
  ## Whether the script changed anything in a part of the state. Only what
  ## it has read can be, so this asks the host for nothing. What it put there
  ## itself is always in something marked as changed.
  let record = ctx.record_behind(engine, value)
  if record == nil:
    return false
  if record.dirty:
    return true
  let target = JS_GetProxyTarget(ctx, value)
  defer: JS_FreeValue(ctx, target)
  for atom in ctx.own_names(target, JS_GPN_ENUM_ONLY):
    let item = JS_GetProperty(ctx, target, atom)
    defer: JS_FreeValue(ctx, item)
    if ctx.is_changed(engine, item):
      return true

# ─── JSON in and out ─────────────────────────────────────────────────

proc to_js(ctx: ptr JSContext, node: JsonNode,
           frozen = false): JSValue {.raises: [].} =
  ## An exception value when the engine runs out of memory.
  if node == nil:
    return JS_NULL
  case node.kind
  of JNull: result = JS_NULL
  of JBool: result = JS_NewBool(ctx, node.bval)
  of JInt: result = JS_NewInt64(ctx, node.num)
  of JFloat: result = JS_NewFloat64(ctx, node.fnum)
  of JString: result = ctx.new_string(node.str)
  of JArray:
    var items = newSeq[JSValue](node.elems.len)
    for i in 0 ..< items.len:
      items[i] = ctx.to_js(node.elems[i], frozen)
    result = JS_NewArrayFrom(ctx, items.len.cint,
                             if items.len > 0: addr items[0] else: nil)
  of JObject:
    result = JS_NewObject(ctx)
    if JS_IsException(result):
      return
    for key, item in node.fields:
      # Defined rather than set, or a key named __proto__ would replace the
      # object's prototype.
      let atom = JS_NewAtomLen(ctx, key.cstring, key.len.csize_t)
      discard JS_DefinePropertyValue(ctx, result, atom,
                                     ctx.to_js(item, frozen), JS_PROP_C_W_E)
      JS_FreeAtom(ctx, atom)
  if frozen and JS_IsObject(result):
    discard JS_FreezeObject(ctx, result)

proc state_to_json(ctx: ptr JSContext, value: JSValue, path: string,
                   depth: int): JsonNode

proc from_js(ctx: ptr JSContext, value: JSValue, path: string,
             original: JsonNode = nil, depth = 0): JsonNode =
  ## What JSON.stringify would make of a value, except that a property
  ## without a JSON form is null instead of left out. `original` is the
  ## number this was read as, if JavaScript cannot tell it from another.
  if JS_IsString(value):
    var text: string
    if not ctx.copy_string(value, text):
      raise ctx.pending_error(path)
    newJString(text)
  elif JS_IsBool(value):
    newJBool(JS_ToBool(ctx, value) != 0)
  elif JS_IsNumber(value):
    var number: cdouble
    discard JS_ToFloat64(ctx, addr number, value)
    if original != nil and original.kind == JInt and
        original.num.float == number:
      newJInt(original.num)
    elif original != nil and original.kind == JFloat and
        original.fnum == number:
      newJFloat(number)
    elif number.classify in {fcNan, fcInf, fcNegInf}:
      newJNull()
    elif number == number.trunc and number.abs < 9.2e18:
      newJInt(number.BiggestInt)
    else:
      newJFloat(number)
  elif JS_IsBigInt(value):
    let digits = ctx.string_or(value, "")
    try: newJInt(digits.parseBiggestInt)
    except ValueError: newJString(digits)
  elif not JS_IsObject(value) or JS_IsFunction(ctx, value):
    newJNull()
  elif depth > MaxDepth:
    raise script_error(path, "a value is nested more than " & $MaxDepth &
                       " levels deep, or contains itself")
  elif ctx.record_behind(ctx.engine_of, value) != nil:
    ctx.state_to_json(value, path, depth)
  elif JS_IsArray(value):
    var len: int64
    if JS_GetLength(ctx, value, addr len) < 0:
      raise ctx.pending_error(path)
    let elements = newJArray()
    for i in 0 ..< len:
      let item = JS_GetPropertyInt64(ctx, value, i)
      if JS_IsException(item):
        raise ctx.pending_error(path)
      defer: JS_FreeValue(ctx, item)
      elements.add ctx.from_js(item, path, nil, depth + 1)
    elements
  else:
    # A Date, or anything else that says what its JSON is.
    let to_json = JS_GetPropertyStr(ctx, value, "toJSON")
    if JS_IsException(to_json):
      raise ctx.pending_error(path)
    defer: JS_FreeValue(ctx, to_json)
    if JS_IsFunction(ctx, to_json):
      let replaced = JS_Call(ctx, to_json, value, 0, nil)
      if JS_IsException(replaced):
        raise ctx.pending_error(path)
      defer: JS_FreeValue(ctx, replaced)
      return ctx.from_js(replaced, path, nil, depth + 1)

    var names: ptr UncheckedArray[JSPropertyEnum]
    var count: uint32
    if JS_GetOwnPropertyNames(ctx, addr names, addr count, value,
                              JS_GPN_STRING_MASK or JS_GPN_ENUM_ONLY) < 0:
      raise ctx.pending_error(path)
    defer: JS_FreePropertyEnum(ctx, names, count)
    let fields = newJObject()
    for i in 0 ..< count.int:
      let item = JS_GetProperty(ctx, value, names[i].atom)
      if JS_IsException(item):
        raise ctx.pending_error(path)
      defer: JS_FreeValue(ctx, item)
      fields[ctx.atom_name(names[i].atom)] =
        ctx.from_js(item, path, nil, depth + 1)
    fields

proc state_to_json(ctx: ptr JSContext, value: JSValue, path: string,
                   depth: int): JsonNode =
  ## A part of the state, all of it: what has not been read is read now.
  let engine = ctx.engine_of
  let record = ctx.record_behind(engine, value)
  let target = JS_GetProxyTarget(ctx, value)
  defer: JS_FreeValue(ctx, target)
  ctx.count(engine, record, target)

  proc item(atom: JSAtom, index: int64, name: string): JsonNode =
    ## Nil for what is not there.
    engine.first = name
    var found: bool
    let item = ctx.read(engine, record, target, atom, index, found)
    if JS_IsException(item):
      raise ctx.pending_error(path)
    defer: JS_FreeValue(ctx, item)
    if found:
      result = ctx.from_js(item, path,
                           engine.exact.getOrDefault((record.node, name)),
                           depth + 1)

  if record.is_array:
    result = newJArray()
    for i in 0 ..< ctx.length_of(target):
      let atom = JS_NewAtomUInt32(ctx, i.uint32)
      defer: JS_FreeAtom(ctx, atom)
      let element = item(atom, i, $i)
      result.add(if element == nil: newJNull() else: element)
  else:
    result = newJObject()
    for atom in ctx.own_names(target, 0):
      let name = ctx.atom_name(atom)
      let field = item(atom, 0, name)
      if field != nil: result[name] = field

proc changes(ctx: ptr JSContext, engine: ScriptEngine,
             path: string): JsonNode =
  ## Every top-level key the script changed, with its whole new value.
  result = newJObject()
  let replaced = not JS_IsUndefined(engine.replacement)
  if not replaced and JS_IsUndefined(engine.state_root):
    return
  var root = JS_UNDEFINED
  if not JS_IsUndefined(engine.state_root):
    root = JS_GetProxyTarget(ctx, engine.state_root)
  defer: JS_FreeValue(ctx, root)

  for atom in ctx.own_names(if replaced: engine.replacement else: root,
                            JS_GPN_ENUM_ONLY):
    let value = JS_GetProperty(
      ctx, if replaced: engine.replacement else: root, atom)
    if JS_IsException(value):
      raise ctx.pending_error(path)
    defer: JS_FreeValue(ctx, value)
    let key = ctx.atom_name(atom)
    var changed = key in engine.changed_keys or ctx.is_changed(engine, value)
    if replaced and not changed:
      # The new object may have been made from the old one.
      var before: JSPropertyDescriptor
      changed = JS_IsUndefined(root) or
        JS_GetOwnProperty(ctx, addr before, root, atom) <= 0
      if not changed:
        changed = before.flags != Loaded or
          not JS_IsSameValue(ctx, before.value, value)
        JS_FreeValue(ctx, before.value)
    if changed:
      result[key] = ctx.from_js(value, path)

proc page_options(ctx: ptr JSContext, this: JSValue, argc: cint,
                  argv: JSArguments): JSValue {.cdecl, raises: [].} =
  ## The same for every page of a step, so it is converted once and frozen:
  ## a change one page made would otherwise be there for the next.
  let engine = ctx.page_engine
  if engine == nil:
    return JS_EXCEPTION
  let pass = engine.current
  let source = engine.info.options
  if JS_IsUndefined(pass.options) or
      cast[pointer](pass.options_source) != cast[pointer](source):
    let options = if source == nil:
                    let empty = JS_NewObject(ctx)
                    discard JS_FreezeObject(ctx, empty)
                    empty
                  else:
                    ctx.to_js(source, frozen = true)
    if JS_IsException(options):
      return options
    JS_FreeValue(ctx, pass.options)
    pass.options = options
    pass.options_source = source
  JS_DupValue(ctx, pass.options)

# ─── console ─────────────────────────────────────────────────────────

proc describe(ctx: ptr JSContext, value: JSValue): string {.raises: [].} =
  ## An error with its stack, any other object as JSON, the rest as text.
  if JS_IsError(value):
    result = ctx.string_or(value, "unknown error")
    let stack = ctx.stack_of(value)
    if stack != "":
      result.add "\n" & stack
  elif JS_IsObject(value) and not JS_IsFunction(ctx, value):
    let json = JS_JSONStringify(ctx, value, JS_UNDEFINED, JS_UNDEFINED)
    if JS_IsException(json):
      ctx.drop_exception()
    if JS_IsString(json): result = ctx.string_or(json, "")
    else: result = ctx.string_or(value, "[object]")
    JS_FreeValue(ctx, json)
  else:
    # A symbol is the one value that refuses to be made text.
    result = ctx.string_or(value, "[symbol]")

proc message(ctx: ptr JSContext, argc: cint,
             argv: JSArguments): string {.raises: [].} =
  for i in 0 ..< argc:
    if i > 0: result.add ' '
    result.add ctx.describe(argv[i])

proc console_log(ctx: ptr JSContext, this: JSValue, argc: cint,
                 argv: JSArguments): JSValue {.cdecl, raises: [].} =
  guarded(ctx):
    info "", line = ctx.message(argc, argv), {source: "console"}
    JS_UNDEFINED

proc console_warn(ctx: ptr JSContext, this: JSValue, argc: cint,
                  argv: JSArguments): JSValue {.cdecl, raises: [].} =
  guarded(ctx):
    warn "", line = ctx.message(argc, argv), {source: "console"}
    JS_UNDEFINED

proc console_error(ctx: ptr JSContext, this: JSValue, argc: cint,
                   argv: JSArguments): JSValue {.cdecl, raises: [].} =
  guarded(ctx):
    error "", line = ctx.message(argc, argv), {source: "console"}
    JS_UNDEFINED

# ─── What only a script: step may do ─────────────────────────────────

proc read_file(ctx: ptr JSContext, this: JSValue, argc: cint,
               argv: JSArguments): JSValue {.cdecl, raises: [].} =
  var path: string
  if not ctx.string_argument(argv[0], "the path", path):
    return JS_EXCEPTION
  guarded(ctx):
    ctx.new_string(readFile(ctx.engine_of.commands.resolve(path)))

proc write_file(ctx: ptr JSContext, this: JSValue, argc: cint,
                argv: JSArguments): JSValue {.cdecl, raises: [].} =
  var path, content: string
  if not ctx.string_argument(argv[0], "the path", path) or
      not ctx.string_argument(argv[1], "the content", content):
    return JS_EXCEPTION
  guarded(ctx):
    ctx.engine_of.changes_files = true
    let path = ctx.engine_of.commands.resolve(path)
    let dir = path.parentDir
    if dir != "":
      createDir(dir)
    writeFile(path, content)
    JS_NewBool(ctx, true)

proc exec(ctx: ptr JSContext, this: JSValue, argc: cint,
          argv: JSArguments): JSValue {.cdecl, raises: [].} =
  var command: string
  if not ctx.string_argument(argv[0], "the command", command):
    return JS_EXCEPTION
  guarded(ctx):
    ctx.engine_of.changes_files = true
    JS_NewInt32(ctx, run_command(command, ctx.engine_of.commands).int32)

proc exec_output(ctx: ptr JSContext, this: JSValue, argc: cint,
                 argv: JSArguments): JSValue {.cdecl, raises: [].} =
  var command: string
  if not ctx.string_argument(argv[0], "the command", command):
    return JS_EXCEPTION
  guarded(ctx):
    ctx.engine_of.changes_files = true
    let (output, exit_code) = command_output(command, ctx.engine_of.commands)
    let answer = JS_NewObject(ctx)
    discard JS_SetPropertyStr(ctx, answer, "output", ctx.new_string(output))
    discard JS_SetPropertyStr(ctx, answer, "exitCode",
                              JS_NewInt32(ctx, exit_code.int32))
    answer

# ─── The engine ──────────────────────────────────────────────────────

proc add_function(ctx: ptr JSContext, target: JSValue, name: cstring,
                  function: JSCFunction, length: cint) =
  discard JS_SetPropertyStr(ctx, target, name,
                            JS_NewCFunction(ctx, function, name, length))

proc add_getter(ctx: ptr JSContext, target: JSValue, name: cstring,
                function: JSCFunction) =
  let atom = JS_NewAtomLen(ctx, name, name.len.csize_t)
  discard JS_DefinePropertyGetSet(ctx, target, atom,
                                  JS_NewCFunction(ctx, function, name, 0),
                                  JS_UNDEFINED, JS_PROP_CONFIGURABLE)
  JS_FreeAtom(ctx, atom)

proc new_context(engine: ScriptEngine): ptr JSContext =
  result = JS_NewContext(engine.runtime)
  if result == nil:
    raise newException(ScriptError, "the script engine is out of memory")
  JS_SetContextOpaque(result, cast[pointer](engine))
  let global = JS_GetGlobalObject(result)
  let console = JS_NewObject(result)
  result.add_function(console, "log", console_log, 0)
  result.add_function(console, "warn", console_warn, 0)
  result.add_function(console, "error", console_error, 0)
  discard JS_SetPropertyStr(result, global, "console", console)

  let traps = JS_NewObject(result)
  result.add_function(traps, "get", state_get, 3)
  result.add_function(traps, "has", state_has, 2)
  result.add_function(traps, "ownKeys", state_keys, 1)
  result.add_function(traps, "getOwnPropertyDescriptor", state_descriptor, 2)
  result.add_function(traps, "set", state_set, 4)
  result.add_function(traps, "defineProperty", state_define, 3)
  result.add_function(traps, "deleteProperty", state_delete, 2)
  result.add_function(traps, "preventExtensions", state_refuse, 1)
  result.add_function(traps, "setPrototypeOf", state_refuse, 2)
  JS_SetClassProto(result, engine.state_class, traps)
  # An accessor, so that nothing is made for a page that does not use it.
  let name = JS_NewAtomLen(result, "context", 7)
  discard JS_DefinePropertyGetSet(
    result, global, name,
    JS_NewCFunction(result, context_get, "context", 0),
    JS_NewCFunction(result, context_set, "context", 1), JS_PROP_CONFIGURABLE)
  JS_FreeAtom(result, name)
  JS_FreeValue(result, global)

proc new_pass_context(engine: ScriptEngine): ptr JSContext =
  result = engine.new_context()

  let element = JS_NewObject(result)
  result.add_getter(element, "name", element_name)
  result.add_function(element, "attr", element_attr, 1)
  result.add_function(element, "setAttr", element_set_attr, 2)
  result.add_function(element, "removeAttr", element_remove_attr, 1)
  result.add_function(element, "matches", element_matches, 1)
  result.add_function(element, "parent", element_parent, 0)
  result.add_function(element, "before", element_before, 1)
  result.add_function(element, "after", element_after, 1)
  JS_SetClassProto(result, engine.element_class, element)

  let page = JS_NewObject(result)
  result.add_function(page, "select", page_select, 1)
  result.add_function(page, "selectFirst", page_select_first, 1)
  result.add_getter(page, "path", page_path)
  result.add_getter(page, "output", page_output)
  result.add_getter(page, "options", page_options)
  # One object serves every page, so nothing may be left on it.
  discard JS_FreezeObject(result, page)
  engine.page = page

proc track_rejection(ctx: ptr JSContext, promise, reason: JSValue,
                     is_handled: bool, opaque: pointer)
                    {.cdecl, raises: [].} =
  ## A promise may be rejected first and listened to later, so what counts
  ## is who is left when all the jobs have run.
  let engine = cast[ScriptEngine](opaque)
  if not is_handled:
    engine.rejections.add Rejection(promise: JS_DupValue(ctx, promise),
                                    reason: JS_DupValue(ctx, reason))
    return
  for i in 0 ..< engine.rejections.len:
    let rejection = engine.rejections[i]
    if JS_VALUE_GET_PTR(rejection.promise) == JS_VALUE_GET_PTR(promise):
      engine.rejections.del(i)
      JS_FreeValue(ctx, rejection.promise)
      JS_FreeValue(ctx, rejection.reason)
      return

proc new_engine*(): ScriptEngine =
  ## One runtime, kept for a whole step.
  result = ScriptEngine(runtime: JS_NewRuntime(), state_root: JS_UNDEFINED,
                        replacement: JS_UNDEFINED)
  if result.runtime == nil:
    raise newException(ScriptError, "the script engine is out of memory")
  when not defined(release) and not defined(danger):
    # In a development build, a value that was not given back stops the
    # program when the engine is closed.
    JS_SetDumpFlags(result.runtime, JS_ABORT_ON_LEAKS)
  discard JS_NewClassID(result.runtime, addr result.element_class)
  var class = JSClassDef(class_name: "Element", finalizer: free_opaque)
  discard JS_NewClass(result.runtime, result.element_class, addr class)
  discard JS_NewClassID(result.runtime, addr result.state_class)
  class.class_name = "State"
  discard JS_NewClass(result.runtime, result.state_class, addr class)
  JS_SetHostPromiseRejectionTracker(result.runtime, track_rejection,
                                    cast[pointer](result))

proc close*(engine: ScriptEngine) =
  ## Frees everything the engine holds. Closing twice is fine.
  if engine == nil or engine.runtime == nil:
    return
  if engine.pass_context != nil:
    for pass in engine.passes:
      JS_FreeValue(engine.pass_context, pass.function)
      JS_FreeValue(engine.pass_context, pass.options)
    JS_FreeValue(engine.pass_context, engine.page)
    JS_FreeContext(engine.pass_context)
    engine.pass_context = nil
  engine.passes.setLen(0)
  JS_FreeRuntime(engine.runtime)
  engine.runtime = nil

proc enter(engine: ScriptEngine) =
  if engine == nil or engine.runtime == nil:
    raise newException(ScriptError, "the script engine is closed")
  # Recursion is measured from here, whichever thread this is.
  JS_UpdateStackTop(engine.runtime)

proc settle(engine: ScriptEngine, ctx: ptr JSContext, path: string,
            returned: JSValue): JSValue =
  ## Finish a call: run the jobs it left, such as the rest of an async
  ## function, and raise whatever went wrong in it or in them. Takes the
  ## value the call returned and gives back what it came to, which is the
  ## result of a promise.
  ##
  ## Every job is run and every rejection forgotten even after an error.
  ## What is left would run as part of the next page.
  var failure: ref ScriptError
  if JS_IsException(returned):
    failure = ctx.pending_error(path)

  var job_context: ptr JSContext
  while true:
    let ran = JS_ExecutePendingJob(engine.runtime, addr job_context)
    if ran == 0:
      break
    if ran < 0:
      let thrown = job_context.pending_error(path)
      if failure == nil: failure = thrown

  result = returned
  let state = JS_PromiseState(ctx, returned)
  if state != JS_PROMISE_NOT_A_PROMISE:
    result = JS_PromiseResult(ctx, returned)
    if state == JS_PROMISE_REJECTED:
      let thrown = ctx.error_from(path, result)
      if failure == nil: failure = thrown
    elif state == JS_PROMISE_PENDING and failure == nil:
      failure = script_error(path, "it waits for a promise that nothing " &
                                   "will ever settle")
    JS_FreeValue(ctx, returned)

  for rejection in engine.rejections:
    let thrown = ctx.error_from(path, rejection.reason)
    if failure == nil: failure = thrown
    JS_FreeValue(ctx, rejection.promise)
  engine.rejections.setLen(0)

  if failure != nil and state != JS_PROMISE_REJECTED:
    JS_FreeValue(ctx, result)
  if engine.defect != nil:
    let defect = engine.defect
    engine.defect = nil
    if failure == nil: JS_FreeValue(ctx, result)
    raise defect
  if failure != nil:
    raise failure

proc begin(engine: ScriptEngine, state: StateHost) =
  inc engine.call
  engine.running = true
  engine.state = state

proc finish(engine: ScriptEngine, ctx: ptr JSContext) =
  ## Forget the state that was read. What a script kept of it knows by its
  ## number that it is no longer good.
  JS_FreeValue(ctx, engine.state_root)
  JS_FreeValue(ctx, engine.replacement)
  engine.state_root = JS_UNDEFINED
  engine.replacement = JS_UNDEFINED
  engine.changed_keys.clear()
  engine.exact.clear()
  engine.state = nil
  engine.running = false

proc load_pass*(engine: ScriptEngine, path, source: string): Pass =
  ## Compile an ES module whose default export is `function (page)`.
  ## `path` is for messages and stack traces.
  engine.enter()
  if engine.pass_context == nil:
    engine.pass_context = engine.new_pass_context()
  let ctx = engine.pass_context

  let compiled = JS_Eval(ctx, source.cstring, source.len.csize_t, path.cstring,
                         JS_EVAL_TYPE_MODULE or JS_EVAL_FLAG_COMPILE_ONLY)
  if JS_IsException(compiled):
    raise ctx.pending_error(path)
  # The context owns the module, so this outlives the value.
  let module = cast[ptr JSModuleDef](JS_VALUE_GET_PTR(compiled))
  JS_FreeValue(ctx, engine.settle(ctx, path, JS_EvalFunction(ctx, compiled)))

  let namespace = JS_GetModuleNamespace(ctx, module)
  if JS_IsException(namespace):
    raise ctx.pending_error(path)
  let function = JS_GetPropertyStr(ctx, namespace, "default")
  JS_FreeValue(ctx, namespace)
  if JS_IsException(function):
    raise ctx.pending_error(path)
  if not JS_IsFunction(ctx, function):
    JS_FreeValue(ctx, function)
    raise script_error(path, NoDefault)

  result = Pass(engine: engine,
                state: PassState(path: path, function: function,
                                 options: JS_UNDEFINED))
  engine.passes.add result.state

proc run*(pass: Pass, host: PageHost, info: PageInfo) =
  ## Call the pass for one page.
  let engine = pass.engine
  engine.enter()
  let ctx = engine.pass_context
  engine.begin(info.context)
  engine.host = host
  engine.info = info
  engine.current = pass.state
  defer:
    engine.host = nil
    engine.current = nil
    engine.finish(ctx)
  let returned = JS_Call(ctx, pass.state.function, JS_UNDEFINED, 1,
                         addr engine.page)
  JS_FreeValue(ctx, engine.settle(ctx, pass.state.path, returned))

proc run_script*(engine: ScriptEngine, path, source: string,
                 state: StateHost, commands = CommandSetup()): JsonNode {.discardable.} =
  ## A `script:` step: runs once, with `state` as the global `context`. When
  ## it has ended without an error, `state.write` is called once with the
  ## top-level keys it changed, if there are any.
  ##
  ## Answers the value of the script's last statement, for the log, or null
  ## when that is an object. `.mjs` is run as a module, and anything else as
  ## a plain script. `commands` says where its relative paths start, and how
  ## its commands are run.
  engine.enter()
  engine.commands = commands
  let ctx = engine.new_context()
  defer: JS_FreeContext(ctx)
  let global = JS_GetGlobalObject(ctx)
  ctx.add_function(global, "readFile", read_file, 1)
  ctx.add_function(global, "writeFile", write_file, 2)
  ctx.add_function(global, "exec", exec, 1)
  ctx.add_function(global, "execOutput", exec_output, 1)
  JS_FreeValue(ctx, global)
  engine.begin(state)
  defer: engine.finish(ctx)

  let kind = if path.splitFile.ext.toLowerAscii == ".mjs": JS_EVAL_TYPE_MODULE
             else: JS_EVAL_TYPE_GLOBAL
  let value = engine.settle(ctx, path, JS_Eval(
    ctx, source.cstring, source.len.csize_t, path.cstring, kind))
  result = if JS_IsObject(value): newJNull() else: ctx.from_js(value, path)
  JS_FreeValue(ctx, value)

  var changed: JsonNode
  try:
    changed = ctx.changes(engine, path)
  except ScriptError:
    raise
  except CatchableError as e:
    # From the host, while it was asked for the rest of a changed value.
    raise script_error(path, e.msg)
  finally:
    # That may have called into the script, through a getter or a toJSON,
    # and nothing it leaves behind may outlive its scope.
    JS_FreeValue(ctx, engine.settle(ctx, path, JS_UNDEFINED))
  if changed.len > 0:
    state.write(changed)

when isMainModule:
  import std/[sequtils, unittest]

  type
    FakeElement = ref object
      name: string
      attributes: OrderedTable[string, string]
      parent: int
      before, after: string

    FakePage = ref object
      ## A page with no HTML in it. The one selector it knows is a name.
      elements: seq[FakeElement]

  proc host_of(page: FakePage): PageHost =
    result = PageHost()
    result.select = proc (selector: string): seq[NodeHandle] =
      if selector.startsWith("["):
        raise newException(ValueError, "bad selector: " & selector)
      if selector == "!defect":
        raise newException(IndexDefect, "a bug in the host")
      for i, element in page.elements:
        if selector in ["*", element.name]: result.add i.NodeHandle
    result.matches = proc (node: NodeHandle, selector: string): bool =
      if selector.startsWith("["):
        raise newException(ValueError, "bad selector: " & selector)
      page.elements[node].name == selector
    result.parent = proc (node: NodeHandle): NodeHandle =
      page.elements[node].parent.NodeHandle
    result.name = proc (node: NodeHandle): string = page.elements[node].name
    result.get_attribute = proc (node: NodeHandle, name: string,
                              value: var string): bool =
      result = name in page.elements[node].attributes
      if result: value = page.elements[node].attributes[name]
    result.set_attribute = proc (node: NodeHandle, name, value: string) =
      if ' ' in name:
        raise newException(ValueError, "not an attribute name: " & name)
      page.elements[node].attributes[name] = value
    result.remove_attribute = proc (node: NodeHandle, name: string) =
      page.elements[node].attributes.del(name)
    result.insert_before = proc (node: NodeHandle, markup: string) =
      page.elements[node].before.add markup
    result.insert_after = proc (node: NodeHandle, markup: string) =
      page.elements[node].after.add markup

  type FakeState = ref object
    ## The state as a tree of JSON, with every call written down.
    nodes: seq[JsonNode]
    calls: seq[string]
    written: seq[JsonNode]

  proc value_of(state: FakeState, node: JsonNode): StateValue =
    if node == nil: return StateValue(kind: skMissing)
    case node.kind
    of JNull: StateValue(kind: skNull)
    of JBool: StateValue(kind: skBool, flag: node.bval)
    of JInt: StateValue(kind: skInt, whole: node.num)
    of JFloat: StateValue(kind: skFloat, number: node.fnum)
    of JString: StateValue(kind: skString, text: node.str)
    of JArray, JObject:
      state.nodes.add node
      let id = state.nodes.high.StateNode
      if node.kind == JArray: StateValue(kind: skArray, node: id)
      else: StateValue(kind: skObject, node: id)

  proc state_of(data: JsonNode): FakeState = FakeState(nodes: @[data])

  proc host_of(state: FakeState, writable = false): StateHost =
    result = StateHost()
    result.root = proc (): StateNode =
      state.calls.add "root"
      0
    result.get = proc (node: StateNode, key: string): StateValue =
      state.calls.add "get " & key
      if key == "!bad": raise newException(ValueError, "cannot read: " & key)
      doAssert state.nodes[node].kind == JObject
      state.value_of(state.nodes[node].getOrDefault(key))
    result.at = proc (node: StateNode, index: int): StateValue =
      state.calls.add "at " & $index
      let items = state.nodes[node].elems
      state.value_of(if index in 0 ..< items.len: items[index] else: nil)
    result.len = proc (node: StateNode): int =
      state.calls.add "len"
      doAssert state.nodes[node].kind == JArray
      state.nodes[node].len
    result.keys = proc (node: StateNode): seq[string] =
      state.calls.add "keys"
      for key in state.nodes[node].keys: result.add key
    if writable:
      result.write = proc (changes: JsonNode) = state.written.add changes

  proc element(name: string, parent = -1,
               attributes: openArray[(string, string)] = []): FakeElement =
    FakeElement(name: name, parent: parent,
                attributes: attributes.toOrderedTable)

  proc new_page(): FakePage =
    FakePage(elements: @[
      element("picture"),
      element("img", 0, {"src": "/å.jpg", "alt": ""}),
      element("p")])

  proc module(body: string): string =
    "export default function (page) {\n" & body & "\n}"

  proc out_of(body: string, page = new_page(),
              info = PageInfo(path: "/", output: "index.html")): string =
    ## What a pass leaves in `out` on the paragraph of a page. Every test
    ## closes its engine, and in a development build that fails on a leak.
    let engine = new_engine()
    defer: engine.close()
    let pass = engine.load_pass("test.js", module(
      "const out = v => page.selectFirst('p').setAttr('out', String(v));\n" &
      body))
    pass.run(page.host_of, info)
    page.elements[2].attributes.getOrDefault("out", "(nothing)")

  proc error_of(source: string, as_script = false): ref ScriptError =
    let engine = new_engine()
    defer: engine.close()
    try:
      if as_script:
        discard engine.run_script("dir/bad.js", source,
                                  state_of(newJObject()).host_of(writable = true))
      else:
        let pass = engine.load_pass("dir/bad.js", source)
        pass.run(new_page().host_of, PageInfo())
    except ScriptError as e:
      check "dir/bad.js" in e.msg
      check "dir/bad.js" in e.stacktrace
      return e
    checkpoint "no error from: " & source
    fail()
    new_exception(ScriptError, "")

  suite "The page":
    test "select answers an array, in order":
      check out_of("""const all = page.select("*");
                      out(Array.isArray(all) + all.map(e => e.name).join())""") ==
        "truepicture,img,p"
      check out_of("""out(page.select("video").length)""") == "0"

    test "selectFirst answers an element or null":
      check out_of("""out(page.selectFirst("img").name)""") == "img"
      check out_of("""out(page.selectFirst("video"))""") == "null"

    test "path, output and options":
      let info = PageInfo(path: "/om/å", output: "om/å.html",
                          options: %*{"formats": ["avif"], "n": 2})
      check out_of("out(page.path + ' ' + page.output)",
                   info = info) == "/om/å om/å.html"
      check out_of("out(JSON.stringify(page.options))", info = info) ==
        """{"formats":["avif"],"n":2}"""
      check out_of("out(page.options.missing)") == "undefined"

    test "options are the same object every time, and cannot be changed":
      let info = PageInfo(options: %*{"a": {"b": 1}})
      check out_of("out(page.options === page.options)", info = info) == "true"
      check out_of("""try { page.options.a.b = 2 } catch (e) { out(e.name) }""",
                   info = info) == "TypeError"

    test "two passes on one engine have options of their own":
      let engine = new_engine()
      defer: engine.close()
      let
        page = new_page()
        host = page.host_of
        first = engine.load_pass("a.js", module(
          "page.selectFirst('p').setAttr('a', page.options.v)"))
        second = engine.load_pass("b.js", module(
          "page.selectFirst('p').setAttr('b', page.options.v)"))
      for _ in 1 .. 3:
        first.run(host, PageInfo(options: %*{"v": "one"}))
        second.run(host, PageInfo(options: %*{"v": "two"}))
      check page.elements[2].attributes["a"] == "one"
      check page.elements[2].attributes["b"] == "two"

    test "nothing can be left on the page object":
      check out_of("try { page.kept = 1 } catch (e) { out(e.name) }") ==
        "TypeError"

  suite "An element":
    test "attr tells an empty attribute from a missing one":
      check out_of("""const img = page.selectFirst("img");
        out(JSON.stringify([img.attr("src"), img.attr("alt"),
                            img.attr("title")]))""") == """["/å.jpg","",null]"""

    test "setAttr takes text, numbers and booleans":
      let page = new_page()
      discard out_of("""const img = page.selectFirst("img");
        img.setAttr("a", "x \"&<"); img.setAttr("b", 12);
        img.setAttr("c", true);""", page)
      check page.elements[1].attributes["a"] == "x \"&<"
      check page.elements[1].attributes["b"] == "12"
      check page.elements[1].attributes["c"] == "true"

    test "setAttr and attr refuse what would become the text undefined":
      for call in ["setAttr('a')", "setAttr('a', null)", "setAttr('a', {})",
                   "attr()", "removeAttr(null)", "matches()", "before()",
                   "after(undefined)"]:
        check "must be a" in
          out_of("try { page.selectFirst('img')." & call &
                 " } catch (e) { out(e.message) }")

    test "removeAttr":
      let page = new_page()
      discard out_of("page.selectFirst('img').removeAttr('src')", page)
      check "src" notin page.elements[1].attributes

    test "matches":
      check out_of("""const img = page.selectFirst("img");
                      out([img.matches("img"), img.matches("p")])""") ==
        "true,false"

    test "parent":
      check out_of("""const img = page.selectFirst("img");
        out([img.parent().name, img.parent().parent()])""") == "picture,"

    test "before and after":
      let page = new_page()
      discard out_of("""const img = page.selectFirst("img");
        img.before("<source>"); img.after("<b>å</b>");""", page)
      check page.elements[1].before == "<source>"
      check page.elements[1].after == "<b>å</b>"

    test "methods are shared, not made per element":
      check out_of("""const [a, b] = page.select("*");
                      out(a.attr === b.attr && !Object.hasOwn(a, "attr"))""") ==
        "true"

    test "a method called on something else":
      check "not an element" in out_of("""const { attr } = page.selectFirst("p");
        try { attr.call({}, "x") } catch (e) { out(e.message) }""")
      check "not an element" in out_of("""const e = page.selectFirst("p");
        try { Object.create(e).name } catch (e) { out(e.message) }""")

  suite "Text":
    test "non-ASCII text, astral characters and zero bytes survive":
      for text in ["åäö", "日本語", "😀 emoji", "a\0b", "é😀\0å", ""]:
        let page = new_page()
        page.elements[1].attributes["alt"] = text
        discard out_of("""const img = page.selectFirst("img");
          img.setAttr("copy", img.attr("alt"));
          img.after(`<i>${img.attr("alt")}</i>`);""", page)
        check page.elements[1].attributes["copy"] == text
        check page.elements[1].after == "<i>" & text & "</i>"

    test "JavaScript counts it in UTF-16":
      check out_of("out(page.selectFirst('img').attr('src').length)") == "6"

    test "a non-ASCII path in an error":
      let engine = new_engine()
      defer: engine.close()
      try:
        discard engine.load_pass("sajt å/pass.js", "throw new Error('fel: ö')")
        fail()
      except ScriptError as e:
        check e.msg == "sajt å/pass.js: Error: fel: ö"
        check "sajt å/pass.js:1" in e.stacktrace

  suite "The language":
    test "modern syntax":
      check out_of("""
        class Formats { #list = ["avif", "webp"];
          static first(f) { return f.#list.at(0) }
          *[Symbol.iterator]() { yield* this.#list } }
        const { a = 1, ...rest } = { b: 2, c: 3 };
        let sum = 0;
        for (const f of new Formats()) sum += f?.length ?? 0;
        const groups = "img-200".match(/(?<name>\w+)-(?<width>\d+)/).groups;
        out([a, Object.keys(rest), sum, groups.width, 2n ** 3n,
             [3, 1].toSorted(), new Map([[1, 2]]).get(1),
             Formats.first(new Formats())].join("|"));""") ==
        "1|b,c|8|200|8|1,3|2|avif"

    test "an async pass finishes before run returns":
      let
        engine = new_engine()
        page = new_page()
      defer: engine.close()
      let pass = engine.load_pass("a.js", """
        const ready = await Promise.resolve("ready");
        export default async (page) => {
          await null; await null;
          page.selectFirst("p").setAttr("out", ready);
        }""")
      pass.run(page.host_of, PageInfo())
      check page.elements[2].attributes["out"] == "ready"

    test "jobs nobody waits for are run too":
      check out_of("Promise.resolve().then(() => out('later'))") == "later"

  suite "Errors":
    test "an exception":
      let e = error_of("""export default function (page) {
        function inner() { null.x }
        inner();
      }""")
      check "TypeError" in e.msg
      check "inner (dir/bad.js:2" in e.stacktrace

    test "something thrown that is not an error":
      check error_of(module("throw 'just text'")).msg ==
        "dir/bad.js: just text"
      discard error_of(module("throw undefined"))
      discard error_of(module("throw { toString() { throw 1 } }"))
      discard error_of(module("throw Symbol('s')"))

    test "a syntax error":
      let e = error_of("export default function (page) {\n  let = ;\n}")
      check "SyntaxError" in e.msg
      check "dir/bad.js:2" in e.stacktrace

    test "no default export, or one that is not a function":
      check "default export" in error_of("export const x = 1").msg
      check "default export" in error_of("").msg
      check "default export" in error_of("export default 42").msg

    test "an import":
      discard error_of("import x from './other.js'; export default () => x")
      discard error_of("export default () => import('./other.js')")

    test "a rejected promise":
      check "no luck" in
        error_of("export default async () => { throw Error('no luck') }").msg
      check "no luck" in error_of(
        "await Promise.reject(Error('no luck')); export default () => 1").msg
      check "dropped" in
        error_of(module("Promise.reject(Error('dropped'))")).msg
      check "dropped" in error_of(
        module("(async () => { await 0; throw Error('dropped') })()")).msg

    test "a rejection handled later is not an error":
      check out_of("""const p = Promise.reject(Error("x"));
        Promise.resolve().then(() => p.catch(e => out(e.message)))""") == "x"

    test "a promise that never settles":
      check "ever settle" in
        error_of("export default () => new Promise(() => {})").msg

    test "what the host raises can be caught":
      check out_of("""try { page.select("[") } catch (e) {
                        out(e instanceof Error && e.message) }""") ==
        "bad selector: ["
      check out_of("""try { page.selectFirst("p").setAttr("a b", "") }
                      catch (e) { out(e.message) }""") ==
        "not an attribute name: a b"
      check out_of("""try { page.selectFirst("p").matches("[%s") }
                      catch (e) { out(e.message) }""") == "bad selector: [%s"

    test "and is an error when it is not":
      let e = error_of(module("\npage.select('[')"))
      check e.msg == "dir/bad.js: Error: bad selector: ["
      check "dir/bad.js:3" in e.stacktrace

    test "a bug in the host is not the script's to catch":
      let engine = new_engine()
      defer: engine.close()
      let pass = engine.load_pass("a.js", module(
        "try { page.select('!defect') } catch {}"))
      expect IndexDefect:
        pass.run(new_page().host_of, PageInfo())

    test "recursion without end":
      check "stack" in error_of(module("(function f() { f() })()")).msg

    test "the engine works after an error":
      let
        engine = new_engine()
        page = new_page()
        host = page.host_of
      defer: engine.close()
      let pass = engine.load_pass("a.js", module("""
        if (page.path == "bad") {
          Promise.resolve().then(() => { throw Error("second") });
          throw Error("first");
        }
        page.selectFirst("p").setAttr("out", page.path)"""))
      for _ in 1 .. 3:
        try:
          pass.run(host, PageInfo(path: "bad"))
          fail()
        except ScriptError as e:
          check "first" in e.msg
        pass.run(host, PageInfo(path: "good"))
        check page.elements[2].attributes["out"] == "good"
      expect ScriptError:
        discard engine.load_pass("b.js", "(")
      pass.run(host, PageInfo(path: "still"))
      check page.elements[2].attributes["out"] == "still"

  suite "Many pages":
    test "each run works on the page it was given":
      let engine = new_engine()
      defer: engine.close()
      let pass = engine.load_pass("a.js", """
        let count = 0;
        export default page => {
          for (const e of page.select("*")) e.setAttr("n", ++count);
        }""")
      var pages: seq[FakePage]
      for i in 0 ..< 500:
        pages.add new_page()
        pass.run(pages[^1].host_of, PageInfo(path: $i))
      check pages[0].elements[0].attributes["n"] == "1"
      check pages[499].elements[2].attributes["n"] == "1500"

    test "an element kept from an earlier page":
      let engine = new_engine()
      defer: engine.close()
      let pass = engine.load_pass("a.js", """
        let kept;
        export default page => {
          kept ??= page.selectFirst("img");
          kept.setAttr("seen", page.path);
        }""")
      let first = new_page()
      let second = new_page()
      pass.run(first.host_of, PageInfo(path: "1"))
      try:
        pass.run(second.host_of, PageInfo(path: "2"))
        fail()
      except ScriptError as e:
        check "earlier page" in e.msg
      check first.elements[1].attributes["seen"] == "1"
      check "seen" notin second.elements[1].attributes

  suite "The engine":
    test "closing twice, and using it afterwards":
      let engine = new_engine()
      let pass = engine.load_pass("a.js", module(""))
      engine.close()
      engine.close()
      expect ScriptError: pass.run(new_page().host_of, PageInfo())
      expect ScriptError: discard engine.load_pass("b.js", module(""))

    test "a pass gets no files and no shell, even after a script":
      let engine = new_engine()
      defer: engine.close()
      discard engine.run_script("s.js", "var leaked = 1", nil)
      let
        page = new_page()
        pass = engine.load_pass("a.js", module("""
          page.selectFirst("p").setAttr("out", [typeof readFile,
            typeof writeFile, typeof exec, typeof execOutput,
            typeof leaked, typeof console.log].join())"""))
      pass.run(page.host_of, PageInfo())
      check page.elements[2].attributes["out"] ==
        repeat("undefined,", 5) & "function"

    test "console writes to the log":
      var logged: seq[string]
      set_log_handler(proc (entry: LogEntry) = logged.add entry.message)
      defer: set_log_handler(nil)
      check out_of("""console.log("logged by a test å", 1, null, { a: [1] });
        console.warn("logged by a test"); console.error("logged by a test",
          Error("x")); console.log(Symbol("s"), () => 1);
        const loop = {}; loop.loop = loop; console.log(loop);
        out("done")""") == "done"
      check logged.countIt("logged by a test" in it) == 3
      check logged[0] == """logged by a test å 1 null {"a":[1]}"""

  suite "The site's state":
    proc sample(): JsonNode =
      %*{"site": {"name": "Åcme", "year": 2026, "rate": 1.5, "live": true,
                  "none": nil},
         "posts": [{"slug": "a", "n": 3}, {"slug": "b", "n": 1},
                   {"slug": "c", "n": 2}],
         "tags": ["x", "y"], "0": "zero", "empty": {}, "nothing": []}

    proc answer(body: string, state = state_of(sample())): string =
      out_of(body, info = PageInfo(context: state.host_of))

    proc calls(body: string): seq[string] =
      ## What a pass asked the host for.
      let state = state_of(sample())
      discard answer(body, state)
      state.calls

    test "every kind of value":
      check answer("""const { name, year, rate, live, none, nope } = context.site;
        out(JSON.stringify([name, year, rate, live, none, nope === undefined,
                            context.nope?.deeper === undefined]))""") ==
        """["Åcme",2026,1.5,true,null,true,true]"""

    test "a read is a call per step, and nothing more":
      check calls("context.site.name") == @["root", "get site", "get name"]
      check calls("context.posts[1].slug") ==
        @["root", "get posts", "at 1", "get slug"]
      check calls("context.site") == @["root", "get site"]
      check calls("") == newSeq[string]()
      check calls("'name' in context.site; Object.hasOwn(context.site, 'year')") ==
        @["root", "get site", "get name", "get year"]

    test "a value is read once, also one that is not there":
      check calls("""context.site.name + context.site.name;
        context.site.nope; context.site.nope; 'nope' in context.site;
        context.tags[7]; context.tags[7]; context.tags[0]; context.tags[0]""") ==
        @["root", "get site", "get name", "get nope", "get tags", "at 7", "at 0"]
      check answer("""out([context === context, context.site === context.site,
        context.posts[0] === context.posts[0],
        context.posts[0] === context.posts.find(p => p.slug == "a")])""") ==
        "true,true,true,true"

    test "the length and the keys are read once, when they are needed":
      check calls("context.tags.length; context.tags.length; context.tags[9]") ==
        @["root", "get tags", "len"]
      check calls("Object.keys(context.site); Object.keys(context.site)") ==
        @["root", "get site", "keys"]
      check calls("Object.keys(context.site); context.site.nope; " &
                  "'name' in context.site; context.site.name") ==
        @["root", "get site", "keys", "get name"]
      check calls("context.tags.map(t => t)") ==
        @["root", "get tags", "len", "at 0", "at 1"]

    test "objects are like any other":
      check answer("out(Object.keys(context))") ==
        "0,site,posts,tags,empty,nothing"
      check answer("""context.site.year; let keys = [];
        for (const k in context.site) keys.push(k); out(keys)""") ==
        "name,year,rate,live,none"
      check answer("""const { name, ...rest } = context.site;
        out(JSON.stringify({ ...rest, extra: 1 }))""") ==
        """{"year":2026,"rate":1.5,"live":true,"none":null,"extra":1}"""
      check answer("out(Object.entries(context.posts[0]))") == "slug,a,n,3"
      check answer("out(Object.values(context.posts[0]))") == "a,3"
      check answer("""out(['name' in context.site, 'nope' in context.site,
        'toString' in context.site, Object.hasOwn(context.site, 'toString'),
        context.site.hasOwnProperty('name'), String(context.site),
        context.site instanceof Object, context[0],
        Object.getOwnPropertyDescriptor(context.site, 'name').value])""") ==
        "true,false,true,false,true,[object Object],true,zero,Åcme"

    test "arrays are like any other":
      check answer("""const posts = context.posts; let seen = [];
        for (const { slug } of posts) seen.push(slug);
        for (const i in posts) seen.push(i);
        out([seen, posts.length, Array.isArray(posts), [...context.tags],
          posts.filter(p => p.n > 1).map(p => p.slug), posts.at(-1).slug,
          context.tags.includes("y"), context.tags.indexOf("z"),
          context.tags.join("+"), context.tags.concat(context.tags, "z"),
          posts.toSorted((a, b) => a.n - b.n).map(p => p.slug),
          posts.reduce((sum, p) => sum + p.n, 0), posts.slice(1, 2)[0].slug,
          [context.tags, 1].flat(), Array.from(context.nothing).length,
          Object.keys(context.tags), posts[3], posts["-1"], posts.nope,
          Math.max(...posts.map(p => p.n))].join("|"))""") ==
        "a,b,c,0,1,2|3|true|x,y|a,c|c|true|-1|x+y|x,y,x,y,z|b,c,a|6|b|" &
        "x,y,1|0|0,1||||3"

    test "JSON.stringify":
      check answer("out(JSON.stringify(context))") ==
        """{"0":"zero",""" & ($ %*{"site": sample()["site"],
          "posts": sample()["posts"], "tags": sample()["tags"],
          "empty": {}, "nothing": []})[1 .. ^1]
      check answer("out(JSON.stringify(context.tags))") == """["x","y"]"""

    test "text, names and large numbers":
      let state = state_of(%*{"å ö": {"😀": "日本\0語"}, "__proto__": "p",
                              "big": 9007199254740991, "then": 1})
      check answer("""out([context["å ö"]["😀"], context["__proto__"],
                          context.big, context.then])""", state) ==
        "日本\0語,p,9007199254740991,1"

    test "a pass cannot change it":
      for change in ["context.site.name = 1", "context.fresh = 1",
                     "delete context.site.name", "context.tags.push(1)",
                     "context.tags.length = 0", "context.posts.sort((a, b) => a.n - b.n)",
                     "context = {}", "Object.assign(context.site, { a: 1 })",
                     "Object.defineProperty(context, 'a', { value: 1 })",
                     "context.tags[0] = 'x'"]:
        let said = answer("try { " & change &
          "; out('no error') } catch (e) { out(e.name + e.message) }")
        checkpoint change & ": " & said
        check said.startsWith("TypeError") and "cannot be changed" in said
      check "TypeError" in answer(
        "try { Object.freeze(context.site) } catch (e) { out(e.name) }")

    test "what the host raises can be caught":
      check answer("try { context['!bad'] } catch (e) { out(e.message) }") ==
        "cannot read: !bad"

    test "every run reads again, also of another pass on the same page":
      let engine = new_engine()
      defer: engine.close()
      let
        state = state_of(sample())
        info = PageInfo(context: state.host_of)
        host = new_page().host_of
        one = engine.load_pass("a.js", module("context.site.name"))
        two = engine.load_pass("b.js", module("context.site.name"))
      for pass in [one, one, two]:
        state.calls.setLen(0)
        pass.run(host, info)
        check state.calls == @["root", "get site", "get name"]

    test "state kept from an earlier page":
      for use in ["kept.name", "kept.nope", "'name' in kept", "Object.keys(kept)",
                  "JSON.stringify(kept)", "list.length", "list[0]",
                  "for (const x of list);", "root.site"]:
        let engine = new_engine()
        defer: engine.close()
        let
          state = state_of(sample())
          info = PageInfo(context: state.host_of)
          host = new_page().host_of
          pass = engine.load_pass("a.js", """let kept, list, root;
            export default page => {
              if (kept) { """ & use & """ } else {
                root = context; kept = context.site; list = context.tags;
                kept.name; Object.keys(kept); list.length; list[0];
              }}""")
        pass.run(host, info)
        state.calls.setLen(0)
        checkpoint use
        try:
          pass.run(host, info)
          fail()
        except ScriptError as e:
          check "earlier page" in e.msg
        check state.calls.len == 0

    test "there is none before a page, or when the host has none":
      let e = error_of("const name = context.site; export default () => 1")
      check "there is no page here" in e.msg
      check "no context" in error_of(module("context.site")).msg

    test "an async pass can read it to the end":
      check answer("return Promise.resolve().then(() => out(context.site.name))") ==
        "Åcme"

  suite "A script step":
    proc step(source: string, data: JsonNode,
              path = "step.js"): tuple[state: FakeState, value: JsonNode] =
      let engine = new_engine()
      defer: engine.close()
      result.state = state_of(data)
      result.value = engine.run_script(path, source,
                                       result.state.host_of(writable = true))

    proc written(source: string, data = newJObject(),
                 path = "step.js"): JsonNode =
      ## What a script changed, or nil if it wrote nothing.
      let state = step(source, data, path).state
      check state.written.len <= 1
      if state.written.len > 0: result = state.written[0]

    let data = %*{"site": {"name": "Å", "year": 1}, "other": {"deep": {"n": 1}},
                  "posts": [{"n": 3}, {"n": 1}, {"n": 2}], "old": 1}

    test "writes each top-level key it changed, whole, at any depth":
      check written("context.site.name += '!'", data) ==
        %*{"site": {"name": "Å!", "year": 1}}
      check written("context.other.deep.n++", data) ==
        %*{"other": {"deep": {"n": 2}}}
      check written("context.feed = [1]; context.old = 2; context.posts[1].n = 9",
                    data) ==
        %*{"old": 2, "posts": [{"n": 3}, {"n": 9}, {"n": 2}], "feed": [1]}

    test "reads for a change only what the change needs":
      check step("context.site.name = 'B'", data).state.calls ==
        @["root", "get site", "keys", "get year"]
      check step("context.fresh = 1", data).state.calls == @["root"]

    test "sees its own changes":
      let (_, value) = step("""context.a = { b: [1] }; context.a.b.push(2);
        delete context.site.name; context.site.extra = 1;
        JSON.stringify([context.a, context.site, "name" in context.site,
                        "old" in context, Object.keys(context)])""", data)
      check value.getStr == """[{"b":[1,2]},{"year":1,"extra":1},false,true,""" &
        """["site","other","posts","old","a"]]"""

    test "array methods":
      let before = %*{"a": [3, 1, 2]}
      for (call, after) in {
          "push(4)": %[3, 1, 2, 4], "pop()": %[3, 1], "shift()": %[1, 2],
          "unshift(9, 8)": %[9, 8, 3, 1, 2], "sort()": %[1, 2, 3],
          "reverse()": %[2, 1, 3], "splice(1, 1)": %[3, 2],
          "splice(1, 0, 7, 7)": %[3, 7, 7, 1, 2], "splice(0)": newJArray(),
          "fill(0)": %[0, 0, 0], "copyWithin(0, 1)": %[1, 2, 2],
          "length = 1": %[3]}:
        checkpoint call
        check written("context.a." & call, before) == %*{"a": after}
      check written("context.a[4] = 5", before) == %*{"a": [3, 1, 2, nil, 5]}
      check written("context.a.length = 0; context.a.length = 2", before) ==
        %*{"a": [nil, nil]}
      check written("delete context.a[1]", before) == %*{"a": [3, nil, 2]}

    test "a script that changes nothing writes nothing":
      for source in ["", "context", "context.site.name", "JSON.stringify(context)",
                     "context.site.name = context.site.name",
                     "context = context", "context = { ...context }",
                     "context.posts.map(p => p.n)", "delete context.nope",
                     "context.site = context.site"]:
        checkpoint source
        check written(source, data) == nil
      check written("context.a.sort()", %*{"a": [1, 2, 3]}) == nil

    test "parts of the state can be moved, and changed where they went":
      check written("""const p = context.posts[0]; context.first = p; p.n = 7""",
                    data) ==
        %*{"posts": [{"n": 7}, {"n": 1}, {"n": 2}], "first": {"n": 7}}
      check written("context.posts.sort((a, b) => a.n - b.n)", data) ==
        %*{"posts": [{"n": 1}, {"n": 2}, {"n": 3}]}
      check written("context.low = context.posts.filter(p => p.n < 3)", data) ==
        %*{"low": [{"n": 1}, {"n": 2}]}

    test "a key that is deleted is not written":
      check written("delete context.old; context.b = 1", data) == %*{"b": 1}
      check written("delete context.old", data) == nil

    test "may assign a new context":
      check written("context = { b: 2 }", data) == %*{"b": 2}
      check written("context = { ...context, old: 2, b: 1 }", data) ==
        %*{"old": 2, "b": 1}
      check written("context.site.name = 'B'; context = { site: context.site }",
                    data) == %*{"site": {"name": "B", "year": 1}}
      expect ScriptError: discard written("context = 3", data)

    test "numbers it only passes on are written as they were":
      let numbers = %*{"a": {"big": 9007199254740993, "whole": 1.0, "x": 0,
                             "list": [2.0, 3]}}
      check $written("context.a.x = 1", numbers) ==
        """{"a":{"big":9007199254740993,"whole":1.0,"x":1,"list":[2.0,3]}}"""

    test "values with no JSON of their own":
      check written("""Object.assign(context, { date: new Date(0),
        nothing: undefined, call() {}, nan: NaN, big: 12n, map: new Map(),
        neg: -1.5, far: 1e300 })""") ==
        %*{"date": "1970-01-01T00:00:00.000Z", "nothing": nil,
        "call": nil, "nan": nil, "big": 12, "map": {}, "neg": -1.5,
        "far": 1e300}
      discard error_of("Object.defineProperty(context, 'a', { get() {} })",
                       as_script = true)

    test "a value that contains itself":
      check "contains itself" in
        error_of("context.self = context", as_script = true).msg
      check "contains itself" in
        error_of("const a = []; a.push(a); context.a = a", as_script = true).msg

    test "a script that fails writes nothing":
      for source in ["context.a = 2; throw Error('x')",
                     "context.a = 2; Promise.reject(Error('x'))",
                     "context.a = { get b() { throw Error('x') } }",
                     "context.a = 2; context.b = { toJSON() { throw 1 } }",
                     "context.a = { toJSON() { Promise.reject(1) } }"]:
        checkpoint source
        let engine = new_engine()
        defer: engine.close()
        let state = state_of(data)
        expect ScriptError:
          discard engine.run_script("s.js", source, state.host_of(writable = true))
        check state.written.len == 0

    test "state that is read-only, or not there":
      let engine = new_engine()
      defer: engine.close()
      let state = state_of(data)
      check engine.run_script("s.js", "context.site.name", state.host_of) == %"Å"
      expect ScriptError:
        discard engine.run_script("s.js", "context.a = 1", state.host_of)
      check engine.run_script("s.js", "1 + 1", nil) == %2

    test "errors":
      check "ReferenceError" in error_of("missing()", as_script = true).msg
      check "SyntaxError" in error_of("let = ;", as_script = true).msg
      check "readFile" in error_of("function go() { readFile('no/such') }\ngo()",
                                   as_script = true).stacktrace

    test "a module may await, and plain scripts may be sloppy":
      check written("context.a = await Promise.resolve(1)",
                    path = "step.mjs") == %*{"a": 1}
      check written("undeclared = 2; context.b = undeclared") == %*{"b": 2}
      check written("Promise.resolve(3).then(v => context.c = v)") == %*{"c": 3}

    test "each script has a scope of its own":
      let engine = new_engine()
      defer: engine.close()
      for _ in 1 .. 3:
        check engine.run_script("s.js", "const once = 1; once", nil) == %1

    test "reads and writes files":
      let dir = getTempDir() / "acc_engine_test_å"
      removeDir(dir)
      defer: removeDir(dir)
      let after = written("""context.wrote = writeFile(context.path, "hej å");
                     context.read = readFile(context.path);
                     try { readFile(context.path + ".no") }
                     catch (e) { context.caught = e instanceof Error }""",
                  %*{"path": dir / "deep" / "f.txt"})
      check after == %*{"wrote": true, "read": "hej å", "caught": true}

    test "runs commands":
      # Windows starts a command without a shell, and these are its shell's.
      const shell = when defined(windows): "cmd /c " else: ""
      let after = written("context.code = exec('" & shell & "exit 3');" &
                          "context.run = execOutput('" & shell & "echo hej')")
      check after["code"] == %3
      check after["run"]["exitCode"] == %0
      check after["run"]["output"].getStr.strip == "hej"

  when defined(release):
    import std/[monotimes, times]

    # Timings, the best of several rounds: what a call costs when nothing
    # else disturbs it.
    proc best(rounds: int, body: proc ()): float =
      result = Inf
      for _ in 1 .. rounds:
        let start = getMonoTime()
        body()
        result = min(result, (getMonoTime() - start).inNanoseconds.float)

    let
      engine = new_engine()
      page = new_page()
      host = page.host_of
      info = PageInfo(path: "/a/page", output: "a/page.html")
    const calls = 200_000

    proc per_call(name, body: string): float =
      let pass = engine.load_pass("bench.js", module(
        "const e = page.selectFirst('img'); let x = 0;\n" &
        "for (let i = 0; i < " & $calls & "; i++) { " & body & " }"))
      result = best(15, proc () = pass.run(host, info)) / calls
      echo name.alignLeft(28), result.round.int, " ns"

    echo "\nPer call, the loop around it included:"
    discard per_call("an empty loop", "x += i")
    discard per_call("e.matches(\"p\")", "e.matches('p')")
    discard per_call("e.name", "e.name")
    discard per_call("e.attr(\"src\")", "e.attr('src')")
    discard per_call("e.setAttr(\"a\", \"b\")", "e.setAttr('a', 'b')")
    discard per_call("e.parent()", "e.parent()")
    discard per_call("page.select(\"*\"), 3 found", "page.select('*')")

    let
      data = state_of(%*{"site": {"name": "Acme"}})
      state = data.host_of
      state_info = PageInfo(context: state)
      list = newJArray()
    for i in 0 ..< 100_000: list.add %i
    data.nodes[0]["list"] = list
    # Without writing the calls down, which would be most of the time.
    state.get = proc (node: StateNode, key: string): StateValue =
      data.value_of(data.nodes[node].getOrDefault(key))
    state.at = proc (node: StateNode, index: int): StateValue =
      data.value_of(data.nodes[node].elems[index])
    proc state_read(name, setup, body: string) =
      const count = 100_000
      let pass = engine.load_pass("state.js", module(
        setup & "; for (let i = 0; i < " & $count & "; i++) { " & body & " }"))
      let took = best(15, proc () =
        data.calls.setLen(0)
        data.nodes.setLen(1)
        pass.run(host, state_info)) / count
      echo name.alignLeft(28), took.round.int, " ns"
    state_read("cached site.name", "const { site } = context", "site.name")
    state_read("cached context.site.name", "", "context.site.name")
    state_read("cached list[1]", "const { list } = context", "list[1]")
    state_read("uncached list[i]", "const { list } = context", "list[i]")
    state_read("uncached site[i], missing", "const { site } = context", "site[i]")

    for (name, body) in {"an empty pass": "",
                         "one selectFirst": "page.selectFirst('p')"}:
      let pass = engine.load_pass("empty.js", module(body))
      proc many() =
        for _ in 1 .. 10_000: pass.run(host, info)
      let took = best(15, many) / 10_000
      echo name.alignLeft(28), took.round.int, " ns a page"
    engine.close()

    proc open_and_close() =
      let engine = new_engine()
      discard engine.load_pass("empty.js", module(""))
      engine.close()
    let started = best(50, open_and_close)
    echo "an engine, opened and closed ",
         (started / 1000).round.int, " us"
