type
  LogLevel* = enum
    lvlAll,                   ## All levels active
    lvlDebug,                 ## Debug level and above are active
    lvlInfo,                  ## Info level and above are active
    lvlNotice,                ## Notice level and above are active
    lvlWarn,                  ## Warn level and above are active
    lvlError,                 ## Error level and above are active
    lvlFatal,                 ## Fatal level and above are active
    lvlNone                   ## No levels active; nothing is logged

  OutputFormat* = enum
    ofCli,                    ## Colored terminal output (real-time)
    ofJson,                   ## Structured JSON tree (on flush)
    ofHtml                    ## HTML build report (on flush)

  OutputTarget* = object
    format*: OutputFormat
    stream*: Stream
    path*: string             ## For file-backed targets: opened lazily on
                              ## first flush, so a run that never writes
                              ## structured output leaves no file behind.
    enabled*: bool

  LogEntry* = object
    level*: LogLevel
    label*: string             ## What the terminal shows in front, "[WARN]"
    message*: string
    timestamp*: Time
    context*: string           ## What was going on: "acc", or "rebuild"
    origin*: string            ## Where in the source, for a debug entry
    metadata*: JsonNode        ## For a log file; nil when there is none
    values*: seq[LogValue]     ## The keyed values of the call, in call order
    thread*: int               ## `getThreadId()` of the thread that logged
    workflow*: seq[string]     ## The workflows it was logged in, outermost
                               ## first; empty outside of any
    step*: string              ## The step it was logged in, or ""
    has_text*: bool            ## False for a call of keyed values only,
                               ## which the terminal does not show

  LogValue* = tuple
    key: string
    value: JsonNode            ## A string, integer, float, bool or array of
                               ## strings as given; anything else as its `$`

  LogHandler* = proc (entry: LogEntry) {.closure, raises: [].}
    ## Takes the entries in a program that has acc inside it.

  LogSection* = ref object
    name*: string
    entries*: seq[LogEntry]
    subsections*: seq[LogSection]
    parent*: LogSection
    isOpen*: bool

  StructuredLogger* = ref object
    root*: LogSection
    current*: LogSection
    lock*: Lock
    outputs*: seq[OutputTarget]
    flushCount*: int
