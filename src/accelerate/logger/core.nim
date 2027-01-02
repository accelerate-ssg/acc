proc initLogger*(outputs: seq[OutputTarget]): StructuredLogger =
  result = StructuredLogger(
    root: LogSection(name: "root", isOpen: true),
    current: nil,
    outputs: outputs,
    flushCount: 0
  )
  result.current = result.root
  initLock(result.lock)

proc addOutput*(target: OutputTarget) =
  ## Also write the log to a file. Entries are collected from here on.
  if logger == nil:
    logger = initLogger(newSeq[OutputTarget]())
  withLock logger.lock:
    logger.outputs.add(target)

proc keep(entry: LogEntry) =
  withLock logger.lock:
    logger.current.entries.add(entry)

    # Real-time outputs (CLI)
    for target in logger.outputs:
      if target.enabled and target.format == ofCli:
        renderCliEntry(entry)

proc log*(level: LogLevel, message: string, metadata: JsonNode = newJObject()) =
  if logger != nil:
    keep(LogEntry(level: level, label: default_labels[level], message: message,
                  timestamp: getTime(), context: parsing_context,
                  metadata: metadata, has_text: true))

proc startSection*(name: string) =
  if logger == nil: return
  let newSection = LogSection(name: name, parent: logger.current, isOpen: true)
  logger.current.subsections.add(newSection)
  logger.current = newSection

proc endSection*() =
  if logger == nil: return
  if logger.current.parent != nil:
    logger.current.isOpen = false
    logger.current = logger.current.parent
