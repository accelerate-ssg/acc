## Which backend watches files, chosen by platform. macOS uses kqueue;
## fsevent.nim is kept but not selected.
const FileWatcherStrategy* =
  when defined(windows): "WindowsFileNotifyAPI"
  elif defined(macosx) or defined(bsd): "Kqueue"
  elif defined(linux): "Inotify"
  else: "Unsupported"
