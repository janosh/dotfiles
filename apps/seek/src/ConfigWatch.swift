import AppKit

// Watch the directory for atomic saves and the inode for in-place edits.
final class ConfigWatch {
  private let path: String
  private let changed: () -> Void
  private var directory: DispatchSourceFileSystemObject?
  private var file: DispatchSourceFileSystemObject?
  private var pending: DispatchWorkItem?

  init(path: String, changed: @escaping () -> Void) throws {
    self.path = path
    self.changed = changed
    directory = observe((path as NSString).deletingLastPathComponent)
    guard directory != nil else { throw AuthError("Cannot watch the Seek configuration folder") }
    file = observe(path)
  }

  private func observe(_ target: String) -> DispatchSourceFileSystemObject? {
    let descriptor = open(target, O_EVTONLY | O_CLOEXEC | O_NOFOLLOW)
    guard descriptor >= 0 else { return nil }
    let source = DispatchSource.makeFileSystemObjectSource(
      fileDescriptor: descriptor, eventMask: [.write, .attrib, .rename, .delete], queue: .main)
    source.setCancelHandler { close(descriptor) }
    source.setEventHandler { [weak self] in
      guard let self else { return }
      pending?.cancel()
      pending = after(0.12) { [weak self] in
        guard let self else { return }
        file?.cancel()
        file = observe(path)
        changed()
      }
    }
    source.resume()
    return source
  }

  deinit {
    directory?.cancel()
    file?.cancel()
    pending?.cancel()
  }
}

extension Controller {
  func watch_config() {
    do {
      config_watch = try ConfigWatch(path: config_path) { [weak self] in self?.reload_config() }
      reload_config()
    } catch { config_error = auth_message(error) }
  }

  func reload_config() {
    let old = config
    let previous_error = config_error
    do {
      let next = try SeekConfig.read(config_path)
      config_error = nil
      config = next
      let drawer_changed = next.active_drawer_hotkey != old.active_drawer_hotkey
      if drawer_changed { unregister_hotkey(.drawer) }  // the two may swap keys
      if next.hotkey != old.hotkey { register_hotkey(next.hotkey) }
      if drawer_changed { register_hotkey(next.active_drawer_hotkey, for: .drawer) }
      if next.drawer != old.drawer { drawer.update() }
      if next.index_excludes != old.index_excludes {
        stop_folder_scan()
        indexer.reindex()
      }
    } catch { config_error = auth_message(error) }
    guard config != old || config_error != previous_error else { return }
    settings_window.refresh()
    if config.ssh != old.ssh || config.index_excludes != old.index_excludes { index_changed() }
    update_status()
  }

  func save_config(_ edit: (inout SeekConfig) -> Void) throws {
    var next = config
    edit(&next)
    try next.save(to: config_path, replacing: config)
    reload_config()
    if let config_error { throw AuthError(config_error) }
  }
}
