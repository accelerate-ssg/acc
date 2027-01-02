proc emit(level: LogLevel, parts: openArray[string], values: openArray[LogValue],
          origin = "", has_text = true) {.gcsafe.} =
  ## Hand one entry to whoever listens. Only called for a level that is
  ## active, so that a log call below it costs the comparison and no more.
  ## An entry without text is for the log handler only.
  var entry = LogEntry(level: level, timestamp: getTime(), origin: origin,
                       values: @values, thread: getThreadId(),
                       workflow: log_workflows, step: log_step,
                       has_text: has_text)
  # A first part in brackets replaces the label.
  if level != lvlDebug and parts.len > 0 and
      parts[0].startsWith("[") and parts[0].endsWith("]"):
    entry.label = parts[0]
    entry.message = parts[1 .. ^1].join("")
  else:
    entry.label = default_labels[level]
    entry.message = parts.join("")

  # Cast, as context_as_json in the dev server does: these are globals, so
  # touching them is not provably gcsafe, but keep() does its work under
  # logger.lock. Without this, adding a warn to any {.gcsafe.} proc — the
  # dev server's request handler, a watcher thread — stops compiling.
  {.cast(gcsafe).}:
    entry.context = parsing_context
    if to_terminal and has_text:
      renderCliEntry(entry)
    # A debug line has never been part of a log file, nor has an entry
    # without text.
    if logger != nil and level != lvlDebug and has_text:
      entry.metadata = %*{"label": entry.label.strip()}
      keep(entry)
    if log_handler != nil:
      entry.label = entry.label.strip()
      log_handler(entry)

proc log_value*[T](value: T): JsonNode =
  ## A keyed value as an entry keeps it: strings, integers, floats, bools and
  ## seqs of strings with their type, anything else as its `$`.
  when T is JsonNode: value
  elif T is string: newJString(value)
  elif T is bool: newJBool(value)
  elif T is SomeInteger: newJInt(BiggestInt(value))
  elif T is SomeFloat: newJFloat(float(value))
  elif T is seq[string] or T is openArray[string]:
    result = newJArray()
    for item in value: result.add newJString(item)
  else: newJString($value)

const reserved_log_keys* = ["time", "level", "thread", "workflow", "step",
                             "message", "label", "origin"]
  ## What a JSON log line says of every entry, ahead of the call's values.

macro log_call(level: static LogLevel, origin: string,
               parts: varargs[untyped]): untyped =
  ## What a log call is once the level has been tested. The arguments are
  ## evaluated once each and in order: a plain one is text, `key = value`
  ## is text and a keyed value, and `{key: value, ...}` keyed values only.
  ## A call made of keyed values only is an entry without text: the terminal
  ## and a log file never show it, a log handler gets it.
  ##
  ## A key is given once per call, and is never one of `reserved_log_keys`,
  ## the names a JSON log line has of its own: neither could be told apart
  ## from the other there.
  result = newStmtList()
  let
    texts = nnkBracket.newTree()
    values = nnkBracket.newTree()
  var used: seq[string]
  proc keyed(key, value: NimNode) =
    if key.kind notin {nnkIdent, nnkSym, nnkStrLit, nnkAccQuoted}:
      macros.error("a log value's key is a name or a string", key)
    # A quoted key is a keyword: `template` = x.
    let text = case key.kind
               of nnkStrLit: key.strVal
               of nnkAccQuoted: $key[0]
               else: $key.basename
    if text in reserved_log_keys:
      macros.error("`" & text & "` is a key every log entry has of its own; " &
                   "give the value another name", key)
    if text in used:
      macros.error("the key `" & text & "` is given twice in one log call", key)
    used.add text
    let name = newLit(text)
    values.add nnkTupleConstr.newTree(name, newCall(bindSym"log_value", value))
  for part in parts:
    case part.kind
    of nnkExprEqExpr:
      let held = genSym(nskLet, "value")
      result.add newLetStmt(held, part[1])
      texts.add prefix(held, "$")
      keyed(part[0], held)
    of nnkTableConstr:
      for pair in part:
        if pair.kind != nnkExprColonExpr:
          macros.error("a log value is written `key: value`", pair)
        let held = genSym(nskLet, "value")
        result.add newLetStmt(held, pair[1])
        keyed(pair[0], held)
    else:
      let held = genSym(nskLet, "part")
      result.add newLetStmt(held, prefix(part, "$"))
      texts.add held
  let values_arg =
    if values.len == 0: quote do: newSeq[LogValue]()
    else: values
  let has_text = newLit(texts.len > 0 or values.len == 0)
  result.add newCall(bindSym"emit", newLit(level), texts, values_arg, origin,
                     has_text)

template debug*( parts: varargs[untyped] ) =
  if log_level <= lvlDebug:
    let (filename, line, column) = instantiation_info(full_paths = true)
    log_call(lvlDebug,
             "$#($#,$#)" % [filename.source_path, $line, $column], parts)

template info*( parts: varargs[untyped] ) =
  if log_level <= lvlInfo: log_call(lvlInfo, "", parts)

template notice*( parts: varargs[untyped] ) =
  if log_level <= lvlNotice: log_call(lvlNotice, "", parts)

template warn*( parts: varargs[untyped] ) =
  if log_level <= lvlWarn: log_call(lvlWarn, "", parts)

template error*( parts: varargs[untyped] ) =
  if log_level <= lvlError: log_call(lvlError, "", parts)

template fatal*( parts: varargs[untyped] ) =
  if log_level <= lvlFatal: log_call(lvlFatal, "", parts)
