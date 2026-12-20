type SiteError* = object of CatchableError
  ## A site that cannot be opened: its config is missing or wrong.

proc resolveDir*(root: string, value: string): string =
  ## `value` as an absolute path, relative to `root` unless it already is one.
  if value == "": ""
  elif value.isAbsolute: value.normalizedPath
  else: absolutePath(normalizedPath(root / value))

proc read_config*(root, file: string, overrides = Directories(),
                  required = true): Config =
  ## The config of the site in `root`, which is absolute, with every directory
  ## in it absolute. A directory in `overrides` replaces the config's own.
  ## Without `required` a missing file is an empty config.
  let path = resolveDir(root, file)
  if path.fileExists:
    # A malformed config is a user error, not a crash: report the file and
    # the problem.
    try:
      result = loadConfig(readFile(path))
    except CatchableError as e:
      raise newException(SiteError, "Invalid config " & path & ": " & e.msg)
  elif required:
    raise newException(SiteError, "No config at " & path)
  for override, directory in fields(overrides, result.directories):
    if override != "": directory = resolveDir(root, override)
    elif not directory.isAbsolute: directory = resolveDir(root, directory)
  result.directories.root = root
