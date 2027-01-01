import std/[json, strutils]
import ../../portable_path

import ../../config

proc search_dirs*(step: Step): seq[string] =
  result = @["./"]
  if step.extraConfig != nil and step.extraConfig.hasKey("search_dirs"):
    for path in step.extraConfig["search_dirs"].getStr.split(','):
      result.add(path.strip)

proc partial_dirs*(step: Step): seq[string] =
  ## The directories a template step names for its partials.
  if step.extraConfig != nil:
    if step.extraConfig.hasKey("partial_directories"):
      for path in step.extraConfig["partial_directories"]: result.add(path.getStr)
    if step.extraConfig.hasKey("search_dirs"): result.add(step.search_dirs[1 .. ^1])

proc glob*(step: Step, default: string = "**/*"): Glob =
  result = glob(default)
  if step.extraConfig != nil and step.extraConfig.hasKey("glob"):
    result = glob(step.extraConfig["glob"].getStr)

proc context_path_prefix*(step: Step, default: string = ""): string =
  result = default
  if step.extraConfig != nil and step.extraConfig.hasKey("context_path_prefix"):
    result = step.extraConfig["context_path_prefix"].getStr

proc loads_content*(step: Step): bool =
  ## Whether the step is a content loader, `@yaml` or `@json`. Both run the
  ## one loader in yaml_loader.nim and differ only in their default glob.
  step.module.strip.strip(trailing = false, chars = {'@'}) in ["yaml", "json"]

var content_globs_compiled*: int
  ## How many times `content_glob` compiled a glob, for the test that a build
  ## does so once per loader step and not once per file.

proc content_glob*(step: Step): Glob =
  ## The content files a loader step loads, relative to `content`.
  {.cast(gcsafe).}: inc content_globs_compiled
  if step.module.strip.strip(trailing = false, chars = {'@'}) == "json":
    step.glob("**/*.json")
  else:
    step.glob("**/*.{yml,yaml}")
