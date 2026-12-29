import ./fswatch/[types, support]
export types



when FileWatcherStrategy == "WindowsFileNotifyAPI":
  include fswatch/file_change_notification
elif FileWatcherStrategy == "FSEvent":
  include fswatch/fsevent
elif FileWatcherStrategy == "Kqueue":
  include fswatch/kqueue
elif FileWatcherStrategy == "Inotify":
  include fswatch/inotify
else:
  {.error: "No valid file watcher found for this platform".}



proc newWatcherConfig*(watches: seq[Watch], channel: var Channel[Event]): WatcherConfig =
  WatcherConfig(watches: watches, channel: channel.addr)
