import AppKit
import Carbon.HIToolbox
import UniformTypeIdentifiers

// === Settings ===

// What index.sh and the live watcher skip: folders, and globs at any depth. Besides exclude lines (~
// expanded, no trailing /) that is what the system, package managers, apps and caches fill
// (Cache_Data: Chromium's), including ~/.cache/seek, so that writing the index triggers no reindex.
func exclude_patterns(_ lines: [String]) -> [String] {
  [
    "/System", "/private", "/dev", "/cores", "/Library/Developer", "/opt/homebrew",
    "**/*.app/Contents", "**/*.bundle/*", "**/*.framework", "**/*.fcpbundle/*", "**/Library/pnpm",
    "**/Library/Containers", "**/Library/Group Containers", "*.noindex", "node_modules", ".git", "Caches", ".cache",
    ".Trash", "__pycache__", ".venv", "target", "DerivedData", ".npm", ".pnpm-store", ".rustup", ".cargo", ".vite-plus",
    ".svelte-kit", ".Spotlight-V100", ".fseventsd", ".Trashes", ".TemporaryItems", ".DocumentRevisions-V100",
    "Backups.backupdb", "Cache_Data", ".ruff_cache", ".mypy_cache", ".pytest_cache",
  ] + lines.map { ($0 as NSString).expandingTildeInPath }
}

// Connected drives, including cards in the built-in SD reader (internal but removable) and disk images
// (internal unknown). Skips hidden mounts (Recovery, Time Machine snapshots), network shares,
// /Volumes/Macintosh HD (a link to /) and Time Machine backups (backup_manifest.plist at the root),
// whose copy of the Mac would double the index: in: scans them on demand.
func mounted_drives() -> Set<String> {
  let keys: Set<URLResourceKey> = [.volumeIsInternalKey, .volumeIsLocalKey, .volumeIsRemovableKey]
  let urls = FileManager.default.mountedVolumeURLs(
    includingResourceValuesForKeys: Array(keys), options: .skipHiddenVolumes)
  return Set(
    (urls ?? []).compactMap { url -> String? in
      guard url.path.hasPrefix("/Volumes/"), !url.path.utf8.contains(10),
        let values = try? url.resourceValues(forKeys: keys)
      else { return nil }
      let is_drive =
        values.volumeIsLocal == true && (values.volumeIsInternal != true || values.volumeIsRemovable == true)
        && !FileManager.default.fileExists(atPath: url.path + "/backup_manifest.plist")
      return is_drive ? url.path : nil
    })
}

// keys whose character is blank, a control code or private use
let key_names: [Int: String] = [
  kVK_Space: "Space", kVK_Return: "↩", kVK_Tab: "⇥", kVK_Delete: "⌫", kVK_LeftArrow: "←", kVK_RightArrow: "→",
  kVK_DownArrow: "↓", kVK_UpArrow: "↑", kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5",
  kVK_F6: "F6", kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12",
]
let hotkey_modifier_keys: [(flag: NSEvent.ModifierFlags, carbon: Int, symbol: String)] = [
  (.control, controlKey, "⌃"), (.option, optionKey, "⌥"), (.shift, shiftKey, "⇧"), (.command, cmdKey, "⌘"),
]

// Nil without ⌘, ⌃ or ⌥: it would take that key from typing in every app.
func recorded_hotkey(_ event: NSEvent) -> Hotkey? {
  let code = Int(event.keyCode)
  let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
  if flags.isDisjoint(with: [.command, .control, .option]) { return nil }
  let held = hotkey_modifier_keys.filter { flags.contains($0.flag) }
  let key = key_names[code] ?? (event.characters(byApplyingModifiers: []) ?? "").uppercased()
  return Hotkey(
    code: UInt32(code), modifiers: UInt32(held.reduce(0) { $0 | $1.carbon }), label: held.map(\.symbol).joined() + key)
}

// === Settings window ===

// Shortcut and editor apply at once, excludes when the window loses focus.
final class SettingsWindow: NSObject, NSWindowDelegate {
  unowned let controller: Controller
  let window = NSWindow(
    contentRect: NSRect(x: 0, y: 0, width: 590, height: 580), styleMask: [.titled, .closable], backing: .buffered,
    defer: true)
  lazy var shortcut = NSButton(title: "", target: self, action: #selector(record_shortcut))
  lazy var editor = NSButton(title: "", target: self, action: #selector(choose_editor))
  let drawer = NSPopUpButton()
  lazy var drawer_shortcut = NSButton(title: "", target: self, action: #selector(record_shortcut))
  lazy var add_button = NSButton(title: "Add Folders…", target: self, action: #selector(choose_folders))
  lazy var rescan_button = NSButton(title: "Rescan Now", target: self, action: #selector(rescan))
  lazy var targets = SSHSettings(controller)
  lazy var preview_codes = NSButton(title: "Preview in Brave…", target: self, action: #selector(preview_otp))
  private var preview_timeout: DispatchWorkItem?
  let tabs = NSTabView()
  private var original_excludes: [String] = []
  let index_label = small_note()
  let excludes_scroll = NSTextView.scrollableTextView()
  let message = NSTextField(wrappingLabelWithString: "")
  var monitor: Any?  // the key monitor while recording a shortcut
  private var recording = Hotkey.Action.toggle  // which shortcut that is
  var excludes: NSTextView { excludes_scroll.documentView as! NSTextView }

  init(controller: Controller) {
    self.controller = controller
    super.init()
    window.title = "Seek Settings"
    window.isReleasedWhenClosed = false
    window.delegate = self
    for button in [shortcut, drawer_shortcut] { button.toolTip = "Click, then press the new shortcut (Esc cancels)" }
    rescan_button.toolTip = "Seek follows file changes as they happen and rescans everything every 6 hours."
    drawer.addItems(withTitles: DrawerSide.allCases.map(\.rawValue.capitalized))
    drawer.toolTip = "Appears at this screen edge when you drag files and keeps them until you drag them out again"
    drawer.target = self
    drawer.action = #selector(choose_drawer)
    excludes_scroll.borderType = .bezelBorder
    excludes.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
    excludes.isRichText = false
    excludes.isAutomaticSpellingCorrectionEnabled = false  // it would "fix" folder names
    let note = small_note(
      "One per line: a folder (~/Movies) or a name skipped at any depth (*.photoslibrary). Seek re-indexes when you leave this window."
    )
    message.textColor = .systemRed
    let label = { (text: String) in NSTextField(labelWithString: text) }
    let grid = NSGridView(views: [
      [label("Shortcut:"), shortcut], [label("Open with ⌘E:"), editor],
      [label("File drawer:"), NSStackView(views: [drawer, drawer_shortcut])],
      [label("Don't index:"), excludes_scroll],
      [NSGridCell.emptyContentView, add_button],
      [NSGridCell.emptyContentView, note],
      [label("File index:"), rescan_button],
      [NSGridCell.emptyContentView, index_label],
      [label("One-time codes:"), preview_codes],
    ])
    grid.column(at: 0).xPlacement = .trailing
    grid.rowAlignment = .firstBaseline
    grid.row(at: 3).yPlacement = .top
    grid.rowSpacing = 10
    grid.translatesAutoresizingMaskIntoConstraints = false
    guard let content = window.contentView else { return }
    let general = NSTabViewItem(identifier: "general")
    general.label = "General"
    general.view = NSView()
    general.view?.addSubview(grid)
    let ssh = NSTabViewItem(identifier: "ssh")
    ssh.label = "SSH Targets"
    ssh.view = targets.view
    tabs.addTabViewItem(general)
    tabs.addTabViewItem(ssh)
    let reveal = NSButton(title: "Show config.json", target: self, action: #selector(reveal_config))
    reveal.toolTip = controller.config_path
    for view in [tabs, message, reveal] {
      view.translatesAutoresizingMaskIntoConstraints = false
      content.addSubview(view)
    }
    guard let general_view = general.view else { return }
    NSLayoutConstraint.activate([
      tabs.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
      tabs.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
      tabs.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
      tabs.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -54),
      grid.topAnchor.constraint(equalTo: general_view.topAnchor, constant: 20),
      grid.centerXAnchor.constraint(equalTo: general_view.centerXAnchor),
      excludes_scroll.widthAnchor.constraint(equalToConstant: 380),
      excludes_scroll.heightAnchor.constraint(equalToConstant: 145),
      note.widthAnchor.constraint(equalToConstant: 380),
      index_label.widthAnchor.constraint(equalToConstant: 380),
      reveal.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 18),
      reveal.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),
      message.leadingAnchor.constraint(equalTo: reveal.trailingAnchor, constant: 8),
      message.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
      message.centerYAnchor.constraint(equalTo: reveal.centerYAnchor),
    ])
  }

  @objc func reveal_config() {
    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: controller.config_path)])
  }

  @objc func preview_otp() {
    if controller.brave_overlay.preview != nil { return stop_preview() }
    guard AXIsProcessTrusted() else {
      message.stringValue = "Use + to add /Applications/Seek.app under Device Control and Data Access (Accessibility)."
      NSWorkspace.shared.open(
        URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
      return
    }
    preview_codes.title = "Stop Preview"
    preview_timeout = after(120) { [weak self] in self?.stop_preview() }
    message.stringValue = "Preview for 2 minutes. Switch to Brave. No codes will be filled."
    controller.brave_overlay.preview = { [weak self] status in self?.message.stringValue = "Preview · " + status }
    if let brave = NSWorkspace.shared.runningApplications.first(where: {
      $0.executableURL?.path == BraveField.executable
    }) {
      NSApp.yieldActivation(to: brave)
      brave.activate()
    }
  }

  private func stop_preview() {
    preview_timeout?.cancel()
    controller.brave_overlay.preview = nil
    preview_codes.title = "Preview in Brave…"
    if message.stringValue.hasPrefix("Preview") { message.stringValue = "" }
  }

  func load() {
    controller.reload_config()
    refresh()
    controller.on_status = { [unowned self] in show_index() }
    show_index()
  }

  func refresh() {
    let config = controller.config
    if monitor == nil { show_shortcuts() }
    message.stringValue = controller.config_error ?? controller.hotkey_error ?? ""
    if lines == original_excludes || lines == config.index_excludes {
      original_excludes = config.index_excludes
      excludes.string = original_excludes.joined(separator: "\n")
    } else if config.index_excludes != original_excludes {
      message.stringValue = "Exclusions changed on disk. Reopen Settings to reload."
    }
    editor.title =
      NSWorkspace.shared.urlForApplication(withBundleIdentifier: config.editor)?.deletingPathExtension()
      .lastPathComponent
      ?? "\(config.editor) (not installed)"
    drawer.selectItem(at: DrawerSide.allCases.firstIndex(of: config.drawer ?? .right)!)
    targets.refresh()
  }

  @objc func choose_drawer() {
    let side = DrawerSide.allCases[drawer.indexOfSelectedItem]
    do { try controller.save_config { $0.drawer = side } } catch {
      refresh()
      message.stringValue = auth_message(error)
    }
  }

  func show_index() {
    let indexer = controller.indexer
    rescan_button.isEnabled = indexer.scan == nil
    let count = controller.index.map { "\($0.n_live.formatted()) paths" }
    let scanned = indexer.last_full_scan.map {
      "last full scan " + DateFormatter.localizedString(from: $0, dateStyle: .short, timeStyle: .short)
    }
    index_label.stringValue =
      indexer.scan != nil ? "Scanning…" : indexer.failure ?? [count, scanned].compactMap { $0 }.joined(separator: ", ")
  }

  // Excludes typed just before count too.
  @objc func rescan() { if !apply_excludes() { controller.indexer.reindex() } }

  // Unregisters the hotkey while recording, so pressing the current one records it instead of firing.
  @objc func record_shortcut(_ button: NSButton) {
    if monitor != nil { stop_recording() }
    recording = button === shortcut ? .toggle : .drawer
    controller.unregister_hotkey(recording)
    button.title = "Type a shortcut…"
    message.stringValue = ""
    monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown]) { [unowned self] event in
      if event.type == .leftMouseDown {
        stop_recording()
        return event
      }
      record(event)
      return nil
    }
  }

  func record(_ event: NSEvent) {
    if event.keyCode == UInt16(kVK_Escape) { return stop_recording() }
    guard let hotkey = recorded_hotkey(event) else {
      message.stringValue = "A shortcut needs ⌘, ⌃ or ⌥."
      return
    }
    if controller.register_hotkey(hotkey, for: recording) {
      do {
        try controller.save_config { if recording == .toggle { $0.hotkey = hotkey } else { $0.drawer_hotkey = hotkey } }
      } catch { message.stringValue = auth_message(error) }
    } else {
      message.stringValue = controller.hotkey_error ?? ""
    }
    stop_recording()
  }

  func stop_recording() {
    if let monitor { NSEvent.removeMonitor(monitor) }
    monitor = nil
    let config = controller.config
    if !controller.register_hotkey(recording == .toggle ? config.hotkey : config.active_drawer_hotkey, for: recording) {
      message.stringValue = controller.hotkey_error ?? ""
    }
    show_shortcuts()
  }

  private func show_shortcuts() {
    let drawer_hotkey = controller.config.active_drawer_hotkey
    shortcut.title = controller.config.hotkey.label
    drawer_shortcut.title = drawer_hotkey?.label ?? ""
    drawer_shortcut.isHidden = drawer_hotkey == nil
  }

  @objc func choose_editor() {
    let picker = NSOpenPanel()
    picker.directoryURL = URL(fileURLWithPath: "/Applications")
    picker.allowedContentTypes = [.applicationBundle]
    picker.prompt = "Choose"
    picker.beginSheetModal(for: window) { [self] response in
      guard response == .OK, let id = picker.url.flatMap(Bundle.init(url:))?.bundleIdentifier else { return }
      do { try controller.save_config { $0.editor = id } } catch { message.stringValue = auth_message(error) }
    }
  }

  @objc func choose_folders() {
    let picker = NSOpenPanel()
    picker.canChooseFiles = false
    picker.canChooseDirectories = true
    picker.allowsMultipleSelection = true
    picker.prompt = "Don't Index"
    picker.beginSheetModal(for: window) { [self] response in
      if response == .OK { add(folders: picker.urls) }
    }
  }

  func add(folders: [URL]) {
    excludes.string += folders.map { "\n" + ($0.path as NSString).abbreviatingWithTildeInPath }.joined()
    apply_excludes()
  }

  func windowShouldClose(_ sender: NSWindow) -> Bool {
    guard targets.dirty else { return true }
    let alert = NSAlert()
    alert.messageText = "Discard unsaved SSH target edits?"
    alert.addButton(withTitle: "Keep Editing")
    alert.addButton(withTitle: "Discard")
    guard alert.runModal() == .alertSecondButtonReturn else { return false }
    targets.refresh(force: true)
    return true
  }

  func windowWillClose(_ notification: Notification) {
    controller.on_status = nil
    if original_excludes != controller.config.index_excludes {
      excludes.string = controller.config.index_excludes.joined(separator: "\n")
    }
  }

  func windowDidResignKey(_ notification: Notification) {
    if monitor != nil { stop_recording() }
    apply_excludes()
  }

  private var lines: [String] {
    excludes.string.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
      .filter { !$0.isEmpty }
  }

  @discardableResult func apply_excludes() -> Bool {
    let draft = lines
    guard draft != original_excludes else { return false }
    guard original_excludes == controller.config.index_excludes else {
      message.stringValue = "Exclusions changed on disk. Reopen Settings to reload."
      return false
    }
    do {
      try controller.save_config { $0.index_excludes = draft }
      return true
    } catch { message.stringValue = auth_message(error); return false }
  }
}
