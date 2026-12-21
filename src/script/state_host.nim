## The build context as a script reads it: `script/types.StateHost` over a
## `ContextStore`.
##
## Each call is one arena access, and the arena records it against the
## active consumer. Whoever runs the script decides who that is, so there
## is no tracking here to forget.

import std/json

import script/types
import types/context_store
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

proc new_state_host*(ctx: ContextStore, writable = false): StateHost =
  new result
  result.root = proc (): StateNode = ctx.root.uint32
  result.get = proc (node: StateNode, key: string): StateValue =
    ctx.arena.value_of(ctx.arena.objGet(NodeId(node), key))
  result.at = proc (node: StateNode, index: int): StateValue =
    ctx.arena.value_of(ctx.arena.arrGetOrMiss(NodeId(node), index))
  result.len = proc (node: StateNode): int =
    ctx.arena.len(NodeId(node))
  result.keys = proc (node: StateNode): seq[string] =
    for key in ctx.arena.objKeys(NodeId(node)): result.add key
  if writable:
    result.write = proc (changes: JsonNode) = ctx.applyScriptChanges(changes)
