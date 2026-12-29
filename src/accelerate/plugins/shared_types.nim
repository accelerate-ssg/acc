import ../config
import ../state as state_module
import ../output_name

export output_name

type
  TemplateEngineRunProc* = proc(step: Step, state: State) {.nimcall.}

  TemplateEnginePlugin* = object
    name*: string
    extensions*: seq[string]  ## File extensions this engine handles (e.g. @[".mustache"])
    run*: TemplateEngineRunProc
    output_name*: OutputNamer
      ## Names the output of a template this engine renders, from the
      ## template's file name as written: the router asks it before any
      ## binding expands. nil keeps the rule from before engines named
      ## their outputs, `default_output_name`.
