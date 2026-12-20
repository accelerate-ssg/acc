## Ties the context cache to the output directory it describes.
##
## A selective build leaves alone every page its cache says is up to date, so
## a cache used with another build's output skips pages that needed rendering.
## Each build that saves its cache therefore writes the same new random id in
## the work directory and next to the output directory, and the cache is used
## only while the two agree. The ids say nothing about paths, so a copy of
## both directories, with the file next to the output, is as good as the
## original.
##
## The id is next to the output directory and not in it, so that it is never
## deployed. Both are deleted before a build touches the output: one that
## fails, is interrupted or saves no cache leaves no pair behind.

import std/[os, sequtils, strutils, sysrand]

import ./config

const build_id_name = "build-id"

proc keeps_build_id*(cfg: Config): bool =
  cfg.directories.work != "" and cfg.directories.destination != ""

proc work_id_file*(cfg: Config): string =
  cfg.directories.work / build_id_name

proc output_id_file*(cfg: Config): string =
  # Normalized, since a trailing slash would put the file inside.
  cfg.directories.destination.normalizedPath & "." & build_id_name

proc is_build_id*(cfg: Config, path: string): bool =
  ## Whether `path` is the file next to the output directory, which may well
  ## be in the repository or the source tree without being part of the site.
  cfg.keeps_build_id and
    cmpPaths(path.normalizedPath, cfg.output_id_file) == 0

proc is_build_id_event*(cfg: Config, path: string): bool =
  ## Whether a file watcher reports `path` for the id being written. macOS
  ## also reports the directory a file appears in or leaves, which says
  ## nothing about the site: its other files are reported by themselves.
  cfg.is_build_id(path) or (cfg.keeps_build_id and
    cmpPaths(path.normalizedPath, cfg.output_id_file.parentDir) == 0)

proc read_id(path: string): string =
  try: readFile(path).strip
  except IOError: ""

proc build_id_problem*(cfg: Config): string =
  ## Why the cache cannot be trusted to describe the output directory, or
  ## nothing when it can.
  if not cfg.keeps_build_id:
    return ""
  let
    work_id = read_id(cfg.work_id_file)
    output_id = read_id(cfg.output_id_file)
  if work_id == "" and output_id == "":
    "there is no build id, so the last build did not finish or did not save its cache"
  elif work_id == "":
    "there is no build id in the work directory"
  elif output_id == "":
    "there is no build id next to the output directory (" & cfg.output_id_file & ")"
  elif work_id != output_id:
    "its build id differs from the output directory's, so it describes another build"
  else:
    ""

proc work_id*(cfg: Config): string =
  if cfg.keeps_build_id: read_id(cfg.work_id_file) else: ""

proc has_build_id*(cfg: Config, id: string): bool =
  ## Whether both files hold `id`, or are gone when that is empty.
  not cfg.keeps_build_id or
    (read_id(cfg.work_id_file) == id and read_id(cfg.output_id_file) == id)

proc remove_build_id*(cfg: Config) =
  if cfg.keeps_build_id:
    removeFile(cfg.output_id_file)
    removeFile(cfg.work_id_file)

proc renew_build_id*(cfg: Config): string =
  if not cfg.keeps_build_id:
    return
  # Never written through: a copied output directory may have come with a
  # hardlink to the original's id.
  cfg.remove_build_id()
  result = urandom(16).mapIt(it.toHex).join.toLowerAscii
  createDir(cfg.directories.work)
  writeFile(cfg.work_id_file, result)
  writeFile(cfg.output_id_file, result)
