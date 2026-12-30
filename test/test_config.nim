import std/[unittest, os, json, options, strutils, sequtils]
import yaml/dom
import accelerate/config
suite "Config Loading Tests":

  test "Basic config loading":
    let yamlStr = """
manifest_version: v1
name: "TestApp"
domains:
  - "test.com"
  - "test.org"
meta:
  product: "testproduct"
directories:
  src: "src"
  destination: "build"
  content: "content"
  config: ".acc"
  work: ".acc/work"
  scripts: ".acc/scripts"
  build: ".acc/build"
"""
    let config = loadConfig(yamlStr)
    assert(config.manifestVersion == "v1")
    assert(config.genericConfig["name"].getStr == "TestApp")
    assert(config.genericConfig["domains"].getElems().mapIt(it.getStr) == @["test.com", "test.org"])
    assert(config.genericConfig["meta"]["product"].getStr == "testproduct")
    assert(config.directories.src == "src")
    assert(config.directories.build == ".acc/build")

  test "Workflow with steps":
    let yamlStr = """
manifest_version: v1
workflows:
  - name: "build"
    parallel: true
    max_concurrent: 3
    steps:
      - script: "test.sh"
        comment: "Run test script"
      - command: "echo hello"
        comment: "Echo hello"
"""
    let config = loadConfig(yamlStr)
    assert(config.workflows.len == 1)
    let workflow = config.workflows[0]
    assert(workflow.name == "build")
    assert(workflow.parallel)
    assert(workflow.maxConcurrent == 3)
    assert(workflow.steps.len == 2)
    assert(workflow.steps[0].script == "test.sh")
    assert(workflow.steps[0].stepKind == "script")
    assert(workflow.steps[1].command == "echo hello")
    assert(workflow.steps[1].stepKind == "command")

  test "Workflow with if condition":
    let yamlStr = """
manifest_version: v1
workflows:
  - name: "deploy_production"
    if: "$ENVIRONMENT == production"
    env:
      - "DNS_NAME=example.com"
      - "NAMESPACE=prod"
    workflows:
      - "build"
      - "deploy"
"""
    let config = loadConfig(yamlStr)
    assert(config.workflows.len == 1)
    let workflow = config.workflows[0]
    assert(workflow.name == "deploy_production")
    assert(workflow.`if` == "$ENVIRONMENT == production")
    assert(workflow.env == @["DNS_NAME=example.com", "NAMESPACE=prod"])
    assert(workflow.workflows == @["build", "deploy"])
    assert(workflow.isComposition)
    assert(not workflow.isLeaf)

  test "Composition workflow":
    let yamlStr = """
manifest_version: v1
workflows:
  - name: "full_pipeline"
    workflows:
      - "build"
      - "test"
      - "deploy"
"""
    let config = loadConfig(yamlStr)
    assert(config.workflows.len == 1)
    let workflow = config.workflows[0]
    assert(workflow.name == "full_pipeline")
    assert(workflow.workflows == @["build", "test", "deploy"])
    assert(workflow.isComposition)

  test "Step with module and extra config":
    let yamlStr = """
manifest_version: v1
workflows:
  - name: "build"
    steps:
      - module: "@copy"
        comment: "Copy assets"
        glob: "**/*.{jpg,png}"
      - module: "@mustache"
        comment: "Render templates"
        glob: "**/*.mustache"
        partial_directories:
          - "src/partials"
"""
    let config = loadConfig(yamlStr)
    let steps = config.workflows[0].steps
    assert(steps.len == 2)
    assert(steps[0].module == "@copy")
    assert(steps[0].stepKind == "module")
    assert(steps[0].extraConfig["glob"].getStr == "**/*.{jpg,png}")
    assert(steps[1].module == "@mustache")
    assert(steps[1].extraConfig["glob"].getStr == "**/*.mustache")

  test "Step with interpolation":
    let yamlStr = """
manifest_version: v1
meta:
  product: "myapp"
workflows:
  - name: "deploy"
    env:
      - "NAMESPACE=${meta.product}"
    steps:
      - command: "deploy.sh"
"""
    let config = loadConfig(yamlStr)
    let workflow = config.workflows[0]
    assert(workflow.env == @["NAMESPACE=myapp"])

  test "Complex config with multiple workflows":
    let yamlStr = """
manifest_version: v1
name: "ComplexApp"
domains:
  - "complex.com"
meta:
  product: "complexproduct"
directories:
  src: "src"
  build: "build"
workflows:
  - name: "build"
    steps:
      - command: "nim c main.nim"
        comment: "Compile"
  - name: "deploy_prod"
    if: "$ENV == production"
    workflows:
      - "build"
  - name: "full_process"
    workflows:
      - "build"
      - "deploy_prod"
"""
    let config = loadConfig(yamlStr)
    assert(config.manifestVersion == "v1")
    assert(config.genericConfig["name"].getStr == "ComplexApp")
    assert(config.workflows.len == 3)
    assert(config.workflows[0].isLeaf)
    assert(config.workflows[1].isComposition)
    assert(config.workflows[1].`if` == "$ENV == production")
    assert(config.workflows[2].isComposition)
    assert(config.workflows[2].workflows == @["build", "deploy_prod"])

  # --- New tests below ---

  test "A config without manifest_version is an error naming the version":
    try:
      discard loadConfig("name: \"NoVersion\"\nworkflows: []\n")
      check false
    except ConfigShapeError as e:
      check "'manifest_version' is missing" in e.msg
      check "'v1'" in e.msg

  test "Another manifest_version is an error naming the version":
    for version in ["v2", "1", "V1"]:
      try:
        discard loadConfig("manifest_version: " & version & "\nworkflows: []\n")
        check false
      except ConfigShapeError as e:
        check ("'manifest_version' is '" & version & "'") in e.msg
        check "supported version is 'v1'" in e.msg
    try:
      discard loadConfig("manifest_version: [v1]\n")
      check false
    except ConfigShapeError as e:
      check "supported version is 'v1'" in e.msg

  test "A config from before 0.2 is named as such":
    let yamlStr = """
build:
  - name: "@yaml"
  - name: "@mustache"
"""
    try:
      discard loadConfig(yamlStr)
      check false
    except ConfigShapeError as e:
      check "before acc 0.2" in e.msg
      check "no longer reads" in e.msg

  test "A build key that is not a list is not taken for the old format":
    let config = loadConfig("manifest_version: v1\nbuild: nightly\n")
    check config.workflows.len == 0
    check config.genericConfig["build"].getStr == "nightly"

  test "read_config names the file of a config with the wrong version":
    let dir = getTempDir() / "acc_test_config_manifest"
    createDir(dir)
    writeFile(dir / "acc.yaml", "manifest_version: v0\n")
    try:
      discard read_config(dir, "acc.yaml")
      check false
    except SiteError as e:
      check (dir / "acc.yaml") in e.msg
      check "supported version is 'v1'" in e.msg
    removeDir(dir)

  test "Config with no workflows has empty workflow list":
    let yamlStr = """
manifest_version: v1
name: "NoWorkflows"
"""
    let config = loadConfig(yamlStr)
    check config.workflows.len == 0

  test "Config with no directories has empty directory fields":
    let yamlStr = """
manifest_version: v1
name: "NoDirs"
"""
    let config = loadConfig(yamlStr)
    check config.directories.src == ""
    check config.directories.destination == ""
    check config.directories.build == ""

  test "genericConfig captures all unknown top-level keys":
    let yamlStr = """
manifest_version: v1
name: "Test"
custom_field: "custom_value"
another:
  nested: "data"
"""
    let config = loadConfig(yamlStr)
    check config.genericConfig["name"].getStr == "Test"
    check config.genericConfig["custom_field"].getStr == "custom_value"
    check config.genericConfig["another"]["nested"].getStr == "data"

  test "genericConfig does not contain schema keys":
    let yamlStr = """
manifest_version: v1
directories:
  src: "src"
workflows:
  - name: "build"
    steps:
      - command: "echo hi"
"""
    let config = loadConfig(yamlStr)
    check not config.genericConfig.hasKey("manifest_version")
    check not config.genericConfig.hasKey("directories")
    check not config.genericConfig.hasKey("workflows")

  test "Nested interpolation in config values":
    let yamlStr = """
manifest_version: v1
meta:
  product: "myapp"
  region: "eu"
workflows:
  - name: "deploy"
    env:
      - "APP=${meta.product}"
      - "REGION=${meta.region}"
    steps:
      - command: "deploy.sh"
"""
    let config = loadConfig(yamlStr)
    let workflow = config.workflows[0]
    check workflow.env == @["APP=myapp", "REGION=eu"]

  test "A malformed parallel or max_concurrent is a config-shape error":
    # Reading .content off a non-scalar is a FieldDefect, which is not a
    # CatchableError and so escaped the CLI handler as a crash.
    for bad in ["    parallel:\n      a: 1",
                "    max_concurrent:\n      - 2",
                "    max_concurrent: \"not-a-number\""]:
      let yamlStr = "manifest_version: v1\nworkflows:\n  - name: \"build\"\n" &
        bad & "\n    steps:\n      - command: \"x\"\n"
      expect ConfigShapeError:
        discard loadConfig(yamlStr)

  test "A well-formed parallel and max_concurrent still load":
    let yamlStr = """
manifest_version: v1
workflows:
  - name: "build"
    parallel: true
    max_concurrent: 4
    steps:
      - command: "x"
"""
    let wf = loadConfig(yamlStr).workflows[0]
    check wf.parallel
    check wf.maxConcurrent == 4

  test "Interpolation resolves array indices":
    let yamlStr = """
manifest_version: v1
domains:
  - "example.se"
  - "example.accodeing.dev"
meta:
  hosts:
    - name: "primary"
workflows:
  - name: "deploy"
    env:
      - "PROD=${domains[0]}"
      - "DEV=${domains[1]}"
      - "NESTED=${meta.hosts[0].name}"
    steps:
      - command: "deploy.sh"
"""
    let config = loadConfig(yamlStr)
    check config.workflows[0].env ==
      @["PROD=example.se", "DEV=example.accodeing.dev", "NESTED=primary"]

  test "Interpolation leaves an out-of-range or non-numeric index alone":
    let yamlStr = """
manifest_version: v1
domains:
  - "example.se"
workflows:
  - name: "deploy"
    env:
      - "A=${domains[9]}"
      - "B=${domains[x]}"
    steps:
      - command: "deploy.sh"
"""
    let config = loadConfig(yamlStr)
    check config.workflows[0].env == @["A=${domains[9]}", "B=${domains[x]}"]

  test "Interpolation with missing key leaves placeholder":
    let yamlStr = """
manifest_version: v1
workflows:
  - name: "deploy"
    env:
      - "APP=${missing.key}"
    steps:
      - command: "deploy.sh"
"""
    let config = loadConfig(yamlStr)
    let workflow = config.workflows[0]
    # When the interpolation key doesn't exist, the placeholder is kept
    check workflow.env == @["APP=${missing.key}"]

  test "Step extraConfig captures sequence values":
    let yamlStr = """
manifest_version: v1
workflows:
  - name: "build"
    steps:
      - module: "@mustache"
        partial_directories:
          - "src/partials"
          - "src/components"
"""
    let config = loadConfig(yamlStr)
    let step = config.workflows[0].steps[0]
    check step.extraConfig["partial_directories"].len == 2

  test "Step with timeout and onFailure":
    let yamlStr = """
manifest_version: v1
workflows:
  - name: "build"
    steps:
      - command: "slow_task.sh"
        timeout: "30s"
        on_failure: "continue"
"""
    let config = loadConfig(yamlStr)
    let step = config.workflows[0].steps[0]
    check step.timeout.isSome
    check step.timeout.get == "30s"
    check step.onFailure.isSome
    check step.onFailure.get == "continue"

  test "Step without timeout and onFailure has none":
    let yamlStr = """
manifest_version: v1
workflows:
  - name: "build"
    steps:
      - command: "simple.sh"
"""
    let config = loadConfig(yamlStr)
    let step = config.workflows[0].steps[0]
    check step.timeout.isNone
    check step.onFailure.isNone

  test "Workflow defaults - parallel false, maxConcurrent 1":
    let yamlStr = """
manifest_version: v1
workflows:
  - name: "build"
    steps:
      - command: "echo hi"
"""
    let config = loadConfig(yamlStr)
    let workflow = config.workflows[0]
    check not workflow.parallel
    check workflow.maxConcurrent == 1

  test "loadFile round-trip parses YAML correctly":
    let yamlStr = """
manifest_version: v1
name: "RoundTrip"
count: 42
"""
    let node = loadFile(yamlStr)
    check node["manifest_version"].content == "v1"
    check node["name"].content == "RoundTrip"
    check node["count"].content == "42"

  test "A nested step option keeps its structure and types":
    let yamlStr = """
manifest_version: v1
site: "x.se"
workflows:
  - name: "build"
    steps:
      - module: "@postprocess"
        limit: 3
        options:
          widths: [480, 960]
          quoted: "480"
          date: 2026-01-02
          ratio: -1.5
          on: true
          nothing:
          deep: {host: "${site}"}
"""
    let extra = loadConfig(yamlStr).workflows[0].steps[0].extraConfig
    check extra["limit"].getStr == "3"
    let options = extra["options"]
    check options["widths"] == %[480, 960]
    check options["quoted"] == %"480"
    check options["date"] == %"2026-01-02"
    check options["ratio"] == %(-1.5)
    check options["on"] == %true
    check options["nothing"].kind == JNull
    check options["deep"].kind == JObject
