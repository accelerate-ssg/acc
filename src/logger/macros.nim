template log_section*(title: string, body: untyped) =
  ## Collect what `body` logs in a section of its own.
  startSection(title)
  try:
    body
  finally:
    endSection()
