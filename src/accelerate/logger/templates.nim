proc emit(level: LogLevel, parts: openArray[string], origin = "") {.gcsafe.} =
  ## Hand one entry to whoever listens. Only called for a level that is
  ## active, so that a log call below it costs the comparison and no more.
  var entry = LogEntry(level: level, timestamp: getTime(), origin: origin)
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
    if to_terminal:
      renderCliEntry(entry)
    # A debug line has never been part of a log file.
    if logger != nil and level != lvlDebug:
      entry.metadata = %*{"label": entry.label.strip()}
      keep(entry)
    if log_handler != nil:
      entry.label = entry.label.strip()
      log_handler(entry)

template debug*( parts: varargs[string, `$`] ) =
  if log_level <= lvlDebug:
    let (filename, line, column) = instantiation_info(full_paths = true)
    emit(lvlDebug, parts,
         "$#($#,$#)" % [filename.source_path, $line, $column])

template info*( parts: varargs[string, `$`] ) =
  if log_level <= lvlInfo: emit(lvlInfo, parts)

template notice*( parts: varargs[string, `$`] ) =
  if log_level <= lvlNotice: emit(lvlNotice, parts)

template warn*( parts: varargs[string, `$`] ) =
  if log_level <= lvlWarn: emit(lvlWarn, parts)

template error*( parts: varargs[string, `$`] ) =
  if log_level <= lvlError: emit(lvlError, parts)

template fatal*( parts: varargs[string, `$`] ) =
  if log_level <= lvlFatal: emit(lvlFatal, parts)
