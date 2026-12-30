## The build context as a script reads it: `script/types.StateHost` over a
## `ContextStore`.
##
## Each call is one arena access, and the arena records it against the
## active consumer. Whoever runs the script decides who that is, so there
## is no tracking here to forget.

import std/[json, sets]

import ./types
import ../types/context_store
import arena_context_store

proc value_of(arena: Arena, id: NodeId): StateValue =
  if id == InvalidNodeId: return StateValue(kind: skMissing)
  case arena.kind(id)
  of nkNull: StateValue(kind: skNull)
  of nkBool: StateValue(kind: skBool, flag: arena.getBool(id))
  of nkInt: StateValue(kind: skInt, whole: arena.getInt(id))
  of nkFloat: StateValue(kind: skFloat, number: arena.getFloat(id))
  of nkString: StateValue(kind: skString, text: arena.getStr(id))
  of nkArray: StateValue(kind: skArray, node: id.uint32)
  of nkObject: StateValue(kind: skObject, node: id.uint32)

proc new_state_host*(ctx: ContextStore, writable = false, script = ""): StateHost =
  ## `script`: what a writable host's changes are made by, the origin of the
  ## nodes they make.
  new result
  result.root = proc (): StateNode = ctx.root.uint32
  # A key that only scripts write is not there until one has, as in a build
  # that loads everything.
  proc is_hidden(node: StateNode, key: string): bool =
    ctx.hidden.len > 0 and NodeId(node) == ctx.root and key in ctx.hidden
  result.get = proc (node: StateNode, key: string): StateValue =
    if is_hidden(node, key): return StateValue(kind: skMissing)
    ctx.arena.value_of(ctx.arena.objGet(NodeId(node), key))
  result.at = proc (node: StateNode, index: int): StateValue =
    ctx.arena.value_of(ctx.arena.arrGetOrMiss(NodeId(node), index))
  result.len = proc (node: StateNode): int =
    result = ctx.arena.len(NodeId(node))
    if NodeId(node) == ctx.root: result -= ctx.hidden.len
  result.keys = proc (node: StateNode): seq[string] =
    for key in ctx.arena.objKeys(NodeId(node)):
      if not is_hidden(node, key): result.add key
  if writable:
    let origin = if script.len == 0: InvalidOriginId
                 else: ctx.arena.registerOrigin(sfComputed, script)
    result.write = proc (changes: JsonNode) = ctx.applyScriptChanges(changes, origin)
