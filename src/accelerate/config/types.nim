type
  OutputMode* = enum
    ## How output files are written, see output.nim.
    OutputRename = "rename", OutputOverwrite = "overwrite"

  Step* = object
    ## Accepted and not yet implemented: `arguments`, `dependsOn` and
    ## `timeout` are parsed, validated and serialized, but nothing passes
    ## `arguments` to a step, and run_workflow.nim runs steps in declaration
    ## order and never times one out. A config setting any of them is
    ## silently inert — on purpose, so a config written for a later version
    ## still loads, but it means neither can be relied on today.
    comment*: string
    script*: string
    command*: string
    module*: string
    arguments*: seq[string]      ## accepted, not yet implemented
    dependsOn*: seq[string]      ## accepted, not yet implemented
    timeout*: Option[string]     ## accepted, not yet implemented
    onFailure*: Option[string]   ## "continue" turns a failed step into a
                                 ## warning; any other value, or none, lets
                                 ## the failure stop the workflow
    extraConfig*: JsonNode

  Workflow* = object
    ## Accepted and not yet implemented: `parallel` and `maxConcurrent` are
    ## parsed and serialized, but a composition runs its sub-workflows in
    ## sequence regardless. Same caveat as the Step settings above.
    name*: string
    `if`*: string
    env*: seq[string]
    parallel*: bool              ## accepted, not yet implemented
    maxConcurrent*: int          ## accepted, not yet implemented
    steps*: seq[Step]
    workflows*: seq[string]

  Directories* = object
    root*: string
    src*: string
    destination*: string
    content*: string
    config*: string
    work*: string
    scripts*: string
    build*: string

  Config* = object
    manifestVersion*: string
    ## Load the persisted context before building and save it after.
    useCache*: bool
    outputMode*: OutputMode
    directories*: Directories
    workflows*: seq[Workflow]
    genericConfig*: JsonNode

proc stepKind*(step: Step): string =
  if step.module != "": return "module"
  if step.script != "": return "script"
  if step.command != "": return "command"
  return "unknown"

proc stepLabel*(step: Step): string =
  ## What a step is called in the log and in the dependency records.
  if step.module != "": step.module
  elif step.script != "": step.script
  else: step.command

proc isLeaf*(workflow: Workflow): bool =
  workflow.steps.len > 0

proc isComposition*(workflow: Workflow): bool =
  workflow.workflows.len > 0

proc findWorkflow*(config: Config, name: string): Workflow =
  for wf in config.workflows:
    if wf.name == name:
      return wf
  raise newException(KeyError, "Workflow not found: " & name)
