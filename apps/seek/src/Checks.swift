import AppKit
import Carbon.HIToolbox

// Drives the panel and Settings without an index, usage or Contacts and prints what the tests compare, so
// that a crash in code the other CLI modes never reach fails them. The menu must not take Backspace, or
// Settings text could not delete a line, and panel actions must be off while the panel is hidden.
func run_ui_check(_ controller: Controller) -> Never {
  settings.removePersistentDomain(forName: settings_domain)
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
  controller.drill_in()
  print(controller.field.stringValue)
  for _ in 0..<4 {
    controller.drill_up()
    print(controller.field.stringValue)
  }
  controller.build_menu()
  for flags: NSEvent.ModifierFlags in [.command, [.command, .shift]] {
    if let delete = NSEvent.keyEvent(
      with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
      characters: "\u{8}", charactersIgnoringModifiers: "\u{8}", isARepeat: false, keyCode: UInt16(kVK_Delete))
    {
      print(
        "menu takes it:", NSApp.mainMenu?.performKeyEquivalent(with: delete) == true, "clears:", clears_recents(delete))
    }
  }
  print(
    "panel actions while hidden:",
    controller.validateMenuItem(NSMenuItem(title: "", action: #selector(Controller.open_in_editor), keyEquivalent: "")))
  let generation = controller.generation.current()
  controller.indexer.use(index)
  print("deferred hidden search:", controller.results_index == nil && controller.generation.current() == generation)
  let indexer = controller.indexer
  // as if a scan ran, so that new excludes only queue one: a real one would replace the user's index
  indexer.scan = (Process(), [])
  let window = controller.settings_window
  window.load()
  window.record_shortcut()
  for flags: NSEvent.ModifierFlags in [[], [.control, .shift]] {
    if let event = NSEvent.keyEvent(
      with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
      characters: "k", charactersIgnoringModifiers: "k", isARepeat: false, keyCode: UInt16(kVK_ANSI_K))
    {
      window.record(event)
    }
    print(window.message.stringValue, window.shortcut.title, stored_hotkey.label, stored_hotkey.modifiers)
  }
  window.excludes.string = " ~/Movies/ \n\n*.photoslibrary"
  window.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification))
  print(exclude_patterns(exclude_lines).suffix(2).joined(separator: "|"))
  window.add(folders: [URL(fileURLWithPath: NSHomeDirectory() + "/Pictures"), URL(fileURLWithPath: "/data")])
  print(exclude_lines.joined(separator: "|"))
  print("reindex queued:", indexer.rescan)
  print(window.index_label.stringValue, window.rescan_button.isEnabled)
  (indexer.scan, indexer.rescan) = (nil, false)
  window.show_index()
  print(window.index_label.stringValue, window.rescan_button.isEnabled)
  indexer.scan = (Process(), [])
  window.rescan_button.performClick(nil)
  print("rescan queued:", indexer.rescan)
  settings.removePersistentDomain(forName: settings_domain)
  exit(0)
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
  let settled = { indexer.scan == nil && indexer.pending.is_empty && !indexer.patching }
  settings.removePersistentDomain(forName: settings_domain)
  exclude_lines = flag_values(CommandLine.arguments, "--exclude")
  controller.build_panel()
  indexer.start()
  wait("indexed") { has("old") && settled() }
  RunLoop.main.run(until: Date(timeIntervalSinceNow: 2))  // events from before the launch
  FileManager.default.createFile(atPath: "\(folder)/new", contents: nil)
  wait("patched") { has("new") }
  // macOS can report a file twice: during the scan below, that would patch the index once more
  RunLoop.main.run(until: Date(timeIntervalSinceNow: 3))
  let patched = indexer.index
  indexer.dirty = []  // reuse the scan even if macOS dropped events meanwhile
  indexer.reindex([])
  wait("kept by a reindex that reuses the old scan") { indexer.index !== patched && has("new") && settled() }
  indexer.reindex()
  wait("every change counts during a scan") { indexer.watch_queue.sync { indexer.filter.scanning } }
  unlink("\(folder)/old")
  wait("removed during a scan") { !has("old") && has("new") && settled() }
  let interval = indexer.full_scan_interval
  indexer.full_scan_interval = 2
  indexer.reindex()
  indexer.full_scan_interval = interval
  wait("scanned") { settled() }
  let scanned = indexer.last_full_scan
  wait("scanned again by itself") { indexer.last_full_scan != scanned && settled() }
  settings.removePersistentDomain(forName: settings_domain)
  exit(0)
}
