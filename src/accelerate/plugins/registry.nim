import tables, strutils, json

import ../logger
import ../config
import ./shared_types

export shared_types

var engines = initTable[string, TemplateEnginePlugin]()

proc registerEngine*(name: string, plugin: TemplateEnginePlugin) =
  engines[name] = plugin
  notice "Registered template engine: ", engine = name

proc getEngine*(name: string): TemplateEnginePlugin =
  ## Look up an engine by module name (e.g. "mustache", "liquid").
  ## Raises KeyError if not found.
  let key = if name.startsWith("@"): name[1..^1] else: name
  if key in engines:
    return engines[key]
  raise newException(KeyError, "No template engine registered for: " & name)

proc hasEngine*(name: string): bool =
  let key = if name.startsWith("@"): name[1..^1] else: name
  key in engines

proc output_namer*(file: string): OutputNamer =
  ## The naming rule of the engine registered for the file's extension, or
  ## `default_output_name` when none is.
  for plugin in engines.values:
    for extension in plugin.extensions:
      if file.toLowerAscii.endsWith(extension.toLowerAscii):
        return if plugin.output_name.isNil: default_output_name
               else: plugin.output_name
  default_output_name

proc registeredEngines*(): seq[string] =
  result = @[]
  for name in engines.keys:
    result.add(name)

proc applyEngineGlobs*(cfg: var Config) =
  ## A template step without a glob renders every template with its
  ## engine's extension under src. Set here, once the engines are known, so
  ## routing and the render filter select the same files the engine renders.
  for workflow in cfg.workflows.mitems:
    for step in workflow.steps.mitems:
      if not hasEngine(step.module):
        continue
      if step.extraConfig != nil and step.extraConfig.hasKey("glob"):
        continue
      let extensions = getEngine(step.module).extensions
      let pattern =
        if extensions.len == 1: "**/*" & extensions[0]
        else: "**/*{" & extensions.join(",") & "}"
      if step.extraConfig == nil:
        step.extraConfig = newJObject()
      step.extraConfig["glob"] = %pattern

proc works_on_pages*(step: Step): bool =
  ## Whether the step renders pages or processes them.
  step.module != "" and (step.module.hasEngine or
    step.module.strip.strip(trailing = false, chars = {'@'}) == "postprocess")

proc works_on_pages*(workflow: Workflow): bool =
  for step in workflow.steps:
    if step.works_on_pages: return true

proc built_workflows*(config: Config): seq[Workflow] =
  ## The workflows with steps that a build runs, in order: those of the one
  ## named "build", or all. Whether the condition of each is met is not known.
  proc add_steps(workflow: Workflow, found: var seq[Workflow]) =
    if workflow.isComposition:
      for name in workflow.workflows: config.findWorkflow(name).add_steps(found)
    else: found.add(workflow)
  for workflow in config.workflows:
    if workflow.name == "build":
      workflow.add_steps(result)
      return
  for workflow in config.workflows: workflow.add_steps(result)
