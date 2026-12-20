import std/[os, strutils]

type
  KeyStack* = object
    atoms*: seq[string]
    marks: seq[int]

proc newKeyStack*(): KeyStack =
  result.atoms = @[]
  result.marks = @[]

proc mark*(key_stack:var KeyStack): void =
  key_stack.marks.add( key_stack.atoms.len )

proc clear*(key_stack:var KeyStack): void =
  let start = key_stack.marks.pop
  key_stack.atoms.setLen(start)

proc add_path*( key_stack:var KeyStack, path:string, separator:string = "/" ) =
  if path.len == 0:
    return

  for path_atom in path.split(separator):
    key_stack.atoms.add( path_atom )

proc add_file_path*( key_stack:var KeyStack, relative_path:string ) =
  ## The key of a content file: its path in the content directory, less the
  ## extension.
  var path = relative_path
  path.remove_suffix( path.splitFile.ext )

  key_stack.add_path( path )

proc add_dotted_path*( key_stack:var KeyStack, path:string ) =
  key_stack.add_path( path, "." )

template `$`*( key_stack:KeyStack ): string =
  key_stack.atoms.join( "." )
