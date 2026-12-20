## The one site the `acc` command works on. Nothing a build runs may use it:
## everything takes the state it works on as an argument, so that a program
## can have several sites open.

import state as state_module
import config

export state_module

var state* = State(
  config: Config(),
  context: newContextStore(),
  render_state: @[],
  source_files: @[],
  current_step: Step(),
  current_workflow: Workflow(),
  owns_process: true
)
