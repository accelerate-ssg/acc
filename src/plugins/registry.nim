import tables, strutils, json

import logger
import config
import plugins/shared_types

export shared_types

var engines = initTable[string, TemplateEnginePlugin]()

proc registerEngine*(name: string, plugin: TemplateEnginePlugin) =
  engines[name] = plugin
  notice "Registered template engine: ", name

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
