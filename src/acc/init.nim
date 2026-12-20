import os

import ../accelerate/logger

const
  # The directories config_template declares, beside it so the two cannot
  # drift: init writes that template, so it has to create these. `config`
  # (.acc) needs no entry — createDir makes parents, and work, scripts and
  # build all sit inside it.
  scaffold_src = "src"
  scaffold_destination = "build"
  scaffold_content = "content"
  scaffold_work = ".acc/work"
  scaffold_scripts = ".acc/scripts"
  scaffold_build = ".acc/build"

  config_template = """---
manifest_version: v1
name: ""
domains: []

directories:
  src: "src"
  destination: "build"
  content: "content"
  config: ".acc"
  work: ".acc/work"
  scripts: ".acc/scripts"
  build: ".acc/build"

workflows:
  - name: "build"
    steps:
      - comment: "Copy static assets"
        module: "@copy"
        glob: "**/*.{jpg,jpeg,png,gif,svg,webp,ico}"
      - comment: "Render templates"
        module: "@mustache"
        glob: "**/*.mustache"
"""

proc is_empty( path: string ): bool =
  ## Transitional: a zero-byte accelerate.json does not count as content.
  ##
  ## Up to 0.2.1 the logger registered a file target by default and dropped
  ## that file into whatever directory acc ran from, so `acc init .` failed
  ## against a file acc itself had written. 0.2.2 registers no default
  ## target and writes nothing, but those binaries are still installed and
  ## still in the build image, so the leftovers are real and this stays
  ## until they are gone.
  ##
  ## Only an empty one is skipped. A non-empty accelerate.json is something
  ## the user put there — a configured log, or an unrelated file — and
  ## initializing over it would lose it.
  result = true
  for file in path.walk_dir:
    if file.path.splitPath.tail == "accelerate.json" and
       file.path.getFileSize == 0:
      continue
    result = false
    break

proc init*( root: string ) =
  info "Initializing new project in ", root

  # Initializing a directory that does not exist yet is fine — create it
  # rather than failing later at the config write.
  if root != "" and not root.dir_exists:
    root.create_dir

  if root == "" or root.is_empty:
    for relative in [scaffold_src, scaffold_destination, scaffold_content,
                     scaffold_work, scaffold_scripts, scaffold_build]:
      (root / relative).createDir

    let config_path = root / "acc.yaml"
    try:
      config_path.writeFile( config_template )
      notice "Created configuration file: ", config_path
    except IOError as e:
      error "Failed to create configuration file: ", e.msg
      quit(1)
  else:
    error "Directory is not empty. Please choose an empty directory."
    quit(1)
