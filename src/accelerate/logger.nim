import json, locks, times, streams, sequtils
import strutils, terminal, colors
import std/[exitprocs, macros]

include logger/types

# Terminal color constants
const
  DARK_RED = Color( 0xff0000 )
  RED =      Color( 0xff5f5f )
  ORANGE =   Color( 0xffaf00 )
  GREEN =    Color( 0x5faf5f )
  BLUE =     Color( 0x5fafff )
  TEXT =     Color( 0xdadada )
  GREY =     Color( 0xa8a8a8 )
  BLACK =    Color( 0x000000 )

var
  # One word, tested before anything else in every log call: nothing is
  # logged until somebody says where entries should go.
  log_level = lvlNone
  # Set by init_logger and set_log_handler.
  to_terminal = false
  log_handler: LogHandler
  parsing_context = "acc"

proc set_log_level*( level: LogLevel ) =
  log_level = level

proc get_log_level*(): LogLevel =
  return log_level

proc set_parsing_context*( context: string ) = {.gcsafe.}:
  parsing_context = context

proc get_parsing_context*(): string = {.gcsafe.}:
  parsing_context

var
  # The workflows and the step that the thread is in, for every entry it logs.
  # Per thread: a worker of the build's logs as part of no step, and acc dev's
  # server and watcher as part of no build.
  log_workflows {.threadvar.}: seq[string]
  log_step {.threadvar.}: string

proc enter_workflow*( name: string ) =
  ## Log what follows as part of workflow `name`, inside those entered before.
  log_workflows.add name

proc leave_workflow*() =
  ## Back to the workflow `enter_workflow` was called in.
  if log_workflows.len > 0: log_workflows.setLen(log_workflows.len - 1)

proc enter_step*( label: string ): string =
  ## Log what follows as part of step `label`. Gives the step there was, for
  ## `leave_step`.
  result = log_step
  log_step = label

proc leave_step*( outer = "" ) =
  log_step = outer

proc source_path*(filename: string): string =
  ## The part of a compile-time path from `/src/` on, or all of it when it
  ## has none.
  let filename = filename.replace('\\', '/')
  let index = filename.rfind("/src/")
  if index >= 0: filename[index .. ^1] else: filename

var logger*: StructuredLogger
  ## The entries kept to be written as a file, nil unless something asks for
  ## that. Nothing is collected without it, so a process that runs for months
  ## does not grow by what it logs.

include logger/formatters/cli
include logger/formatters/json
include logger/formatters/html

include logger/core
include logger/io
include logger/templates
include logger/macros

proc init_logger*() =
  ## Log to the terminal in colour, as the `acc` command does. This is what
  ## touches the process: it switches the terminal's colour mode, and puts the
  ## colours back and closes any log file when the program exits.
  if to_terminal:
    return
  to_terminal = true
  log_level = when defined(release): lvlInfo else: lvlDebug
  addExitProc(resetAttributes)
  # Flush and close whatever outputs were configured. Without this, a
  # file-backed target never opened its stream, so a configured JSON or HTML
  # log stayed empty however much was logged.
  addExitProc(closeLogger)
  enableTrueColors()

proc set_log_handler*(handler: LogHandler, level = lvlInfo) =
  ## Give `handler` every entry at `level` or above, in place of the handler
  ## there was. It is for a program that has acc inside it, and the only way
  ## such a program hears from the log: without a handler acc is silent.
  ##
  ## The handler is called at once, on the thread that logs, so it should
  ## return quickly, and it must not log through acc itself. Nil takes the
  ## handler away again.
  log_handler = handler
  if handler != nil: log_level = level
  elif not to_terminal: log_level = lvlNone

template with_log_handler*(handler: LogHandler, level: LogLevel, body: untyped) =
  ## `set_log_handler` for as long as `body` takes. With no handler the log is
  ## left as it is.
  let
    outer_handler = log_handler
    outer_level = log_level
  if handler != nil: set_log_handler(handler, level)
  try:
    body
  finally:
    if handler != nil:
      log_handler = outer_handler
      log_level = outer_level
