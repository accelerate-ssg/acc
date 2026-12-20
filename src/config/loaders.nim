const
  STEP_KNOWN_KEYS = ["comment", "script", "command", "module",
                     "arguments", "depends_on", "timeout", "on_failure"]

proc nestedOption(node: YamlNode, config: Config): JsonNode =
  ## A mapping given as a step option, with everything in it. Unlike the
  ## options beside it, which are all strings, an unquoted number, true,
  ## false or null in here is one: this is data for a script, not a setting.
  case node.kind
  of yMapping:
    result = newJObject()
    for key, value in node.fields[]:
      result[key.content] = nestedOption(value, config)
  of ySequence:
    result = newJArray()
    for elem in node.elems: result.add nestedOption(elem, config)
  of yScalar:
    let text = safeInterpolateStr(some(node), config)
    result = newJString(text)
    if node.tag == yTagQuestionMark:          # written without quotes
      case text
      of "", "~", "null": result = newJNull()
      of "true": result = newJBool(true)
      of "false": result = newJBool(false)
      else:
        if text[0] in {'0' .. '9', '-'}:
          try:
            let number = parseJson(text)
            if number.kind in {JInt, JFloat}: result = number
          except CatchableError: discard

proc loadStep(step: YamlNode, config: Config): Step =
  result = Step(
    comment: safeInterpolateStr(step.safeGet("comment"), config),
    script: safeInterpolateStr(step.safeGet("script"), config),
    command: safeInterpolateStr(step.safeGet("command"), config),
    module: safeInterpolateStr(step.safeGet("module"), config),
    arguments: safeInterpolateSeq(step.safeGet("arguments"), config),
    dependsOn: safeInterpolateSeq(step.safeGet("depends_on"), config),
    timeout: some(safeInterpolateStr(step.safeGet("timeout"), config)),
    onFailure: some(safeInterpolateStr(step.safeGet("on_failure"), config)),
  )

  if result.timeout.get == "":
    result.timeout = none(string)
  if result.onFailure.get == "":
    result.onFailure = none(string)

  if result.script == "" and result.command == "" and result.module == "":
    var keys: seq[string] = @[]
    if step.kind == yMapping and step.fields != nil:
      for key, _ in step.fields[]:
        keys.add(key.content)
    raise newException(ConfigShapeError,
      "step must have a 'script', 'command', or 'module' field (found: " &
      (if keys.len > 0: keys.join(", ") else: "nothing") & ")" &
      (if "workflow" in keys: " — to run another workflow, list its " &
        "name under the workflow's 'workflows' field instead of a step"
       else: ""))

  # Collect unknown keys into extraConfig
  result.extraConfig = newJObject()
  if step.kind == yMapping and step.fields != nil:
    for key, value in step.fields[]:
      let keyStr = key.content
      if keyStr notin STEP_KNOWN_KEYS:
        case value.kind
        of yScalar:
          result.extraConfig[keyStr] = newJString(safeInterpolateStr(some(value), config))
        of ySequence:
          var arr = newJArray()
          for elem in value.elems:
            arr.add(newJString(safeInterpolateStr(some(elem), config)))
          result.extraConfig[keyStr] = arr
        of yMapping:
          result.extraConfig[keyStr] = nestedOption(value, config)
        # yAnchor and yAlias are not supported

proc loadWorkflow(workflow: YamlNode, config: Config): Workflow =
  if workflow.kind != yMapping:
    raise newException(ConfigShapeError,
      "each entry under 'workflows' must be a mapping with a 'name'")
  result = Workflow(
    name: safeInterpolateStr(safeGet(workflow, "name"), config),
    `if`: safeInterpolateStr(safeGet(workflow, "if"), config),
    env: safeInterpolateSeq(safeGet(workflow, "env"), config),
    parallel: safeInterpolateStr(safeGet(workflow, "parallel"), config, "false") == "true",
    maxConcurrent: safeParseInt(safeGet(workflow, "max_concurrent"), config, 1,
                                "max_concurrent"),
  )

  if safeGet(workflow, "steps").isSome:
    let steps = safeGet(workflow, "steps").get
    if steps.kind != ySequence:
      raise newException(ConfigShapeError,
        "workflow '" & result.name & "': 'steps' must be a list")
    result.steps = steps.elems.mapIt(loadStep(it, config))

  if safeGet(workflow, "workflows").isSome:
    # A composition names its sibling workflows; inlining whole workflow
    # objects here is the natural first guess, so name the fix.
    try:
      result.workflows = safeInterpolateSeq(safeGet(workflow, "workflows"), config)
    except ConfigShapeError:
      raise newException(ConfigShapeError,
        "workflow '" & result.name & "': 'workflows' must be a list of " &
        "workflow *names* (strings) defined at the top level, not " &
        "inlined workflow definitions")

proc loadDirectories(directories: YamlNode, config: Config): Directories =
  result = Directories(
    src: safeInterpolateStr(safeGet(directories, "src"), config),
    destination: safeInterpolateStr(safeGet(directories, "destination"), config),
    content: safeInterpolateStr(safeGet(directories, "content"), config),
    config: safeInterpolateStr(safeGet(directories, "config"), config),
    work: safeInterpolateStr(safeGet(directories, "work"), config),
    scripts: safeInterpolateStr(safeGet(directories, "scripts"), config),
    build: safeInterpolateStr(safeGet(directories, "build"), config)
  )

proc constructNode(events: var YamlStream): YamlNode =
  let event = events.next()
  let startMark = Mark(line: event.startPos.line, column: event.startPos.column)
  let endMark = Mark(line: event.endPos.line, column: event.endPos.column)

  case event.kind
  of yamlScalar:
    return YamlNode(kind: yScalar, tag: event.scalarProperties.tag, content: event.scalarContent,
                    startPos: startMark, endPos: endMark)
  of yamlStartSeq:
    var sequence = newSeq[YamlNode]()
    while events.peek().kind != yamlEndSeq:
      sequence.add(constructNode(events))
    discard events.next()
    return YamlNode(kind: ySequence, tag: event.seqProperties.tag, elems: sequence,
                    startPos: startMark, endPos: endMark)
  of yamlStartMap:
    var mapRef = new(Table[YamlNode, YamlNode])
    mapRef[] = initTable[YamlNode, YamlNode]()
    while events.peek().kind != yamlEndMap:
      let key = constructNode(events)
      let value = constructNode(events)
      mapRef[][key] = value
    discard events.next()
    return YamlNode(kind: yMapping, tag: event.mapProperties.tag, fields: mapRef,
                    startPos: startMark, endPos: endMark)
  of yamlAlias:
    raise newException(ValueError, "Aliases are not supported")
  else:
    raise newException(ValueError, "Unexpected YAML event: " & $event.kind)
