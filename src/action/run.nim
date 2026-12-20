import logger
import global_state
import build_id
import action/run_workflow

proc run*( state: State ) =
  let workflow_name = state.config.runWorkflow
  if workflow_name == "":
    error "No workflow specified. Use: acc run <workflow_name>"
    return

  notice "Running workflow: ", workflow_name
  try:
    let workflow = findWorkflow(state.config, workflow_name)
    # Writes output without saving the cache, which then no longer describes
    # the output directory.
    state.config.remove_build_id()
    runWorkflow(state, workflow)
  except KeyError:
    error "Workflow '", workflow_name, "' not found in config"
