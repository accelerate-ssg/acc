## Paths the dev server passes on to another server instead of answering
## itself, as a site's own web server does in production: a page that calls
## a service on its own origin, such as `/api/`, works the same under
## `acc dev`. Configured under `dev_server.forward` in acc.yaml; see
## docs/builds.md.

import std/[asyncdispatch, asynchttpserver, httpclient, json, os, strutils, uri]

import ../../accelerate/logger

type
  ForwardError* = object of ValueError
    ## The `dev_server` section of the config is not one acc can use.

  ForwardHeader* = object
    name*: string
    value*: string
    env*: string
      ## The variable the value was read from, or "" for a literal. An unset
      ## or empty variable leaves the value empty.

  Forward* = object
    path*: string
      ## Without its trailing slash, so `/api/` and `/api` both match `/api`
      ## and everything under it, and neither matches `/apiary`.
    to*: Uri
    headers*: seq[ForwardHeader]

# Between one connection and the next only: the server on each side sets its
# own, and Content-Length is worked out again for the body actually sent.
const per_connection = ["connection", "keep-alive", "proxy-authenticate",
                        "proxy-authorization", "proxy-connection", "te",
                        "trailer", "transfer-encoding", "upgrade",
                        "content-length"]

proc fail(message: string) =
  raise newException(ForwardError, "dev_server.forward: " & message)

proc not_passed_on(headers: HttpHeaders): seq[string] =
  ## `per_connection`, and the fields a Connection header names.
  result = @per_connection
  for name, value in headers.pairs:
    if name.toLowerAscii == "connection":
      for field in value.split(','):
        if field.strip != "":
          result.add field.strip.toLowerAscii

proc read_header(name: string, node: JsonNode,
                 env: proc (name: string): string): ForwardHeader =
  result.name = name
  case node.kind
  of JString:
    result.value = node.getStr
  of JInt, JFloat, JBool:
    result.value = $node
  of JObject:
    if node.len != 1 or not node.hasKey("env") or node["env"].kind != JString or
       node["env"].getStr == "":
      fail("header '" & name & "' must be a value or { env: VARIABLE }")
    result.env = node["env"].getStr
    result.value = env(result.env)
  else:
    fail("header '" & name & "' must be a value or { env: VARIABLE }")
  if '\r' in result.value or '\n' in result.value:
    fail("header '" & name & "' contains a line break")

proc read_forward(node: JsonNode, env: proc (name: string): string): Forward =
  if node.kind != JObject:
    fail("each entry must be a mapping with 'path' and 'to'")

  let path = node{"path"}
  if path == nil or path.kind != JString or not path.getStr.startsWith("/"):
    fail("each entry needs a 'path' starting with /")
  result.path = path.getStr.strip(leading = false, chars = {'/'})

  let to = node{"to"}
  if to == nil or to.kind != JString:
    fail("'" & path.getStr & "' needs a 'to', such as http://127.0.0.1:3000")
  result.to = parseUri(to.getStr)
  if result.to.scheme notin ["http", "https"] or result.to.hostname == "":
    fail("'" & path.getStr & "': 'to' must be an http:// or https:// address, " &
         "not '" & to.getStr & "'")
  when not defined(ssl):
    if result.to.scheme == "https":
      fail("'" & path.getStr & "': acc is built without TLS, so 'to' must " &
           "be an http:// address")
  if result.to.path notin ["", "/"] or result.to.query != "":
    fail("'" & path.getStr & "': 'to' is a server, without a path: the " &
         "request's own path is sent to it unchanged")

  let headers = node{"headers"}
  if headers != nil:
    if headers.kind != JObject:
      fail("'" & path.getStr & "': 'headers' must be a mapping")
    for name, value in headers:
      result.headers.add read_header(name, value, env)

proc read_forwards*(config: JsonNode,
                    env: proc (name: string): string =
                      proc (name: string): string = getEnv(name)
                   ): seq[Forward] =
  ## The forwards in a config's passthrough section, in the order given,
  ## which is the order they are matched in.
  let dev_server = if config == nil: nil else: config{"dev_server"}
  if dev_server == nil:
    return
  if dev_server.kind != JObject:
    raise newException(ForwardError, "dev_server must be a mapping")
  let forward = dev_server{"forward"}
  if forward == nil:
    return
  if forward.kind != JArray:
    fail("must be a list")
  for entry in forward:
    result.add read_forward(entry, env)

proc matches*(forward: Forward, path: string): bool =
  path == forward.path or path.startsWith(forward.path & "/") or
    forward.path == ""

proc unset*(forward: Forward): seq[string] =
  ## The variables a header is read from that have no value.
  for header in forward.headers:
    if header.env != "" and header.value == "":
      result.add header.env

proc describe*(forward: Forward): string =
  (if forward.path == "": "/" else: forward.path) & " to " & $forward.to

proc pass_on*(request: Request, forward: Forward) {.async.} =
  ## Sends the request to the forward's server with the same method, path,
  ## query, body and headers — Host and Origin included, as the browser sent
  ## them — and answers with what came back. A configured header replaces any
  ## the browser sent under that name. Redirects are passed back, not
  ## followed.
  let missing = forward.unset
  if missing.len > 0:
    warn "Not forwarding ", path = request.url.path, ": set ", missing.join(", "),
      {variables: missing}
    await request.respond(Http502, "Not forwarded: set " & missing.join(", ") &
      " for the requests acc dev forwards from " & forward.describe & ".\n",
      newHttpHeaders({"content-type": "text/plain; charset=utf-8"}))
    return

  let headers = newHttpHeaders()
  let not_sent = request.headers.not_passed_on
  for name, value in request.headers.pairs:
    if name.toLowerAscii notin not_sent:
      headers.add(name, value)
  for header in forward.headers:
    headers[header.name] = header.value

  var target = forward.to
  target.path = request.url.path
  target.query = request.url.query

  let client = newAsyncHttpClient(userAgent = "", maxRedirects = 0)
  var
    code = Http502
    body = ""
    answer = newHttpHeaders()
  try:
    let response = await client.request(target, request.reqMethod,
                                        request.body, headers)
    body = await response.body
    code = response.code
    let not_returned = response.headers.not_passed_on
    for name, value in response.headers.pairs:
      if name.toLowerAscii notin not_returned:
        answer.add(name, value)
    # The length of what a GET would return, where the body sent is empty.
    if request.reqMethod == HttpHead and response.headers.hasKey("content-length"):
      answer["content-length"] = response.headers["content-length"]
    debug "Forwarded ", http_method = $request.reqMethod, " ", path = request.url.path,
      ": ", code, {status_code: code.int}
  except CatchableError as e:
    warn "Cannot forward ", path = request.url.path, " to ", to = $forward.to,
      ": ", error = e.msg
    body = "Could not reach " & $forward.to & ": " & e.msg & "\n"
    answer = newHttpHeaders({"content-type": "text/plain; charset=utf-8"})
  finally:
    client.close()
  await request.respond(code, body, answer)
