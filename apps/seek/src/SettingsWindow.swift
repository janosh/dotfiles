import AppKit
import Carbon.HIToolbox
import UniformTypeIdentifiers

// === Settings ===

// Cmd+, in the panel edits these (SettingsWindow). --ui-check uses a throwaway domain.
let settings_domain = "dev.janosh.seek.ui-check"
let settings =
  CommandLine.arguments.contains { $0 == "--ui-check" || $0 == "--live-check" }
  ? UserDefaults(suiteName: settings_domain)! : .standard

struct Hotkey: Codable {
  let code: UInt32
  let modifiers: UInt32  // Carbon masks (cmdKey, ...)
  let label: String  // stored with the code: naming a key code needs the layout it was typed on
}

var stored_hotkey: Hotkey {
  get {
    settings.data(forKey: "hotkey").map { try! JSONDecoder().decode(Hotkey.self, from: $0) }
      ?? Hotkey(code: UInt32(kVK_Space), modifiers: UInt32(cmdKey), label: "⌘Space")
  }
  set { settings.set(try! JSONEncoder().encode(newValue), forKey: "hotkey") }
}

var editor_id: String {  // bundle identifier of the app Cmd+E opens results in
  get { settings.string(forKey: "editor") ?? "dev.zed.Zed" }
  set { settings.set(newValue, forKey: "editor") }
}

// Settings excludes as typed, one per line: a folder (~ for home) or a name at any depth.
var exclude_lines: [String] {
  get { settings.stringArray(forKey: "index_excludes") ?? [] }
  set { settings.set(newValue, forKey: "index_excludes") }
}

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
    contentRect: NSRect(x: 0, y: 0, width: 520, height: 300), styleMask: [.titled, .closable], backing: .buffered,
    defer: true)
  lazy var shortcut = NSButton(title: "", target: self, action: #selector(record_shortcut))
  lazy var editor = NSButton(title: "", target: self, action: #selector(choose_editor))
  lazy var add_button = NSButton(title: "Add Folders…", target: self, action: #selector(choose_folders))
  lazy var rescan_button = NSButton(title: "Rescan Now", target: self, action: #selector(rescan))
  let index_label = NSTextField(wrappingLabelWithString: "")
  let excludes_scroll = NSTextView.scrollableTextView()
  let message = NSTextField(wrappingLabelWithString: "")
  var monitor: Any?  // the key monitor while recording a shortcut
  var excludes: NSTextView { excludes_scroll.documentView as! NSTextView }

  init(controller: Controller) {
    self.controller = controller
    super.init()
    window.title = "Seek Settings"
    window.isReleasedWhenClosed = false
    window.delegate = self
    shortcut.toolTip = "Click, then press the new shortcut (Esc cancels)"
    rescan_button.toolTip = "Seek follows file changes as they happen and rescans everything every 6 hours."
    index_label.font = .systemFont(ofSize: 11)
    index_label.textColor = .secondaryLabelColor
    excludes_scroll.borderType = .bezelBorder
    excludes.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
    excludes.isRichText = false
    excludes.isAutomaticSpellingCorrectionEnabled = false  // it would "fix" folder names
    let note = NSTextField(
      wrappingLabelWithString:
        "One per line: a folder (~/Movies) or a name skipped at any depth (*.photoslibrary). Seek re-indexes when you leave this window."
    )
    note.font = .systemFont(ofSize: 11)
    note.textColor = .secondaryLabelColor
    message.textColor = .systemRed
    let label = { (text: String) in NSTextField(labelWithString: text) }
    let grid = NSGridView(views: [
      [label("Shortcut:"), shortcut], [label("Open with ⌘E:"), editor], [label("Don't index:"), excludes_scroll],
      [NSGridCell.emptyContentView, add_button],
      [NSGridCell.emptyContentView, note],
      [label("File index:"), rescan_button],
      [NSGridCell.emptyContentView, index_label],
      [NSGridCell.emptyContentView, message],
    ])
    grid.column(at: 0).xPlacement = .trailing
    grid.rowAlignment = .firstBaseline
    grid.row(at: 2).yPlacement = .top
    grid.rowSpacing = 10
    grid.translatesAutoresizingMaskIntoConstraints = false
    guard let content = window.contentView else { return }
    content.addSubview(grid)
    NSLayoutConstraint.activate([
      grid.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
      grid.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
      grid.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
      grid.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
      excludes_scroll.widthAnchor.constraint(equalToConstant: 380),
      excludes_scroll.heightAnchor.constraint(equalToConstant: 110),
      note.widthAnchor.constraint(equalToConstant: 380),
      index_label.widthAnchor.constraint(equalToConstant: 380), message.widthAnchor.constraint(equalToConstant: 380),
    ])
  }

  func load() {
    shortcut.title = stored_hotkey.label
    message.stringValue = ""
    excludes.string = exclude_lines.joined(separator: "\n")
    editor.title =
      NSWorkspace.shared.urlForApplication(withBundleIdentifier: editor_id)?.deletingPathExtension().lastPathComponent
      ?? "\(editor_id) (not installed)"
    controller.on_status = { [unowned self] in show_index() }
    show_index()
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
  @objc func record_shortcut() {
    controller.unregister_hotkey()
    shortcut.title = "Type a shortcut…"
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
    if controller.register_hotkey(hotkey) {
      stored_hotkey = hotkey
      message.stringValue = ""
    } else {
      message.stringValue = "Another app uses \(hotkey.label)."
    }
    stop_recording()
  }

  func stop_recording() {
    if let monitor { NSEvent.removeMonitor(monitor) }
    monitor = nil
    if !controller.register_hotkey(stored_hotkey) {
      message.stringValue =
        "Another app uses \(stored_hotkey.label) (Spotlight? install.sh turns its shortcut off): record another."
    }
    shortcut.title = stored_hotkey.label
  }

  @objc func choose_editor() {
    let picker = NSOpenPanel()
    picker.directoryURL = URL(fileURLWithPath: "/Applications")
    picker.allowedContentTypes = [.applicationBundle]
    picker.prompt = "Choose"
    picker.beginSheetModal(for: window) { [self] response in
      guard response == .OK, let id = picker.url.flatMap(Bundle.init(url:))?.bundleIdentifier else { return }
      editor_id = id
      load()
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

  func windowWillClose(_ notification: Notification) { controller.on_status = nil }

  func windowDidResignKey(_ notification: Notification) {
    if monitor != nil { stop_recording() }
    apply_excludes()
  }

  // Whether the excludes changed, which starts a reindex.
  @discardableResult func apply_excludes() -> Bool {
    let lines = excludes.string.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
      .filter { !$0.isEmpty }
    if lines == exclude_lines { return false }
    exclude_lines = lines
    controller.indexer.reindex()
    return true
  }
}
