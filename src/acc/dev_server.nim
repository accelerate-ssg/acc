## Development server: serve the rendered site, watch for changes,
## rebuild, and tell every connected browser tab to reload.
##
## Threading model — deliberately minimal:
##
##   One async dispatcher thread runs everything: the HTTP server, the
##   websocket connections, the change handler and the builds. Builds
##   block the dispatcher for their duration, which is fine for a dev
##   server and means none of this state needs locks or atomics.
##
##   The only second thread is the platform file watcher, which cannot
##   share the dispatcher. It communicates exclusively by sending Events
##   through a Channel; the dispatcher polls the channel. Nothing else
##   crosses threads.

import asynchttpserver, asyncdispatch, os, strutils, ws, random, sequtils, json, uri
import std/[sets, options]
when defined(windows):
  from std/winlean import WSAEADDRINUSE
else:
  from std/posix import EADDRINUSE

import ../accelerate
import ../accelerate/logger
import ../accelerate/portable_path
import ./fswatch

import ./dev_server/[forwards, mime_types, overlaps]

const
  reload_script = static_read "dev_server/force_reload.js"
  file_not_found = static_read "dev_server/file_not_found.html"
  chars = {'A'..'F','0'..'9'}.toSeq
  default_port = 1331
  port_scan_range = 10

var clients: seq[tuple[id: string, socket: WebSocket]]
  ## Every connected tab. Only touched from the dispatcher thread.

var site: Site
  ## The site being served, as above.

var overlap_report: OverlapReport
  ## The overlaps of content files reported so far, as above.

proc report_overlaps() {.gcsafe.} =
  ## Warn about values that more than one content file set: all of them after
  ## the first build, those that are new and say which are gone after another.
  {.cast(gcsafe).}:
    let found = site.content_overlaps(parse_unseen = true)
    for message in overlap_report.update(found, site.loaded_content,
                                         site.directories.root):
      if message.warning: warn message.text
      else: info message.text
    for problem in found.problems:
      warn problem_message(problem, site.directories.root)

proc generate_id() : string =
  result = ""
  for i in 0..7:
    result.add(chars[rand(15)])

proc html_tree_from_dir(dir: string, path_prefix: string = "/"): string =
  result = "<ul>\n"

  for path in walk_files(dir & "/*"):
    let
      file_name = path.substr(dir.len + 1)
      url = path_prefix & file_name

    result.add "<li class=\"file\"><span>📄 <a href=\"" & url & "\">" & file_name & "</a></span></li>\n"

  for dir_path in walk_dir(dir):
    if not dir_path.path.dir_exists:
      continue
    let relative_path = dir_path.path.substr(dir.len + 1).portable
    result.add "<li class=\"directory\"><input type=\"checkbox\"/><span>" & relative_path & "</span>\n"
    result.add html_tree_from_dir(dir_path.path, path_prefix & relative_path & "/")
    result.add "</li>\n"

  result.add "</ul>\n"

proc broadcast_reload() {.gcsafe.} =
  ## Tell every connected tab to reload, and forget the ones that are
  ## gone. Reloading pages close their sockets themselves; the next
  ## broadcast prunes them.
  {.cast(gcsafe).}:
    var open: seq[tuple[id: string, socket: WebSocket]] = @[]
    for client in clients:
      if client.socket.ready_state == Open:
        debug "Sending reload to tab ", tab = client.id
        async_check client.socket.send("reload")
        open.add(client)
      else:
        debug "Dropping closed tab ", tab = client.id
    clients = open

proc process_websocket(request: Request) {.async.} =
  ## One connection per open tab. The socket only exists so the server
  ## can push "reload"; whatever the client sends is drained and
  ## ignored.
  let
    id = generate_id()
    old_parsing_context = get_parsing_context()

  set_parsing_context("websocket " & id)

  try:
    var socket = await new_web_socket(request)
    debug "Tab connected: ", tab = id
    {.cast(gcsafe).}:
      clients.add((id, socket))
    await socket.send("connect")
    while socket.ready_state == Open:
      discard await socket.receive_str_packet()
  except WebSocketError:
    discard  # tabs close sockets when they navigate or reload
  finally:
    {.cast(gcsafe).}:
      for i in 0 ..< clients.len:
        if clients[i].id == id:
          clients.delete(i)
          break
    debug "Tab disconnected: ", tab = id
    set_parsing_context(old_parsing_context)

proc context_as_json(): string {.gcsafe.} =
  {.cast(gcsafe).}:
    result = $site.context

proc resolved(path: string): string =
  ## Absolute and normalized, and with symlinks resolved where the path
  ## exists. normalizedPath is purely lexical, so it collapses `..` but
  ## follows a symlink without noticing: a link inside the served root
  ## pointing at /etc would pass a lexical check and then be read.
  ## expandFilename needs the path to exist, hence the guard — most
  ## candidates do not exist, and for those lexical is all there is and all
  ## that is needed, since nothing will be read from them.
  result = path.absolutePath.normalizedPath
  try:
    if result.fileExists or result.dirExists:
      result = result.expandFilename
  except OSError, CatchableError:
    discard

proc is_contained_in(candidate, root: string): bool =
  ## Does `candidate` resolve to something inside `root`?
  ##
  ## The comparison is against `root & DirSep` so a sibling sharing a prefix
  ## — `/site/publicX` against a root of `/site/public` — is not mistaken
  ## for a child.
  if root.len == 0:
    return false
  let
    full_root = root.resolved
    full_candidate = candidate.resolved
  full_candidate == full_root or
    full_candidate.startsWith(full_root & $DirSep)

proc process_request( request: Request, root_dir: string, source_root: string ) {.async, gcsafe.} =
  var
    path: string
    status = Http200
    content = ""
    headers = {
      "content-type": "text/html; charset=utf-8",
      "cache-control": "no-store"
    }.newHttpHeaders()
    existing_file = false

  let
    about_context = request.url.path == "/about:context"
    # Browsers percent-encode non-ASCII paths; the files on disk are not.
    request_path = decodeUrl(request.url.path)
    # Each candidate carries the root it was built from. Pairing them is not
    # decoration: deriving the root afterwards by testing which one the
    # candidate starts with gets it wrong whenever one root is a prefix of
    # the other (a destination of `public/out` under a source of `public`),
    # and checks against the wider of the two.
    candidates = [
      (root_dir, root_dir / request_path),
      (root_dir, root_dir / request_path / "index.html"),
      (root_dir, root_dir / request_path & ".html"),
      (source_root, source_root / request_path)
    ]

  var refused = false
  for (root, local_path) in candidates:
    # Containment, not pattern matching: the decoded path is attacker
    # controlled, so a candidate is served only when it actually resolves
    # inside its own root. That covers `..`, an already-absolute request
    # path, and a symlink leaving the tree, without enumerating spellings.
    if not local_path.is_contained_in(root):
      refused = true
      continue
    path = local_path
    existing_file = fileExists(path)
    if existing_file:
      debug "Serving: ", file = path
      break

  # One line per request, not one per candidate: there are four candidates,
  # so a single probe used to log four warnings.
  if refused and not existing_file:
    warn "Refusing path outside the served roots: ", path = request_path

  if about_context:
    headers["content-type"] = "application/json; charset=utf-8"
    content = context_as_json()
  elif existing_file:
    let
      ext = split_file(path.to_lower()).ext
      mime_type = mime_types.get_or_default(ext)

    content = read_file(path)
    headers["content-type"] = mime_type & "; charset=utf-8"

    if ext == ".html" or ext == ".htm":
      # Inject the live reload script after the doctype, never before it: a
      # start tag while the parser is in its initial insertion mode drops the
      # document into quirks mode and the doctype is then ignored, which
      # changes how line boxes around inline images are measured. The parser
      # implies <html> and <head> around the script either way, so it still
      # ends up as the first child of <head>, same as before.
      let
        script = "<script>" & reload_script & "</script>"
        doctype_start = content[0 ..< min(content.len, 200)].to_lower().find("<!doctype")
        doctype_end = if doctype_start >= 0: content.find('>', doctype_start) else: -1

      if doctype_end >= 0:
        content = content[0 .. doctype_end] & script & content[doctype_end + 1 .. ^1]
      else: # No doctype, so the document is in quirks mode regardless
        content = script & content
  else:
    debug "Not found: ", path = request_path
    let
      file_tree = html_tree_from_dir(root_dir)

    content = file_not_found.replace("{reload_script}", reload_script).replace("{file_tree}", file_tree).replace("{file_tree_root}", root_dir.absolute_path )
    status = Http404

  await request.respond(status, content, headers)

proc handle_request( root_dir: string, source_root: string,
                     forwards: seq[Forward] ): (proc( request: Request) {.async, gcsafe.}) =
  return proc(request: Request) {.async, gcsafe.} =
    if request.url.path == "/ws":
      await process_websocket(request)
      return
    for forward in forwards:
      if forward.matches(request.url.path):
        await request.pass_on(forward)
        return
    await process_request(request, root_dir, source_root)

proc read_forwards(site: Site): seq[Forward] =
  ## Read once, at startup: a changed forward or variable takes a restart.
  try:
    result = read_forwards(site.config.genericConfig)
  except ForwardError as e:
    error e.msg, {error: e.msg}
    quit(1)
  for forward in result:
    info "Forwarding ", forward = forward.describe
    let missing = forward.unset
    if missing.len > 0:
      warn "Set ", missing.join(", "), " to forward ", forward = forward.describe,
        {variables: missing},
        "; until then its requests are answered with 502."

proc rebuild(changed, removed: seq[string]) {.gcsafe.} =
  ## Build the site again for a batch of watcher events, and tell every
  ## tab to reload when it succeeded.
  {.cast(gcsafe).}:
    let old_parsing_context = get_parsing_context()
    set_parsing_context("rebuild")

    let built = site.build(changed, removed)
    if built.failed:
      error "Rebuild failed: ", error = built.message
      error "Serving the previous build; fix the error and save to rebuild."
    else:
      broadcast_reload()
      # After the reload: parsing files again can take a while.
      report_overlaps()
    set_parsing_context(old_parsing_context)

proc watch_for_changes(channel: ptr Channel[Event]) {.async.} =
  ## Poll the watcher's channel. When something arrives, wait a moment
  ## and drain whatever else has queued, so an editor save that fires
  ## several events — or several files saved at once — becomes one
  ## rebuild of the whole batch instead of a build per event.
  while true:
    let (has_data, first) = channel[].tryRecv()
    if not has_data:
      await sleepAsync(50)
      continue

    var events = @[first]
    await sleepAsync(30)
    while true:
      let (more, event) = channel[].tryRecv()
      if not more:
        break
      events.add(event)

    var
      changed = initOrderedSet[string]()
      removed = initOrderedSet[string]()
    for event in events:
      let full = absolutePath(event.path)
      # Every rebuild writes the id, inside src when the output directory is,
      # and would set off the next one.
      if site.is_own_file(full):
        continue
      # A rename arrives as two events, the old path and the new one — on
      # inotify and the Windows backend as a matter of course. Classifying
      # both as changes left the vanished old path out of `removed`, so the
      # output its template used to produce stayed on disk. Existence is what
      # separates them, and it is also the right test for a delete that a
      # watcher reported as something else.
      if event.kind == etDelete or
         not (full.fileExists or full.dirExists):
        removed.incl(full)
      else:
        changed.incl(full)

    if changed.len == 0 and removed.len == 0:
      continue

    debug "Change detected: ", (changed.toSeq & removed.toSeq).join(", "),
      {changed_files: changed.toSeq, removed_files: removed.toSeq}
    rebuild(changed.toSeq, removed.toSeq)

proc accept_requests( server: AsyncHttpServer,
                      callback: proc (request: Request): Future[void] {.closure, gcsafe.}
                    ) {.async.} =
  ## The loop `serve` runs, without its listen. `serve` binds its own
  ## socket, which would drop the one bind_port chose and race another
  ## site for whatever port it landed on.
  while true:
    await server.accept_request(callback)

proc bind_port( server: AsyncHttpServer, requested: Option[int] ): Port =
  ## Called before the initial build, so the banner can name the port
  ## and a clash costs a line rather than a wasted render.
  ##
  ## An explicit --port is taken literally: it is used or nothing is,
  ## since a pinned port is usually one something else has to reach.
  ## Without one, scan upward for the first free port, which is what
  ## lets a second site be served while the first one runs.
  let
    first = requested.get(default_port)
    last = if requested.isSome: first else: first + port_scan_range - 1

  for candidate in first .. last:
    try:
      server.listen(Port(candidate))
      if candidate != first:
        info "Port ", requested_port = first, " is taken; serving on ",
          port = candidate, " instead."
      return Port(candidate)
    except OSError as e:
      # listen opens its socket before binding it, so a failed attempt
      # leaves one behind that the next candidate would not replace.
      server.close()
      # Winsock's codes do not overlap errno's, so a failed bind reports
      # a different number on each platform.
      let in_use = when defined(windows): WSAEADDRINUSE.int32
                   else: EADDRINUSE.int32
      if e.errorCode != in_use:
        error "Cannot listen on port ", port = candidate, ": ", error = e.msg
        quit(1)

  if requested.isSome:
    error "Port ", port = first, " is already in use. Omit --port to take the ",
      "first free one."
  else:
    error "No free port between ", first = first, " and ", last = last,
      ". Pass --port to choose one."
  quit(1)

proc dev_server*( served: Site, port: Option[int] ) =
  site = served
  var server = new_async_http_server()

  let
    current_dir = get_current_dir()
    dest_dir = site.directories.destination
    src_dir = site.directories.src
    content_dir = site.directories.content
    server_root_dir = if dest_dir != "": relative_path(dest_dir, current_dir) else: current_dir
    source_root = if src_dir != "": relative_path(src_dir, current_dir) else: current_dir

  randomize()

  let forwards = site.read_forwards()
  let bound_port = server.bind_port(port)

  # Sized from the message: the port is not a fixed four digits.
  let
    banner = "Starting development server at http://0.0.0.0:" & $bound_port.int
    rule = "═".repeat(banner.len + 4)
  info "╔" & rule & "╗"
  info "║  " & banner & "  ║", {port: bound_port.int}
  info "╚" & rule & "╝"

  # A broken template must not keep the dev server from starting: serve
  # whatever rendered, report the failure, and let the next file change
  # trigger a rebuild. The cache gives the first edit the same precision
  # as every later one.
  let built = site.build()
  if built.failed:
    error "Initial build failed: ", error = built.message
    error "Serving what rendered; fix the error and save to rebuild."
  else:
    report_overlaps()

  var channel: Channel[Event]
  channel.open()

  # Watch content alongside the sources, so a content edit rebuilds too.
  var watches = @[
    Watch(path: src_dir)
  ]
  if content_dir != "" and content_dir.dirExists:
    watches.add(Watch(path: content_dir))

  var watcherConfig = newWatcherConfig(watches, channel)

  # The watcher is the only other thread; it just feeds the channel.
  var watcherThread: Thread[ptr WatcherConfig]
  createThread(watcherThread, watch, addr watcherConfig)

  waitFor all(
    server.accept_requests(handle_request(server_root_dir, source_root, forwards)),
    watch_for_changes(watcherConfig.channel)
  )
