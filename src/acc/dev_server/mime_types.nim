import tables

const mime_types* = {
  ".html": "text/html",
  ".htm": "text/html",
  ".json": "application/json",
  ".gif": "image/gif",
  ".png": "image/png",
  ".jpg": "image/jpeg",
  ".jpeg": "image/jpeg",
  ".svg": "image/svg+xml",
  ".ico": "image/x-icon",
  ".pdf": "application/pdf",
  ".md": "text/markdown",
  ".heic": "image/heic",
  ".webp": "image/webp",
  ".css": "text/css",
  ".yaml": "text/yaml",
  ".cson": "application/cson",
  ".mustache": "text/html",
  ".js": "application/javascript",
  ".txt": "text/plain",
  ".xml": "application/xml",
  ".mjs": "text/javascript",
  ".webmanifest": "application/manifest+json",
}.toTable

proc get_or_default*(extention: string): string =
  result = mime_types.get_or_default(extention, "application/octet-stream")

when isMainModule:
  import std/unittest

  suite "mime types":
    test "a feed, a module script and a web manifest":
      check get_or_default(".xml") == "application/xml"
      check get_or_default(".mjs") == "text/javascript"
      check get_or_default(".webmanifest") == "application/manifest+json"

    test "an unknown extension is plain bytes":
      check get_or_default(".unknown") == "application/octet-stream"
