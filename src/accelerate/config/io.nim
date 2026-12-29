proc loadFile*(yaml_text: string): YamlNode =
  ## Parses a config's YAML text, one document, into a YamlNode tree.
  var parser = initYamlParser()
  var events = parser.parse(yaml_text)

  # Skip the stream start event
  var e = events.next()
  if e.kind != yamlStartStream:
    raise newException(ValueError, "Invalid stream start")

  # Ensure we have a document
  if events.peek().kind != yamlStartDoc:
    raise newException(ValueError, "Invalid document start")
  discard events.next()

  # Construct the YamlNode
  result = constructNode(events)

  # Ensure we've reached the end of the stream
  e = events.next()
  if e.kind != yamlEndDoc:
    raise newException(ValueError, "Invalid document end: " & $e.kind )

  # Ensure we've reached the end of the stream
  e = events.next()
  if e.kind != yamlEndStream:
    raise newException(ValueError, "Invalid stream end: " & $e.kind )

const SupportedManifestVersion* = "v1"
  ## The one `manifest_version` acc reads.

proc checkManifestVersion(yaml: YamlNode) =
  ## A config says which format it is written in, and acc reads one. The
  ## format from before 0.2, a top-level `build:` list of plugins, has no
  ## `manifest_version` and is named as what it is.
  let build = safeGet(yaml, "build")
  if safeGet(yaml, "workflows").isNone and build.isSome and
      build.get.kind == ySequence:
    raise newException(ConfigShapeError,
      "this is a config from before acc 0.2, with a top-level 'build' list. " &
      "acc no longer reads that format: declare 'workflows' and " &
      "'manifest_version: " & SupportedManifestVersion & "' instead")
  let node = safeGet(yaml, "manifest_version")
  if node.isNone:
    raise newException(ConfigShapeError,
      "'manifest_version' is missing. The supported version is '" &
      SupportedManifestVersion & "'")
  if node.get.kind != yScalar or node.get.content != SupportedManifestVersion:
    let found = if node.get.kind == yScalar: "'" & node.get.content & "'"
                else: "a " & $node.get.kind
    raise newException(ConfigShapeError,
      "'manifest_version' is " & found & ". The supported version is '" &
      SupportedManifestVersion & "'")

proc loadConfig*(yaml_text: string): Config =
  ## The config written in `yaml_text`, the contents of `acc.yaml`. Raises
  ## ConfigShapeError when it is not one acc reads.
  let yaml = loadFile(yaml_text)
  checkManifestVersion(yaml)

  var config = Config()

  config.genericConfig = loadToJson(yaml_text)[0]
  config.manifestVersion = SupportedManifestVersion
  
  # Plain control flow, not Options.map: the loaders raise
  # ConfigShapeError on malformed values, and an exception propagating
  # out of a .map closure segfaults here (nim 2.0.6/orc) instead of
  # unwinding — which is how a bad config crashed the binary rather
  # than reporting what was wrong.
  let directoriesNode = safeGet(yaml, "directories")
  if directoriesNode.isSome:
    if directoriesNode.get.kind != yMapping:
      raise newException(ConfigShapeError, "'directories' must be a mapping")
    config.directories = loadDirectories(directoriesNode.get, config)

  let workflowsNode = safeGet(yaml, "workflows")
  if workflowsNode.isSome:
    if workflowsNode.get.kind != ySequence:
      raise newException(ConfigShapeError, "'workflows' must be a list")
    for entry in workflowsNode.get.elems:
      config.workflows.add(loadWorkflow(entry, config))

  # Remove the schema config keys from the generic config object
  if config.genericConfig.hasKey("manifest_version"): config.genericConfig.delete("manifest_version")
  if config.genericConfig.hasKey("directories"): config.genericConfig.delete("directories")
  if config.genericConfig.hasKey("workflows"): config.genericConfig.delete("workflows")
  
  return config
