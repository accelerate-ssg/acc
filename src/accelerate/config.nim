from os import absolutePath, normalizedPath, fileExists, isAbsolute, `/`
import yaml/[parser, dom, stream, data, tojson], tables, options, json, strutils, sequtils
import regex

include config/types
include config/helpers
include config/loaders
include config/io
include config/json_serialization
include config/directories

when isMainModule:
  include ../../test/test_config
