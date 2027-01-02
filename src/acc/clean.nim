import os

import ../accelerate/logger
import ../accelerate/build_id
import ../accelerate/config

proc clean*( config: Config ) =
  let work_dir = config.directories.work
  let build_dir = config.directories.build
  let dest_dir = config.directories.destination

  if work_dir != "":
    work_dir.removeDir
    notice "Removed work directory: ", directory = work_dir

  if build_dir != "":
    build_dir.removeDir
    notice "Removed build directory: ", directory = build_dir

  if dest_dir != "":
    dest_dir.removeDir
    notice "Removed destination directory: ", directory = dest_dir

  config.remove_build_id
