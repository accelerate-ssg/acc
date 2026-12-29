const
  supportsWindows = defined(windows)
  supportsMacOSX = defined(macosx)
  supportsLinux = defined(linux)

proc supportsWindowsFileNotifyAPI(): bool {.compileTime.} =
  when supportsWindows:
    result = true
  else:
    result = false

proc supportsFSEvent(): bool {.compileTime.} =
  when supportsMacOSX:
    const fsEventSupported = compiles:
      {.passL: "-framework CoreServices -framework CoreFoundation".}
      {.passC: "-x objective-c".}
      proc CFRunLoopRun() {.importc.}
    result = fsEventSupported
  else:
    result = false

proc supportsKqueue(): bool {.compileTime.} =
  when supportsMacOSX or defined(bsd):
    const kqueueSupported = compiles:
      proc kqueue(): cint {.importc, header: "<sys/event.h>".}
      proc kevent(kq: cint, changelist: pointer, nchanges: cint,
                  eventlist: pointer, nevents: cint, timeout: pointer): cint
                  {.importc, header: "<sys/event.h>".}
    result = kqueueSupported
  else:
    result = false

proc supportsInotify(): bool {.compileTime.} =
  when supportsLinux:
    const inotifySupported = compiles:
      import posix
      proc inotify_init(): cint {.importc, header: "<sys/inotify.h>".}
    result = inotifySupported
  else:
    result = false

proc chooseFileWatcherStrategy(): string {.compileTime.} =
  if supportsWindowsFileNotifyAPI():
    return "WindowsFileNotifyAPI"
  elif supportsFSEvent():
    return "FSEvent"
  elif supportsKqueue():
    return "Kqueue"
  elif supportsInotify():
    return "Inotify"
  else:
    return "Unsupported"

const FileWatcherStrategy* = chooseFileWatcherStrategy()
