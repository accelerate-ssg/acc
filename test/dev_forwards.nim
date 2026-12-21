## The dev server's forwards: what acc.yaml may say, and a request passed on
## to another server and back.

import std/[asyncdispatch, asynchttpserver, httpclient, json, net, strutils,
            tables, unittest, uri]

import acc/dev_server/forwards

proc variables(values: openArray[(string, string)]): proc (name: string): string =
  let table = values.toTable
  result = proc (name: string): string = table.getOrDefault(name)

proc forwards_of(yaml_as_json: string,
                 env = variables([])): seq[Forward] =
  read_forwards(parseJson(yaml_as_json), env)

proc fails(yaml_as_json: string, text: string): bool =
  try:
    discard forwards_of(yaml_as_json)
    false
  except ForwardError as e:
    if text notin e.msg:
      echo "  message was: ", e.msg
    text in e.msg

suite "Forwards in the config":
  test "none when the section or the list is absent":
    check forwards_of("{}").len == 0
    check forwards_of("""{"dev_server": {}}""").len == 0

  test "a path, a server and headers":
    let forwards = forwards_of("""{"dev_server": {"forward": [
      {"path": "/api/", "to": "http://127.0.0.1:3000",
       "headers": {"Service-Key": {"env": "SERVICE_KEY"}, "Version": 2}}
    ]}}""", variables([("SERVICE_KEY", "secret")]))
    check forwards.len == 1
    check forwards[0].path == "/api"
    check $forwards[0].to == "http://127.0.0.1:3000"
    check forwards[0].headers[0].name == "Service-Key"
    check forwards[0].headers[0].value == "secret"
    check forwards[0].headers[0].env == "SERVICE_KEY"
    check forwards[0].headers[1].value == "2"
    check forwards[0].unset.len == 0

  test "an unset variable is reported, not an error":
    let forwards = forwards_of("""{"dev_server": {"forward": [
      {"path": "/api", "to": "http://127.0.0.1:3000",
       "headers": {"Service-Key": {"env": "SERVICE_KEY"}}}]}}""")
    check forwards[0].unset == @["SERVICE_KEY"]

  test "matches whole path segments":
    let forward = forwards_of("""{"dev_server": {"forward": [
      {"path": "/api/", "to": "http://127.0.0.1:3000"}]}}""")[0]
    check forward.matches("/api")
    check forward.matches("/api/")
    check forward.matches("/api/orders/1")
    check not forward.matches("/apiary")
    check not forward.matches("/")

  test "a path of / matches everything":
    let forward = forwards_of("""{"dev_server": {"forward": [
      {"path": "/", "to": "http://127.0.0.1:3000"}]}}""")[0]
    check forward.matches("/")
    check forward.matches("/anything")

  test "what is refused, and why":
    check fails("""{"dev_server": []}""", "dev_server must be a mapping")
    check fails("""{"dev_server": {"forward": {}}}""", "must be a list")
    check fails("""{"dev_server": {"forward": ["/api"]}}""", "must be a mapping")
    check fails("""{"dev_server": {"forward": [{"to": "http://a"}]}}""",
                "needs a 'path' starting with /")
    check fails("""{"dev_server": {"forward": [{"path": "api", "to": "http://a"}]}}""",
                "needs a 'path' starting with /")
    check fails("""{"dev_server": {"forward": [{"path": "/api"}]}}""",
                "needs a 'to'")
    check fails("""{"dev_server": {"forward": [{"path": "/api", "to": "127.0.0.1:3000"}]}}""",
                "must be an http:// or https:// address")
    check fails("""{"dev_server": {"forward": [{"path": "/api", "to": "http://a/v1"}]}}""",
                "without a path")
    when not defined(ssl):
      check fails("""{"dev_server": {"forward": [{"path": "/api", "to": "https://a"}]}}""",
                  "built without TLS")
    check fails("""{"dev_server": {"forward": [{"path": "/api", "to": "http://a",
                  "headers": ["Key"]}]}}""", "'headers' must be a mapping")
    check fails("""{"dev_server": {"forward": [{"path": "/api", "to": "http://a",
                  "headers": {"Key": {"file": "key.txt"}}}]}}""",
                "must be a value or { env: VARIABLE }")
    check fails("""{"dev_server": {"forward": [{"path": "/api", "to": "http://a",
                  "headers": {"Key": "a\r\nInjected: yes"}}]}}""",
                "contains a line break")

proc free_port(): Port =
  let socket = newSocket()
  socket.bindAddr(Port(0), "127.0.0.1")
  result = socket.getLocalAddr()[1]
  socket.close()

suite "A forwarded request":
  test "keeps method, path, query, body, Host and Origin, and sets the headers":
    let
      upstream_port = free_port()
      front_port = free_port()
      upstream = newAsyncHttpServer()
      front = newAsyncHttpServer()
      forward = forwards_of("""{"dev_server": {"forward": [
        {"path": "/api/", "to": "http://127.0.0.1:""" & $upstream_port.int & """",
         "headers": {"Service-Key": {"env": "SERVICE_KEY"}}}]}}""",
        variables([("SERVICE_KEY", "the key")]))[0]

    var seen: JsonNode
    proc answer(request: Request) {.async, gcsafe.} =
      {.cast(gcsafe).}:
        seen = %*{
          "method": $request.reqMethod, "path": request.url.path,
          "query": request.url.query, "body": request.body,
          "host": $request.headers.getOrDefault("host"),
          "origin": $request.headers.getOrDefault("origin"),
          "key": $request.headers.getOrDefault("service-key"),
          "keys": request.headers.table.getOrDefault("service-key").len,
        }
      await request.respond(Http201, """{"ok":true}""", newHttpHeaders({
        "content-type": "application/json", "location": "/api/orders/1"}))

    proc pass(request: Request) {.async, gcsafe.} =
      {.cast(gcsafe).}:
        await request.pass_on(forward)

    upstream.listen(upstream_port, "127.0.0.1")
    front.listen(front_port, "127.0.0.1")
    asyncCheck upstream.acceptRequest(answer)
    asyncCheck front.acceptRequest(pass)

    let client = newAsyncHttpClient(maxRedirects = 0)
    client.headers = newHttpHeaders({
      "Host": "shop.localhost:1331", "Origin": "http://shop.localhost:1331",
      "Content-Type": "application/json", "Service-Key": "from the browser"})
    let response = waitFor client.request(
      "http://127.0.0.1:" & $front_port.int & "/api/orders?draft=1",
      HttpPost, """{"lines":[]}""")
    let body = waitFor response.body
    client.close()
    upstream.close()
    front.close()

    check response.code == Http201
    check body == """{"ok":true}"""
    check response.headers["location"] == "/api/orders/1"
    check response.headers["content-type"] == "application/json"
    check seen["method"].getStr == "POST"
    check seen["path"].getStr == "/api/orders"
    check seen["query"].getStr == "draft=1"
    check seen["body"].getStr == """{"lines":[]}"""
    check seen["host"].getStr == "shop.localhost:1331"
    check seen["origin"].getStr == "http://shop.localhost:1331"
    check seen["key"].getStr == "the key"
    check seen["keys"].getInt == 1

  test "drops the headers Connection names, both ways, and keeps a HEAD's length":
    let
      upstream_port = free_port()
      front_port = free_port()
      upstream = newAsyncHttpServer()
      front = newAsyncHttpServer()
      forward = forwards_of("""{"dev_server": {"forward": [
        {"path": "/", "to": "http://127.0.0.1:""" & $upstream_port.int & """"}]}}""")[0]

    var seen: seq[string]
    proc answer(request: Request) {.async, gcsafe.} =
      {.cast(gcsafe).}:
        for name, _ in request.headers.pairs:
          seen.add name.toLowerAscii
      await request.respond(Http200, "", newHttpHeaders({
        "connection": "X-Back", "x-back": "1", "x-kept": "1",
        "content-length": "1234"}))

    proc pass(request: Request) {.async, gcsafe.} =
      {.cast(gcsafe).}:
        await request.pass_on(forward)

    upstream.listen(upstream_port, "127.0.0.1")
    front.listen(front_port, "127.0.0.1")
    asyncCheck upstream.acceptRequest(answer)
    asyncCheck front.acceptRequest(pass)

    let client = newAsyncHttpClient()
    client.headers = newHttpHeaders({
      "Connection": "keep-alive, X-Hop", "X-Hop": "1", "X-Sent": "1"})
    let response = waitFor client.request(
      "http://127.0.0.1:" & $front_port.int & "/file.zip", HttpHead)
    client.close()
    upstream.close()
    front.close()

    check response.code == Http200
    check "x-hop" notin seen
    check "x-sent" in seen
    check not response.headers.hasKey("x-back")
    check response.headers.hasKey("x-kept")
    check response.headers["content-length"] == "1234"

  test "a server that does not answer is a 502":
    let
      front_port = free_port()
      front = newAsyncHttpServer()
      forward = forwards_of("""{"dev_server": {"forward": [
        {"path": "/api", "to": "http://127.0.0.1:""" & $free_port().int & """"}]}}""")[0]

    proc pass(request: Request) {.async, gcsafe.} =
      {.cast(gcsafe).}:
        await request.pass_on(forward)

    front.listen(front_port, "127.0.0.1")
    asyncCheck front.acceptRequest(pass)
    let client = newAsyncHttpClient()
    let response = waitFor client.get("http://127.0.0.1:" & $front_port.int & "/api/x")
    let body = waitFor response.body
    client.close()
    front.close()

    check response.code == Http502
    check "Could not reach" in body

  test "an unset variable is a 502 that names it":
    let
      front_port = free_port()
      front = newAsyncHttpServer()
      forward = forwards_of("""{"dev_server": {"forward": [
        {"path": "/api", "to": "http://127.0.0.1:1",
         "headers": {"Service-Key": {"env": "SERVICE_KEY"}}}]}}""")[0]

    proc pass(request: Request) {.async, gcsafe.} =
      {.cast(gcsafe).}:
        await request.pass_on(forward)

    front.listen(front_port, "127.0.0.1")
    asyncCheck front.acceptRequest(pass)
    let client = newAsyncHttpClient()
    let response = waitFor client.get("http://127.0.0.1:" & $front_port.int & "/api/x")
    let body = waitFor response.body
    client.close()
    front.close()

    check response.code == Http502
    check "set SERVICE_KEY" in body
