import AppKit
import Carbon.HIToolbox
import Quartz

// Swift's own prints nothing in optimised builds.
private func precondition(_ passed: Bool, line: UInt = #line) {
  if !passed { fail("tests/seek_ui.swift:\(line): check failed") }
}

// A suite of its own would leave a file in ~/Library/Preferences, whatever CFFIXED_USER_HOME says.
private final class MemoryDefaults: UserDefaults {
  var stored: [String: Any] = [:]
  override func stringArray(forKey key: String) -> [String]? { stored[key] as? [String] }
  override func set(_ value: Any?, forKey key: String) { stored[key] = value }
  override func removeObject(forKey key: String) { stored[key] = nil }
}

// Drives the panel and Settings in a throwaway home and prints what the tests compare, so
// that a crash in code the other CLI modes never reach fails them. The menu must not take Backspace, or
// Settings text could not delete a line, and panel actions must be off while the panel is hidden.
func run_ui_check(_ controller: Controller) -> Never {
  // it writes a usage store
  if NSHomeDirectory() == String(cString: getpwuid(getuid()).pointee.pw_dir) {
    fail("--ui-check needs CFFIXED_USER_HOME")
  }
  controller.history_store = MemoryDefaults()
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  controller.config_path = folder.appendingPathComponent("config.json").path
  try! controller.config.save(to: controller.config_path)
  controller.build_panel()
  controller.panel.layoutIfNeeded()
  if let help_view = controller.help.documentView as? NSTextView, let layout = help_view.layoutManager,
    let container = help_view.textContainer
  {
    layout.ensureLayout(for: container)
    let height = layout.usedRect(for: container).height + 2 * help_view.textContainerInset.height
    print(height <= controller.help.contentSize.height ? "help fits" : "help scrolls: \(height)")
  }
  let index = PathIndex(bytes: Array("/a/x.txt\n\(NSHomeDirectory())/b c/\n".utf8))
  controller.settings_topics = [
    SettingsTopic(title: "Actions", pane: nil, url: URL(string: "x:a")!, title_words: ["actions"], keywords: [])
  ]
  for query in ["", "2+3", "act", "actions"] {
    controller.show_results(
      [Hit(idx: 0, score: 0, length: 8), Hit(idx: 1, score: 0, length: 4)], in: index, query: query, match_count: 2)
    let titles = (0..<controller.n_rows).map { row -> String in
      _ = controller.table.rowView(atRow: row, makeIfNecessary: true)
      let cell = controller.table.view(atColumn: 0, row: row, makeIfNecessary: true) as? ResultCell
      return (cell?.title.stringValue ?? "?") + (controller.table.selectedRowIndexes.contains(row) ? "*" : "")
    }
    print("rows for '\(query)':", titles.joined(separator: ", "))
    let picked = [1, 1, 1, -1, -1, -1, -1].map { (delta: Int) -> String in
      controller.move_selection(delta)
      return controller.answer_selected ? "answer" : "\(controller.selected_paths.count)"
    }
    print("arrows:", picked.joined(separator: " "))
    controller.extend_selection(1)
  }
  controller.show_results([Hit(idx: 1, score: 0, length: 4)], in: index, query: "", match_count: 1)
  controller.field.stringValue = ".pdf b -old -\"x y"
  precondition(controller.press("insertTab:"))
  print(controller.field.stringValue)
  for _ in 0..<4 {
    precondition(controller.press("insertBacktab:"))
    print(controller.field.stringValue)
  }
  controller.build_menu()
  for flags: NSEvent.ModifierFlags in [.command, [.command, .shift]] {
    let delete = key_event("\u{8}", kVK_Delete, flags)
    print(
      "menu takes it:", NSApp.mainMenu?.performKeyEquivalent(with: delete) == true, "clears:", clears_recents(delete))
  }
  print(
    "panel actions while hidden:",
    controller.validateMenuItem(NSMenuItem(title: "", action: #selector(Controller.open_in_editor), keyEquivalent: "")))
  let generation = controller.generation.current()
  controller.indexer.use(index)
  print("deferred hidden search:", controller.results_index == nil && controller.generation.current() == generation)
  check_editing(controller)
  check_drawer(controller)
  check_known_dates()
  let indexer = controller.indexer
  // as if a scan ran, so that new excludes only queue one
  indexer.scan = (Process(), [])
  let window = controller.settings_window
  let visible = CGRect(x: -1000, y: 30, width: 1000, height: 900)
  let size = CGSize(width: 312, height: 66)
  func origin(_ x_pos: CGFloat, _ y_pos: CGFloat) -> CGPoint? {
    BraveOverlay.origin(field: CGRect(x: x_pos, y: y_pos, width: 100, height: 32), size: size, screen: visible)
  }
  precondition(origin(-900, 200) == CGPoint(x: -900, y: 238))
  precondition(origin(-900, 880) == CGPoint(x: -900, y: 808))
  precondition(origin(-160, 45) == CGPoint(x: -312, y: 83))
  precondition(origin(100, 200) == nil)
  let overlay = controller.brave_overlay
  func check_corners() {
    let surface = overlay.panel.contentView!
    let bitmap = surface.bitmapImageRepForCachingDisplay(in: surface.bounds)!
    surface.cacheDisplay(in: surface.bounds, to: bitmap)
    for column in [0, bitmap.pixelsWide - 1] {
      for row in [0, bitmap.pixelsHigh - 1] {
        precondition(bitmap.colorAt(x: column, y: row)?.alphaComponent == 0)
      }
    }
    precondition(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2)?.alphaComponent == 1)
  }
  let app = AXUIElementCreateApplication(getpid())
  let page = AXUIElementCreateSystemWide()
  let field = BraveField(element: app, page: page, host: "login.example.org")
  let screen = NSScreen.screens.first!
  let anchor = CGRect(x: screen.visibleFrame.midX, y: screen.frame.midY, width: 120, height: 32)
  let buttons = overlay.panel.contentView!.subviews.compactMap { $0 as? NSButton }
  overlay.present(field, frame: anchor, choices: [])
  check_corners()
  precondition(overlay.panel.isVisible && !overlay.panel.canBecomeKey && !overlay.panel.canBecomeMain)
  let choose = buttons.first { $0.title == "Choose token…" }!
  precondition(!choose.isHidden && choose.acceptsFirstMouse(for: nil))
  let compact = overlay.panel.contentView!
  precondition(choose.frame == compact.bounds)
  precondition(compact.hitTest(NSPoint(x: 292, y: 46)) === buttons.first { $0.toolTip == "Dismiss" })
  for point in [NSPoint(x: 28, y: 33), NSPoint(x: 97, y: 42), NSPoint(x: 99, y: 16)] {
    precondition(compact.hitTest(point) === choose)
  }
  func row_background() -> [NSColor] {
    let bitmap = compact.bitmapImageRepForCachingDisplay(in: compact.bounds)!
    compact.cacheDisplay(in: compact.bounds, to: bitmap)
    return [5, bitmap.pixelsWide / 2, bitmap.pixelsWide - 6].map {
      bitmap.colorAt(x: $0, y: bitmap.pixelsHigh / 2)!
    }
  }
  let normal = row_background()
  let enter = NSEvent.enterExitEvent(
    with: .mouseEntered, location: .zero, modifierFlags: [], timestamp: 0,
    windowNumber: overlay.panel.windowNumber, context: nil, eventNumber: 1, trackingNumber: 0, userData: nil)!
  choose.mouseEntered(with: enter)
  let hover = row_background()
  precondition(zip(hover, normal).allSatisfy { $0 != $1 })
  check_corners()
  choose.highlight(true)
  precondition(row_background() != hover)
  choose.highlight(false)
  choose.mouseExited(with: enter)
  precondition(row_background() == normal)
  overlay.show_approval_progress()
  precondition(!choose.isEnabled && choose.title.contains("Touch ID") && overlay.panel.isVisible)
  overlay.hide()
  overlay.present(field, frame: anchor, choices: [])
  precondition(choose.isEnabled && choose.title == "Choose token…")
  buttons.first { $0.toolTip == "Dismiss" }!.performClick(nil)
  precondition(!overlay.panel.isVisible && !controller.auth_active)
  let personal = PairingAccount(slot: 4, issuer: "Example", label: "Personal")
  let work = PairingAccount(slot: 1, issuer: "Example", label: "Work")
  let unrelated = PairingAccount(slot: 3, issuer: "Other", label: "Personal")
  overlay.present(field, frame: anchor, choices: [], unpaired: [unrelated, personal])
  check_corners()
  let picker = overlay.panel.contentView!
  let menu = picker.subviews.compactMap { $0 as? NSPopUpButton }.first!
  let actions = picker.subviews.compactMap { $0 as? NSButton }
  let confirm = actions.first { $0.title == "Pair & Fill" }!
  let cancel = actions.first { $0.title == "Cancel" }!
  precondition(confirm.frame.minX - cancel.frame.maxX == 12 && confirm.frame.width <= 100 && cancel.frame.width <= 80)
  let suggestion = picker.subviews.compactMap { $0 as? NSTextField }.first { $0.stringValue == "Suggested" }!
  precondition(!suggestion.isHidden && !menu.title.contains("Suggested"))
  precondition(menu.itemArray.map { $0.representedObject as? PairingAccount } == [nil, personal, unrelated])
  precondition(menu.selectedItem?.representedObject as? PairingAccount == personal && confirm.isEnabled)
  precondition(picker.subviews.allSatisfy { picker.bounds.contains($0.frame) })
  precondition(
    picker.subviews.compactMap { $0 as? NSTextField }.contains { $0.stringValue == "Pair with " + field.host })
  cancel.performClick(nil)
  precondition(!controller.auth_active && menu.numberOfItems == 0 && !overlay.panel.isVisible)
  for available in [[personal, work], [unrelated]] {
    overlay.present(field, frame: anchor, choices: [5], unpaired: available)
    precondition(menu.indexOfSelectedItem == 0 && !confirm.isEnabled && suggestion.isHidden)
    precondition(menu.itemArray.filter { $0.image != nil }.count == (available == [unrelated] ? 0 : 2))
    overlay.choose()
    precondition(!controller.auth_active && overlay.panel.contentView === picker)
    menu.selectItem(at: 1)
    menu.sendAction(menu.action, to: menu.target)
    precondition(confirm.isEnabled)
    precondition(suggestion.isHidden == (available == [unrelated]))
    overlay.present(field, frame: anchor, choices: [5])
    precondition(menu.selectedItem?.representedObject as? PairingAccount == available.first)
    cancel.performClick(nil)
  }
  overlay.preview = { _ in }
  overlay.present(field, frame: anchor, choices: [])
  precondition(!confirm.isEnabled && menu.numberOfItems == 3)
  overlay.choose()
  precondition(!controller.auth_active)
  overlay.preview = nil
  precondition(menu.numberOfItems == 0 && !overlay.panel.isVisible)
  overlay.present(field, frame: anchor, choices: [3, 5])
  overlay.pending?.cancel()  // a slow click must not let it look for the field
  let fill = buttons.first { $0.title == "Fill code · Token 3" }!
  let next = buttons.first { $0.toolTip == "Next token" }!
  precondition(!next.isHidden)
  next.performClick(nil)
  overlay.present(field, frame: anchor, choices: [3, 5])
  overlay.pending?.cancel()
  precondition(fill.title == "Fill code · Token 5")
  next.performClick(nil)
  precondition(fill.title == "Fill code · Token 3")
  buttons.first { $0.toolTip == "Dismiss" }!.performClick(nil)
  precondition(!overlay.panel.isVisible && !controller.auth_active)
  window.load()
  window.window.contentView?.layoutSubtreeIfNeeded()
  let general = window.tabs.tabViewItems[0].view!
  precondition(general.bounds.contains(window.preview_codes.convert(window.preview_codes.bounds, to: general)))
  window.record_shortcut(window.shortcut)
  for flags: NSEvent.ModifierFlags in [[], [.control, .shift]] {
    window.record(key_event("k", kVK_ANSI_K, flags))
    print(
      window.message.stringValue, window.shortcut.title, controller.config.hotkey.label,
      controller.config.hotkey.modifiers)
  }
  window.excludes.string = " ~/Movies/ \n\n*.photoslibrary"
  window.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification))
  print(exclude_patterns(controller.config.index_excludes).suffix(2).joined(separator: "|"))
  window.add(folders: [URL(fileURLWithPath: NSHomeDirectory() + "/Pictures"), URL(fileURLWithPath: "/data")])
  print(controller.config.index_excludes.joined(separator: "|"))
  print("reindex queued:", indexer.rescan)
  print(window.index_label.stringValue, window.rescan_button.isEnabled)
  (indexer.scan, indexer.rescan) = (nil, false)
  window.show_index()
  print(window.index_label.stringValue, window.rescan_button.isEnabled)
  indexer.scan = (Process(), [])
  window.rescan_button.performClick(nil)
  print("rescan queued:", indexer.rescan)
  controller.watch_config()
  window.tabs.selectTabViewItem(at: 1)
  window.window.contentView?.layoutSubtreeIfNeeded()
  let pane = window.targets
  let url = URL(fileURLWithPath: controller.config_path)
  controller.perform_auth(title: "Test", hide_panel: true) {
    precondition(controller.auth_active && controller.field.stringValue.isEmpty)
    return nil
  }
  precondition(controller.auth_active)
  wait_for_change { !controller.auth_active }
  pane.name.stringValue = "office"
  pane.domain.stringValue = "example.org"
  pane.issuer.stringValue = "Office"
  pane.login.stringValue = "Office"
  pane.account.stringValue = "home.example"
  pane.hosts.stringValue = "gpu, cpu"
  pane.change_method()
  controller.show_results([], in: index, query: "ssh gpu", match_count: 0)
  pane.save_target()
  precondition(controller.results_index == nil)
  var disk = try! SeekConfig.read(url.path)
  precondition(
    disk.ssh.first?.aliases == ["gpu", "cpu"] && disk.ssh[0].account == "home.example" && disk.index_excludes.count == 4
  )
  precondition(pane.view.bounds.contains(pane.save.convert(pane.save.bounds, to: pane.view)))
  controller.folder_scan = FolderScan(root: "/old")
  for (query, title) in [
    ("ssh", "Check SSH access"), ("ssh gpu", "Connect to gpu"), ("ssh office", "Ensure SSH access to office"),
    ("ssh verify office", "Verify office with 1Password"),
    ("otp fill 3 login.example.org", "Fill token 3 on login.example.org"),
  ] {
    controller.field.stringValue = query
    controller.run_search()
    wait_for_change { controller.results_query == query }
    precondition(controller.answer_selected && controller.answer?.title == title)
    precondition(controller.answer?.auth?.shell_host == (query == "ssh gpu" ? "gpu" : nil))
    controller.remember_query(query)
  }
  controller.show_results([Hit(idx: 0, score: 0, length: 8)], in: index, query: "ssh", match_count: 1)
  precondition(controller.answer?.auth == .status(json: false) && controller.n_rows == 2)  // files stay listed
  for query in ["ssh missing", "otp bind 2 example.org", "otp import file", "otp fill 3"] {
    precondition(AuthCommand.panel(query, profiles: disk.ssh) == nil)
    controller.remember_query(query)
  }
  precondition(controller.query_history.isEmpty && controller.folder_scan == nil)
  controller.folder_scan = FolderScan(root: "/old")
  let original_targets = disk.ssh
  let original_hotkey = disk.hotkey
  let occupied = Hotkey(code: UInt32(kVK_ANSI_J), modifiers: UInt32(controlKey | optionKey | shiftKey), label: "⌃⌥⇧J")
  let other = Controller()
  precondition(other.register_hotkey(occupied))
  disk.hotkey = occupied
  disk.editor = "test.Editor"
  disk.index_excludes = ["~/Offline"]
  disk.ssh.removeAll()
  try! disk.save(to: url.path, replacing: controller.config)
  wait_for_change { controller.config == disk && pane.name.stringValue.isEmpty }
  precondition(controller.folder_scan == nil && controller.hotkey_error != nil)
  pane.remove_confirmed(0, from: original_targets)
  precondition(pane.note.stringValue.contains("Confirm the removal again"))
  try! controller.save_config { $0.hotkey = original_hotkey }
  disk.hotkey = original_hotkey
  precondition(controller.config == disk && controller.hotkey_error == nil)
  other.unregister_hotkey(.toggle)
  precondition(window.excludes.string == "~/Offline" && window.editor.title.contains("test.Editor"))
  pane.name.stringValue = "draft"
  pane.change_method()
  try! Data("{".utf8).write(to: url)
  wait_for_change { controller.config_error != nil }
  precondition(controller.config == disk && pane.name.stringValue == "draft" && !pane.save.isEnabled)
  disk.ssh = [
    SSHProfile(
      name: "external", login: "External", issuer: "Test", domain: "example.org",
      access: .certificate(identity: "test-key", endpoint: "https://ca.example.org/issue"))
  ]
  try! disk.encoded().write(to: url)
  wait_for_change { controller.config_error == nil && controller.config == disk }
  precondition(AuthCommand.panel("ssh renew external", profiles: disk.ssh) == .renew(disk.ssh[0]))
  precondition(pane.name.stringValue == "draft" && !pane.save.isEnabled)
  pane.save_target()
  let preserved = try! SeekConfig.read(url.path)
  precondition(preserved == disk)
  let external = disk.ssh
  disk.ssh = []
  try! disk.encoded().write(to: url)
  wait_for_change { pane.save.isEnabled }
  precondition(pane.name.stringValue == "draft")
  disk.ssh = external
  try! disk.encoded().write(to: url)
  wait_for_change { !pane.save.isEnabled }
  pane.reload()
  precondition(pane.name.stringValue == "external" && pane.method.indexOfSelectedItem == 1)
  // Saving a target deletes its stored login, but only if something changed.
  let vault = AuthVault.local, target = external[0]
  try! FileManager.default.createDirectory(atPath: vault.directory, withIntermediateDirectories: true)
  try! save_private(Data("sealed".utf8), to: vault.login_path(target))
  pane.save_target()
  precondition(vault.has_login(target))
  pane.login.stringValue = "Other"
  pane.save_target()
  precondition(!vault.has_login(target))
  controller.config_watch = nil
  try! FileManager.default.removeItem(at: folder)
  exit(0)
}

extension Controller {
  fileprivate func press(_ name: String) -> Bool { control(field, textView: NSTextView(), doCommandBy: Selector(name)) }
}

private func wait_for_change(line: UInt = #line, _ condition: () -> Bool) {
  let deadline = Date().addingTimeInterval(3)
  while !condition() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
  precondition(condition(), line: line)
}

// Keys reach their actions, and undo restores recents and search history.
private func check_editing(_ controller: Controller) {
  let names = ["one.txt", "two.txt", "six.txt"], undo = controller.panel.undoManager!
  let paths = names.map { NSHomeDirectory() + "/" + $0 }
  for path in paths { precondition(FileManager.default.createFile(atPath: path, contents: nil)) }
  let lines = Array((paths.joined(separator: "\n") + "\n").utf8), original = controller.indexer.index!
  var index = PathIndex(bytes: lines)
  controller.indexer.use(index)
  func shows(_ expected: String...) -> Bool {
    (0..<controller.n_rows).compactMap(controller.results_path).map { ($0 as NSString).lastPathComponent } == expected
  }
  for path in [paths[1], paths[0]] { controller.record_open(path) }
  controller.set_query("")
  wait_for_change { shows("one.txt", "two.txt") }
  precondition(controller.status.stringValue.contains("recently opened"))
  controller.toggle_help()
  precondition(controller.press("moveDown:") && controller.help.isHidden && controller.selected_path == paths[0])
  precondition(!controller.press("moveLeft:"))
  precondition(
    controller.press("moveDown:") && controller.selected_path == paths[1] && controller.press("deleteWordBackward:"))
  precondition(shows("one.txt") && Array(controller.usage.keys) == [paths[0]])
  precondition(controller.status.stringValue.hasPrefix("Removed 1 item"))
  undo.undo()
  wait_for_change { shows("one.txt", "two.txt") && !controller.status.stringValue.contains("Removed") }

  for query in ["alpha", "beta", "alpha", " ", "otp list"] { controller.remember_query(query) }
  precondition(controller.query_history == ["alpha", "beta"])
  for expected in ["alpha", "beta", "beta"] {
    precondition(controller.press("moveUp:") && controller.field.stringValue == expected)
  }
  controller.clear_recents()
  precondition(controller.usage.isEmpty && controller.query_history.isEmpty)
  wait_for_change { (try? load_usage(default_usage_path))?.isEmpty == true }
  undo.undo()
  wait_for_change { (try? load_usage(default_usage_path))?.count == 2 }
  precondition(controller.query_history == ["alpha", "beta"])
  controller.usage_error = "unreadable"  // then nothing may overwrite the store or drop the history
  controller.clear_recents()
  controller.forget(paths)
  precondition(controller.usage.count == 2 && controller.query_history.count == 2)
  controller.usage_error = nil

  check_find(controller, paths)
  check_rename(controller, paths)
  index = PathIndex(bytes: lines)  // the patches changed the old one
  controller.indexer.use(index)
  controller.set_query(".txt -six")
  wait_for_change { controller.results_query == ".txt -six" && controller.n_rows == 2 }
  // nothing picked yet, so it only edits the query
  precondition(controller.press("deleteToBeginningOfLine:") && !controller.status.stringValue.contains("Trash"))
  for (key, n_selected) in [("moveDown", 2), ("moveUp", 1), ("moveDown", 2)] {
    precondition(controller.press(key + "AndModifySelection:") && controller.selected_paths.count == n_selected)
  }
  check_trash(controller, controller.selected_paths)

  controller.show_content_results(.success(index), query: "?six")
  precondition(shows("one.txt", "two.txt", "six.txt"))
  controller.table.selectRowIndexes([2], byExtendingSelection: false)
  let width = controller.panel.frame.width
  controller.status.stringValue = String(repeating: "long ", count: 99)
  controller.panel.layoutIfNeeded()
  for shown in [true, false] {
    controller.toggle_preview()
    precondition(controller.panel.frame.width == width + (shown ? preview_width + 6 : 0))
    precondition((controller.preview.previewItem as? NSURL)?.path == (shown ? paths[2] : nil))
  }
  controller.show_content_results(.failure(SeekError(description: "mdfind failed")), query: "?six")
  precondition(controller.n_rows == 0 && controller.status.stringValue.contains("mdfind failed"))
  controller.stop_content_search()
  controller.clear_recents()
  controller.indexer.use(original)
  controller.set_query("")
  wait_for_change { controller.results_index === original }
  let generation = controller.generation.current()
  precondition(controller.press("cancelOperation:") && controller.generation.current() != generation)  // hidden
}

// `seek find` in a process of its own, as agents run it.
private func check_find(_ controller: Controller, _ paths: [String]) {
  let link = URL(fileURLWithPath: NSHomeDirectory() + "/seek")  // as install.sh links it
  try! FileManager.default.createSymbolicLink(at: link, withDestinationURL: Bundle.main.executableURL!)
  func find(_ arguments: String...) -> [String] {
    let child = Process(), output = Pipe()
    child.executableURL = link
    child.arguments = ["find"] + arguments
    child.standardOutput = output
    try! child.run()
    wait_for_change { !child.isRunning }
    precondition(child.terminationStatus == 0)
    return String(decoding: output.fileHandleForReading.availableData, as: UTF8.self).split(separator: "\n").map(
      String.init)
  }
  controller.serve_find()
  let index = controller.indexer.index
  // opened last, so it ranks first, as in the panel
  precondition(find(".txt", "-six") == Array(paths[..<2]) && find("--limit", "1", ".txt") == [paths[0]])
  precondition(find("nothing-has-this-name").isEmpty)
  let json = try! JSONSerialization.jsonObject(with: Data(find("--json", "\"six.txt\"")[0].utf8)) as! [[String: Any]]
  precondition(json.count == 1 && json[0]["path"] as? String == paths[2] && json[0]["size"] as? Int == 0)
  precondition(json[0]["is_dir"] as? Bool == false && json[0]["modified"] is String && json[0]["line"] == nil)
  // the index leaves this folder out
  let folder = NSHomeDirectory() + "/node_modules"
  try! FileManager.default.createDirectory(atPath: folder + "/inner", withIntermediateDirectories: true)
  precondition(find("in:\(folder)") == [folder + "/inner/"] && controller.indexer.index === index)
  try! FileManager.default.removeItem(atPath: folder)
}

private func check_rename(_ controller: Controller, _ paths: [String]) {
  let files = FileManager.default, undo = controller.panel.undoManager!, renamed = NSHomeDirectory() + "/ONE.md"
  let indexer = controller.indexer
  func wait_for_index(_ indexed: String) {
    wait_for_change { indexer.pending.is_empty && !indexer.patching && indexer.patch_timer == nil }
    precondition(indexer.index!.find(indexed) != nil && indexer.index!.n_live == 3)
  }
  func rename(to name: String, _ key: String = "insertNewline:") {
    wait_for_index(paths[0])
    controller.set_query("one")
    wait_for_change { controller.results_query == "one" && controller.n_rows == 1 }
    controller.rename_selected()
    precondition(controller.status.stringValue.hasPrefix("New name for ") && !controller.press("moveLeft:"))
    controller.field.stringValue = name
    controller.run_search()  // as a change to the index does
    precondition(controller.field.stringValue == name && controller.press(key))
    precondition(controller.field.stringValue == "one" && controller.renaming == nil)
  }
  rename(to: "two.txt", "cancelOperation:")
  rename(to: "")
  rename(to: "one.txt")
  precondition(paths.allSatisfy(files.fileExists) && !controller.status.stringValue.contains("ename"))
  rename(to: "a/b")
  precondition(controller.status.stringValue.hasPrefix("A name cannot contain /"))
  try! Data("kept".utf8).write(to: URL(fileURLWithPath: paths[2]))
  rename(to: "six.txt")
  precondition(controller.status.stringValue.hasPrefix("Cannot rename one.txt"))
  precondition(files.contents(atPath: paths[2]) == Data("kept".utf8) && files.fileExists(atPath: paths[0]))
  let opened = controller.usage[paths[0]]!.count
  rename(to: "ONE.md")
  precondition(controller.status.stringValue.hasPrefix("Renamed one.txt to ONE.md"))
  precondition(on_disk(renamed) == .file && on_disk(paths[0]) == nil)
  precondition(controller.usage[renamed]?.count == opened && controller.usage[paths[0]] == nil)
  wait_for_index(renamed)
  undo.undo()
  precondition(on_disk(paths[0]) == .file && controller.usage[paths[0]]?.count == opened)
  rename(to: "ONE.txt")  // only the case changes
  precondition(on_disk(NSHomeDirectory() + "/ONE.txt") == .file)
  undo.undo()
  precondition(on_disk(paths[0]) == .file)
  wait_for_index(paths[0])

  var picked: URL?
  func app_menu(_ files: [URL]) -> NSMenu { controller.app_menu(files) { picked = $0 } }
  let text = URL(fileURLWithPath: paths[0]), menu = app_menu([text])
  menu.performActionForItem(at: 0)
  precondition(picked == NSWorkspace.shared.urlForApplication(toOpen: text))
  let both = app_menu([text, URL(fileURLWithPath: NSHomeDirectory())])
  precondition(both.items.count < menu.items.count && app_menu([]).items.isEmpty)
}

// `paths` are the two rows. They go to a stand-in, never the real Trash.
private func check_trash(_ controller: Controller, _ paths: [String]) {
  let files = FileManager.default, trash = NSHomeDirectory() + "/trash"
  let trashed = paths.map { trash + "/" + ($0 as NSString).lastPathComponent }
  let there = { (paths + trashed).map(files.fileExists) }, undo = controller.panel.undoManager!
  func trash_both(rows: Int, there left: [Bool], _ shown: String...) {
    wait_for_change { controller.n_rows == 2 }
    controller.table.selectRowIndexes([0, 1], byExtendingSelection: false)
    precondition(controller.press("deleteToBeginningOfLine:"))
    precondition(
      controller.n_rows == rows && there() == left && shown.allSatisfy(controller.status.stringValue.contains))
  }
  try! files.createDirectory(atPath: trash, withIntermediateDirectories: false)
  controller.trash = { url in
    let target = URL(fileURLWithPath: trash + "/" + url.lastPathComponent)
    try files.moveItem(at: url, to: target)
    return target
  }
  trash_both(rows: 0, there: [false, false, true, true], "Moved 2 items to Trash", "0 matches")
  controller.run_search()  // as any change to the index does
  wait_for_change { controller.n_rows == 2 && controller.status.stringValue.hasPrefix("Moved 2 items to Trash") }
  try! Data("newer".utf8).write(to: URL(fileURLWithPath: paths[0]))  // undo must not replace it
  undo.undo()
  controller.run_search()
  wait_for_change { controller.n_rows == 2 && controller.status.stringValue.contains("Cannot restore one.txt") }
  precondition(files.contents(atPath: paths[0]) == Data("newer".utf8) && there() == [true, true, true, false])

  unlink(trashed[0])
  unlink(paths[1])
  trash_both(rows: 1, there: [false, false, true, false], "Moved one.txt to Trash", "Cannot trash two.txt")
  precondition(controller.selected_path == paths[1])
  undo.undo()
  wait_for_change { controller.n_rows == 2 }  // the search ranks by the files' dates
  rename(paths[0], paths[1])
  trash_both(rows: 2, there: [false, true, false, false], "Cannot trash one.txt")  // stops at the first failure
}

private func key_event(_ keys: String, _ code: Int, _ flags: NSEvent.ModifierFlags) -> NSEvent {
  NSEvent.keyEvent(
    with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
    characters: keys, charactersIgnoringModifiers: keys, isARepeat: false, keyCode: UInt16(code))!
}

// What AppKit hands to a drag's source and destination.
private final class FakeSession: NSDraggingSession {
  let board: NSPasteboard
  init(_ board: NSPasteboard) { self.board = board }
  override var draggingPasteboard: NSPasteboard { board }
}

private final class FakeDrag: NSObject, NSDraggingInfo {
  var draggingSourceOperationMask: NSDragOperation
  let draggingPasteboard: NSPasteboard
  init(_ mask: NSDragOperation, _ board: NSPasteboard) {
    (draggingSourceOperationMask, draggingPasteboard) = (mask, board)
  }
  let draggingDestinationWindow: NSWindow? = nil
  let draggingLocation = NSPoint.zero, draggedImageLocation = NSPoint.zero
  let draggedImage: NSImage? = nil, draggingSource: Any? = nil
  let draggingSequenceNumber = 0, springLoadingHighlight = NSSpringLoadingHighlight.none
  var draggingFormation = NSDraggingFormation.default, animatesToDestination = false, numberOfValidItemsForDrop = 0
  func slideDraggedImage(to screenPoint: NSPoint) {}
  func resetSpringLoading() {}
  func enumerateDraggingItems(
    options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass],
    searchOptions: [NSPasteboard.ReadingOptionKey: Any],
    using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
  ) {}
}

// On pasteboards of its own, as the real one belongs to whatever the user drags.
private func check_drawer(_ controller: Controller) {
  let drawer = controller.drawer, board = NSPasteboard.withUniqueName(), dropped = NSPasteboard.withUniqueName()
  let folder = NSHomeDirectory() + "/drawer"
  let files = ["one.txt", "two.txt", "three.txt"].map { "\(folder)/\($0)" }
  try! FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
  for file in files { precondition(FileManager.default.createFile(atPath: file, contents: nil)) }
  func put(_ urls: [URL], on target: NSPasteboard) {
    target.clearContents()
    precondition(target.writeObjects(urls.map { $0 as NSURL }))
  }
  func drop(_ paths: [String]) -> Bool {
    put(paths.map(URL.init(fileURLWithPath:)), on: dropped)
    return drawer.performDragOperation(FakeDrag(.copy, dropped))
  }
  (drawer.panel.alphaValue, drawer.preview.alphaValue) = (0, 0)
  drawer.drag_board = board

  // only a drag that begins after the mouse went down and carries files opens it
  put([URL(fileURLWithPath: files[0])], on: board)
  drawer.mouse_event(.leftMouseDown)
  drawer.mouse_event(.leftMouseDragged)
  precondition(!drawer.panel.isVisible)
  put([URL(string: "https://example.org")!], on: board)
  drawer.mouse_event(.leftMouseDragged)
  precondition(!drawer.panel.isVisible)
  drawer.mouse_event(.leftMouseDown)
  board.clearContents()  // apps clear it first, and an event can come before the files
  drawer.mouse_event(.leftMouseDragged)
  precondition(!drawer.panel.isVisible && board.writeObjects([URL(fileURLWithPath: files[0]) as NSURL]))
  drawer.mouse_event(.leftMouseDragged)
  precondition(drawer.panel.isVisible && drawer.label.isHidden)
  wait_for_change { !drawer.panel.isVisible }  // nothing was dropped

  drawer.drag_began()
  precondition(drop([files[0]]) && drop([files[1], files[2]]) && drawer.paths == files)
  precondition(drawer.table.selectedRowIndexes == [1, 2] && drawer.label.stringValue == "3 items")
  precondition(drop([files[0]]) && drawer.paths == [files[1], files[2], files[0]])  // no duplicates
  put([URL(string: "https://example.org")!], on: dropped)
  precondition(dropped.file_paths.isEmpty)
  let cell = drawer.table.view(atColumn: 0, row: 0, makeIfNecessary: true) as! ResultCell
  precondition(cell.title.stringValue == "two.txt" && cell.subtitle.stringValue == "~/drawer")
  RunLoop.main.run(until: Date(timeIntervalSinceNow: 1.2))
  precondition(drawer.panel.isVisible && drawer.table.selectedRowIndexes == [2])  // stays while it holds files
  // the drawer itself takes a drop, wherever it lands, and follows modifier keys that change what is offered
  precondition(drawer.registeredDraggedTypes == [.fileURL])
  let drag = FakeDrag([.copy, .move, .generic], dropped)
  precondition(drawer.draggingEntered(drag) == .copy)
  drag.draggingSourceOperationMask = .generic
  precondition(drawer.draggingUpdated(drag) == .generic && drawer.draggingEntered(FakeDrag(.move, dropped)) == [])
  // files leave it as from Finder; results are copied, and only linked within Seek, which its search field refuses
  let session = Unmanaged.passRetained(FakeSession(dropped)).takeUnretainedValue()  // AppKit logs an error if it goes
  func offered(_ table: NSTableView, _ context: NSDraggingContext) -> NSDragOperation {
    table.draggingSession(session, sourceOperationMaskFor: context)
  }
  precondition(offered(drawer.table, .outsideApplication).isSuperset(of: [.copy, .move]))
  precondition(offered(drawer.table, .withinApplication) == [])
  precondition(offered(controller.table, .outsideApplication) == .copy)
  precondition(drawer.draggingEntered(FakeDrag(offered(controller.table, .withinApplication), dropped)) == .link)
  var views = drawer.panel.contentView!.subviews
  while let view = views.popLast() {
    precondition(view.registeredDraggedTypes.isEmpty)
    views += view.subviews
  }
  NSAppearance(named: .darkAqua)!.performAsCurrentDrawingAppearance {
    let color = selection_color.usingColorSpace(.deviceRGB)!
    precondition(color.alphaComponent > 0.5 && color.brightnessComponent < 0.6)  // dark enough for light text
  }
  cell.remove.performClick(nil)
  precondition(drawer.paths == [files[2], files[0]] && drawer.table.selectedRowIndexes == [1])  // still one.txt
  unlink(files[2])
  drawer.drag_began()
  precondition(drawer.paths == [files[0]])
  put([URL(fileURLWithPath: files[0])], on: dropped)
  drawer.tableView(drawer.table, draggingSession: session, endedAt: .zero, operation: [])  // refused
  precondition(drawer.paths == [files[0]])
  drawer.tableView(drawer.table, draggingSession: session, endedAt: .zero, operation: .move)
  precondition(drawer.paths.isEmpty && !drawer.panel.isVisible)

  // a result dragged out of the panel hides it and opens the drawer
  controller.panel.orderFrontRegardless()
  controller.table.draggingSession(
    session, movedTo: NSPoint(x: controller.panel.frame.midX, y: controller.panel.frame.midY))
  precondition(controller.panel.isVisible && !drawer.panel.isVisible)
  controller.table.draggingSession(session, movedTo: NSPoint(x: controller.panel.frame.minX - 50, y: 0))
  precondition(!controller.panel.isVisible && drawer.panel.isVisible)
  drawer.clear()

  check_drawer_menu(drawer, controller.panel, folder, dropped)

  let settings = controller.settings_window
  settings.refresh()
  precondition(settings.drawer.indexOfSelectedItem == 0)
  func record(_ button: NSButton, _ keys: String, _ code: Int) {
    settings.record_shortcut(button)
    settings.record(key_event(keys, code, [.control, .option, .shift]))
  }
  precondition(settings.drawer_shortcut.title == "⌃⌥⌘D")
  let main_hotkey = controller.config.hotkey
  record(settings.drawer_shortcut, "u", kVK_ANSI_U)
  precondition(settings.drawer_shortcut.title == "⌃⌥⇧U" && controller.config.drawer_hotkey?.label == "⌃⌥⇧U")
  record(settings.shortcut, "u", kVK_ANSI_U)  // taken by the drawer
  precondition(controller.config.hotkey == main_hotkey && settings.shortcut.title == main_hotkey.label)
  settings.drawer.selectItem(at: 2)
  settings.choose_drawer()
  precondition(try! SeekConfig.read(controller.config_path).drawer == .off && settings.message.stringValue.isEmpty)
  put([URL(fileURLWithPath: files[0])], on: board)
  drawer.mouse_event(.leftMouseDragged)
  precondition(!drawer.panel.isVisible)
  precondition(settings.drawer_shortcut.isHidden)
  record(settings.shortcut, "u", kVK_ANSI_U)  // free now that the drawer is off
  precondition(controller.config.hotkey.label == "⌃⌥⇧U")
  let one = controller.config.hotkey, two = Hotkey(code: UInt32(kVK_ANSI_I), modifiers: one.modifiers, label: "⌃⌥⇧I")
  for (main, side) in [(one, two), (two, one)] {  // swapping them works too
    try! controller.save_config { ($0.hotkey, $0.drawer_hotkey, $0.drawer) = (main, side, nil) }
    precondition(controller.hotkey_error == nil)
  }
  try! controller.save_config { ($0.hotkey, $0.drawer_hotkey) = (main_hotkey, nil) }
  precondition(settings.drawer.indexOfSelectedItem == 0)

  let visible = NSRect(x: -1000, y: 30, width: 1000, height: 900)
  func frame(_ rows: Int, _ side: DrawerSide, _ x_pos: CGFloat, _ y_pos: CGFloat) -> NSRect {
    Drawer.frame(rows: rows, side: side, visible: visible, mouse: NSPoint(x: x_pos, y: y_pos))
  }
  func preview(_ side: DrawerSide, _ row_y: CGFloat) -> NSRect {
    let row = NSRect(x: side == .left ? -992 : -178, y: row_y, width: 170, height: 40)
    return Drawer.preview_frame(NSSize(width: 600, height: 300), side: side, visible: visible, row: row)
  }
  precondition(preview(.right, 480) == NSRect(x: -802, y: 342, width: 616, height: 316))
  precondition(preview(.left, 480) == NSRect(x: -814, y: 342, width: 616, height: 316))
  precondition(preview(.right, 40).minY == 30 && preview(.right, 880).maxY == 930)  // not past the screen's edge
  precondition(frame(0, .right, -900, 480) == NSRect(x: -178, y: 419, width: 170, height: 122))
  precondition(frame(20, .left, -100, 480) == NSRect(x: -992, y: 299, width: 170, height: 362))
  for y_pos: CGFloat in [300, 420, 480, 481, 540, 660] {
    let moved = frame(20, .right, -100, y_pos)
    precondition(!moved.contains(NSPoint(x: -100, y: y_pos)) && visible.contains(moved))
  }
  let short = NSRect(x: 0, y: 0, width: 1000, height: 700)
  let above = Drawer.frame(rows: 8, side: .right, visible: short, mouse: NSPoint(x: 900, y: 351))
  precondition(short.contains(above) && above.maxY < 351)
  for used in [board, dropped] { used.releaseGlobally() }
}

private func check_drawer_menu(_ drawer: Drawer, _ search: NSPanel, _ folder: String, _ clipboard: NSPasteboard) {
  let paths = ["a.txt", "b.txt", "c.txt"].map { "\(folder)/\($0)" }, urls = paths.map(URL.init(fileURLWithPath:))
  for path in paths { try! path.write(toFile: path, atomically: false, encoding: .utf8) }
  // as a right click on a row, or below the last one
  func menu(row: Int) -> [String: NSMenuItem] {
    let spot = NSPoint(x: 60, y: CGFloat(row < 0 ? drawer.paths.count : row) * Drawer.row_height + 20)
    let event = NSEvent.mouseEvent(
      with: .rightMouseDown, location: drawer.table.convert(spot, to: nil), modifierFlags: [], timestamp: 0,
      windowNumber: drawer.panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
    let menu = drawer.table.menu(for: event)!
    drawer.menuNeedsUpdate(menu)
    precondition(!menu.allowsContextMenuPlugIns)  // no Ask Siri
    return Dictionary(uniqueKeysWithValues: menu.items.map { ($0.title, $0) })
  }
  func pick(_ item: NSMenuItem?) { precondition(NSApp.sendAction(item!.action!, to: item!.target, from: item!)) }
  let restore = "Restore Last Removed Files", add = "Add Clipboard Contents to Drawer"
  let on_files: Set = ["Open With", "Quick Look", "Share…", "Copy", "Show in Finder"]

  precondition(drawer.menu == nil)  // only the table knows which row was clicked
  precondition(drawer.table.doubleAction != nil && drawer.table.target === drawer)
  drawer.clipboard = clipboard
  clipboard.clearContents()
  drawer.drag_began()
  drawer.add(paths)
  drawer.remove(["/gone"])  // which can't be restored
  precondition(Set(menu(row: 0).keys) == on_files && menu(row: -1).isEmpty)  // only what applies
  clipboard.writeObjects([urls[1] as NSURL])
  drawer.remove([paths[1]])
  precondition(Set(menu(row: 0).keys) == on_files.union(["", restore, add]))  // "" separates them
  drawer.toggle()
  precondition(!drawer.panel.isVisible && drawer.paths == [paths[0], paths[2]])  // hidden, but kept
  drawer.toggle()
  precondition(drawer.panel.isVisible)
  drawer.remove([paths[0], paths[2]])
  precondition(!drawer.panel.isVisible)
  drawer.toggle()
  RunLoop.main.run(until: Date(timeIntervalSinceNow: 1.2))
  precondition(drawer.panel.isVisible && drawer.panel.isKeyWindow)  // open though empty, and takes keys
  let items = menu(row: -1)
  precondition(Set(items.keys) == [restore, add])
  pick(items[restore])
  precondition(drawer.paths == [paths[0], paths[2]] && Set(menu(row: -1).keys) == [add])  // nothing left to restore
  pick(items[add])
  precondition(drawer.paths == [paths[0], paths[2], paths[1]])

  // Space previews the highlighted item and closes the preview again, Esc closes that, then the drawer
  func press(_ keys: String, _ code: Int) { drawer.panel.sendEvent(key_event(keys, code, [])) }
  var previewed: String? {
    drawer.preview.isVisible ? drawer.preview_view.previewItem?.previewItemURL?.lastPathComponent : nil
  }
  func wait_for(_ name: String) { wait_for_change { previewed == name } }
  drawer.add([folder])  // which has only an icon to show
  precondition(drawer.table.selectedRowIndexes == [3])
  press(" ", kVK_Space)
  wait_for((folder as NSString).lastPathComponent)
  precondition(drawer.preview_view.frame.size == NSSize(width: 200, height: 200))
  press("\u{F700}", kVK_UpArrow)
  wait_for("b.txt")
  precondition(drawer.table.selectedRowIndexes == [2] && drawer.preview_view.frame.height == 120)  // a single line
  press("x", kVK_ANSI_X)  // does nothing
  press(" ", kVK_Space)
  precondition(previewed == nil && drawer.panel.isVisible)
  press(" ", kVK_Space)
  wait_for("b.txt")
  press("\u{1B}", kVK_Escape)
  precondition(previewed == nil && drawer.panel.isVisible)
  press(" ", kVK_Space)
  press("\u{1B}", kVK_Escape)  // before the preview shows
  RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.5))
  precondition(previewed == nil && drawer.panel.isVisible)
  press(" ", kVK_Space)
  wait_for("b.txt")
  drawer.remove([paths[1]])
  precondition(previewed == nil)
  drawer.add([paths[1]])
  // the search panel takes the keys, and the drawer doesn't get them when that closes
  press(" ", kVK_Space)
  wait_for("b.txt")
  search.makeKeyAndOrderFront(nil)
  precondition(previewed == nil && !drawer.panel.isKeyWindow)
  search.orderOut(nil)
  RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.3))
  precondition(drawer.panel.isVisible && !drawer.panel.isKeyWindow)
  drawer.table.selectRowIndexes([0], byExtendingSelection: false)
  pick(menu(row: 1)["Quick Look"])  // of a row that isn't selected
  wait_for("c.txt")
  precondition(drawer.table.selectedRowIndexes == [1] && drawer.panel.isKeyWindow)
  drawer.drag_began()
  precondition(previewed == nil)
  let page = String(repeating: "line\n", count: 100)
  try! page.write(toFile: paths[0], atomically: false, encoding: .utf8)
  let image = CGContext(
    data: nil, width: 600, height: 600, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
    bitmapInfo: 0)!.makeImage()
  precondition(Drawer.preview_size(urls[0], image).height == 600)
  drawer.table.selectRowIndexes([], byExtendingSelection: false)
  press(" ", kVK_Space)
  precondition(previewed == nil)
  press("\u{1B}", kVK_Escape)
  precondition(!drawer.panel.isVisible && drawer.paths.count == 4)
  drawer.clear()
}

// A known index gives its dates, but for drives and those it lacks.
private func check_known_dates() {
  let text = Array("/a\n/Volumes/none/b\n/usr/bin/true\n".utf8)
  let known = PathIndex(bytes: text), built = PathIndex(bytes: text + Array("/usr/bin/env\n".utf8))
  for idx in 0..<2 { known.store.stats.base[idx].modified = 7 }
  built.fill_stats(from: known)
  precondition((0..<4).map { min(8, built.store.stats.base[$0].modified) } == [7, 0, 8, 8])
}

// Indexes as the app does, then changes `folder` and prints whether the index followed. Tests run it with a
// throwaway home and Settings that exclude most of the disk.
func run_live_check(_ folder: String, _ controller: Controller) -> Never {
  let indexer = controller.indexer
  func wait(_ step: String, until done: () -> Bool) {
    let deadline = Date(timeIntervalSinceNow: 20)
    while !done() && Date() < deadline { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02)) }
    print(step, done(), indexer.failure ?? "")
  }
  let has = { (name: String) in indexer.index?.find("\(folder)/\(name)") != nil }
  let old_stat = { indexer.index.flatMap { index in index.find("\(folder)/old").map { index.store.stats.base + $0 } } }
  let settled = { indexer.scan == nil && indexer.pending.is_empty && !indexer.patching }
  controller.config.index_excludes = flag_values(CommandLine.arguments, "--exclude")
  controller.build_panel()
  indexer.start()
  wait("indexed") { has("old") && settled() }
  RunLoop.main.run(until: Date(timeIntervalSinceNow: 2))  // events from before the launch
  FileManager.default.createFile(atPath: "\(folder)/new", contents: nil)
  wait("patched") { has("new") }
  let past = Date(timeIntervalSinceNow: -30 * 86400)
  try! FileManager.default.setAttributes([.modificationDate: past], ofItemAtPath: "\(folder)/old")
  wait("dated") { old_stat()?.pointee.modified == Int(past.timeIntervalSince1970) }
  // macOS can report a file twice: during the scan below, that would patch the index once more
  RunLoop.main.run(until: Date(timeIntervalSinceNow: 3))
  let patched = indexer.index
  old_stat()!.pointee.size = 7  // no event tells of it
  (indexer.dirty, indexer.full) = ([], false)  // reuse the scan even if macOS dropped events meanwhile
  indexer.reindex([])
  wait("kept by a reindex that reuses the old scan") { indexer.index !== patched && has("new") && settled() }
  print("dates taken over", old_stat()?.pointee.size == 7, "")
  indexer.reindex()
  wait("every change counts during a scan") { indexer.watch_queue.sync { indexer.filter.scanning } }
  indexer.reindex([])  // drops what the running scan reads, dates included
  wait("dates read again") { settled() && old_stat()?.pointee.size == 0 }
  indexer.reindex()
  unlink("\(folder)/old")
  wait("removed during a scan") { !has("old") && has("new") && settled() }
  let interval = indexer.full_scan_interval
  indexer.full_scan_interval = 2
  indexer.reindex()
  indexer.full_scan_interval = interval
  wait("scanned") { settled() }
  let scanned = indexer.last_full_scan
  wait("scanned again by itself") { indexer.last_full_scan != scanned && settled() }
  indexer.full = false
  let many = Set((0...live_patch_max).map { "/x/\($0)" })
  for rescans: Set<String> in [[], ["/y"]] {
    indexer.follow(LiveChanges(paths: many, rescans: rescans, touched: ["/t"]))
    let pending = indexer.pending
    print("overflow", indexer.full != rescans.isEmpty && pending.paths.isEmpty && pending.touched == ["/t"], "")
  }
  exit(0)
}
