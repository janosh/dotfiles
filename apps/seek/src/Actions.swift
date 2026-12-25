import AppKit

extension Controller {
  // === Keyboard ===

  func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
    if !help.isHidden {
      set_help(false)  // arrows, Enter and Esc first close help rather than act on hidden results
      return true
    }
    if renaming != nil {
      switch selector {
      case #selector(NSResponder.insertNewline): end_renaming(field.stringValue)
      case #selector(NSResponder.cancelOperation): end_renaming(nil)
      case #selector(NSResponder.insertTab), #selector(NSResponder.insertBacktab): break  // would leave the field
      default: return false  // edits the name
      }
      return true
    }
    let actions: [Selector: () -> Void] = [
      #selector(NSResponder.moveDown): { self.move_selection(1) },
      #selector(NSResponder.moveUp): { if !self.recall_query() { self.move_selection(-1) } },
      #selector(NSResponder.moveDownAndModifySelection): { self.extend_selection(1) },
      #selector(NSResponder.moveUpAndModifySelection): { self.extend_selection(-1) },
      // Cmd+Backspace, here rather than a menu key so it stays line delete in Settings
      #selector(NSResponder.deleteToBeginningOfLine): trash_selected,
      #selector(NSResponder.deleteWordBackward): forget_selected,
      #selector(NSResponder.insertTab): drill_in,
      #selector(NSResponder.insertBacktab): drill_up,
      #selector(NSResponder.insertNewline): open_selected,  // Cmd+Enter is the Reveal in Finder menu item
      #selector(NSResponder.cancelOperation): escape,
    ]
    actions[selector]?()
    return actions[selector] != nil
  }

  func move_selection(_ delta: Int) {
    if n_rows == 0 { return }
    // collapse show()'s select-all so Cmd+C then copies the result's path, not the query
    field.currentEditor()?.selectedRange = NSRange(location: field.stringValue.utf16.count, length: 0)
    navigated = true
    let row = max(0, min(n_rows - 1, cursor_row + delta))
    table.selectRowIndexes([row], byExtendingSelection: false)
    table.scrollRowToVisible(row)
  }

  func extend_selection(_ delta: Int) {
    if n_rows == 0 { return }
    navigated = true
    anchor_row = min(anchor_row, n_rows - 1)
    cursor_row = max(0, min(n_rows - 1, cursor_row + delta))
    let rows = IndexSet(integersIn: min(anchor_row, cursor_row)...max(anchor_row, cursor_row))
    table.selectRowIndexes(rows, byExtendingSelection: false)
    table.scrollRowToVisible(cursor_row)
  }

  // A click opens the result, as Enter does. Cmd- and Shift-clicks only change the selection (to
  // open, copy or trash several), and a drag out of the table sends no click.
  @objc func row_clicked() {
    if renaming != nil { return end_renaming(nil) }
    navigated = true
    let extending = NSApp.currentEvent?.modifierFlags.intersection([.command, .shift]).isEmpty == false
    if table.clickedRow >= 0 && !extending { open_selected() }
  }

  var query_history: [String] { history_store.stringArray(forKey: "query_history") ?? [] }

  func remember_query(_ query: String) {
    let query = query.trimmingCharacters(in: .whitespaces)
    guard let first = query.split(maxSplits: 1, whereSeparator: \.isWhitespace).first,
      first != "otp", first != "ssh"
    else { return }
    let history = [query] + query_history.filter { $0 != query }
    history_store.set(Array(history.prefix(30)), forKey: "query_history")
  }

  // Up in an empty field recalls the latest query; Up again at the top row, before typing, the one before.
  func recall_query() -> Bool {
    let history = query_history, pos = recall_pos.map { $0 + 1 } ?? 0
    guard table.selectedRow <= 0, field.stringValue.isEmpty || recall_pos != nil, pos < history.count else {
      return false
    }
    set_query(history[pos])
    recall_pos = pos
    return true
  }

  func drill_in() {
    guard let path = selected_path, let index = results_index, let pos = result_pos(cursor_row),
      index.is_dir(Int(results[pos].idx))
    else { return }
    set_query(drill_query(field.stringValue, into: path))
  }

  func drill_up() { if let query = parent_query(field.stringValue) { set_query(query) } }

  func set_query(_ query: String) {
    field.stringValue = query
    field.currentEditor()?.selectedRange = NSRange(location: query.utf16.count, length: 0)
    navigated = false
    recall_pos = nil
    run_search()
  }

  @objc func copy_answer() {
    guard let answer, answer.auth == nil else { return }
    copy_to_pasteboard([answer.copy as NSString], shown: answer.copy)
  }

  @objc func open_answer() {
    if let command = answer?.auth {
      guard results_query == field.stringValue else { return }
      return perform_auth(command)
    }
    guard let url = answer?.open else { return copy_answer() }
    hide()
    NSWorkspace.shared.open(url)
  }

  func copy_to_pasteboard(_ objects: [NSPasteboardWriting], shown: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.writeObjects(objects)
    status.stringValue = "Copied \(shown)"
  }

  // Records the selected paths as opened, hides Seek and returns them as URLs.
  func take_selected() -> [URL] {
    let urls = selected_urls
    if urls.isEmpty { return [] }
    remember_query(field.stringValue)
    selected_paths.forEach(record_open)
    hide()
    return urls
  }

  @objc func open_selected() {
    if answer_selected { return open_answer() }
    take_selected().forEach { NSWorkspace.shared.open($0) }
  }

  @objc func reveal_selected() { reveal(take_selected()) }

  // Opens the containing folder in Finder with the item selected. Seek is never the active app
  // (its panel doesn't activate it), and macOS won't let an inactive app bring Finder forward via
  // activateFileViewerSelecting alone. Opening the folder through LaunchServices does, like Enter.
  func reveal(_ urls: [URL]) {
    guard let first = urls.first else { return }
    NSWorkspace.shared.open(first.deletingLastPathComponent(), configuration: NSWorkspace.OpenConfiguration()) { _, _ in
      DispatchQueue.main.async { NSWorkspace.shared.activateFileViewerSelecting(urls) }
    }
  }

  // Cmd+C copies selected query text if there is any, else the selected results' paths, one per line.
  @objc func copy_selected() {
    if !panel_in_front { return _ = NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: nil) }  // Settings
    if let editor = field.currentEditor(), editor.selectedRange.length > 0 { return editor.copy(nil) }
    if answer_selected { return copy_answer() }
    let paths = selected_paths
    if paths.isEmpty { return }
    copy_to_pasteboard(
      [paths.joined(separator: "\n") as NSString], shown: paths.count == 1 ? paths[0] : "\(paths.count) paths")
  }

  // === Open with, copy as file, open nth ===

  func add_action_items(_ menu: NSMenu) {
    menu.addItem(withTitle: "Open in Editor", action: #selector(open_in_editor), keyEquivalent: "e")
    menu.addItem(withTitle: "Open With…", action: #selector(open_with), keyEquivalent: "o")
    menu.addItem(withTitle: "Rename", action: #selector(rename_selected), keyEquivalent: "r")
    menu.addItem(withTitle: "Copy File", action: #selector(copy_file), keyEquivalent: "C")
    for number in 1...9 {
      let item = menu.addItem(
        withTitle: "Open Result \(number)", action: #selector(open_nth), keyEquivalent: "\(number)")
      item.tag = number
    }
  }

  // In the editor from Settings (folders open as a project in Zed, a workspace in VS Code). Going
  // through LaunchServices brings it forward although Seek is not the active app.
  @objc func open_in_editor() {
    guard let editor = NSWorkspace.shared.urlForApplication(withBundleIdentifier: config.editor) else {
      status.stringValue = "\(config.editor) is not installed, pick an editor in Settings (⌘,)"
      return
    }
    open(take_selected(), with: editor)
  }

  func open(_ urls: [URL], with app: URL) {
    if urls.isEmpty { return }
    NSWorkspace.shared.open(urls, withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration()) {
      _, error in
      if let error { DispatchQueue.main.async { NSAlert(error: error).runModal() } }
    }
  }

  @objc func open_with() {
    let menu = app_menu(selected_urls) { self.open(self.take_selected(), with: $0) }
    if menu.items.isEmpty { return NSSound.beep() }
    menu.popUp(positioning: nil, at: NSPoint(x: 40, y: table.rect(ofRow: cursor_row).maxY), in: table)
  }

  // The apps that open all of `files`, the first file's default on top.
  func app_menu(_ files: [URL], pick: @escaping (URL) -> Void) -> NSMenu {
    let menu = NSMenu(), workspace = NSWorkspace.shared
    guard let first = files.first else { return menu }
    let apps = files.dropFirst().reduce(Set(workspace.urlsForApplications(toOpen: first))) {
      $0.intersection(workspace.urlsForApplications(toOpen: $1))
    }
    let name = { (app: URL) in app.deletingPathExtension().lastPathComponent }
    let preferred = workspace.urlForApplication(toOpen: first)
    let sorted = apps.sorted { name($0).localizedStandardCompare(name($1)) == .orderedAscending }
    for app in sorted.filter({ $0 == preferred }) + sorted.filter({ $0 != preferred }) {
      let item = ActionItem(name(app)) { pick(app) }
      menu.addItem(item)
      item.image = workspace.icon(forFile: app.path)
      item.image?.size = NSSize(width: 16, height: 16)
    }
    return menu
  }

  // === Rename ===

  // The search field takes the new name, so that Seek need not become the active app for a dialog.
  @objc func rename_selected() {
    let paths = selected_paths
    guard paths.count == 1 else { return NSSound.beep() }
    let from = URL(fileURLWithPath: paths[0]), name = from.lastPathComponent
    renaming = (from, field.stringValue)
    field.stringValue = name
    let stem = from.hasDirectoryPath ? name : (name as NSString).deletingPathExtension
    field.currentEditor()?.selectedRange = NSRange(location: 0, length: stem.utf16.count)
    update_status()
  }

  // Brings the query back. Returns what was being renamed.
  func stop_renaming() -> URL? {
    guard let (from, query) = renaming else { return nil }
    renaming = nil
    field.stringValue = query
    field.currentEditor()?.selectedRange = NSRange(location: query.utf16.count, length: 0)
    return from
  }

  func end_renaming(_ name: String?) {
    guard let from = stop_renaming() else { return }
    if let name, name.contains("/") {
      notice = "A name cannot contain /"
    } else if let name, !name.isEmpty, name != from.lastPathComponent {
      rename(from, to: from.deletingLastPathComponent().appendingPathComponent(name))
    }
    refresh()
  }

  func refresh() {
    run_search()
    update_status()
  }

  // Never replaces a file. Cmd+Z runs it the other way round.
  func rename(_ from: URL, to: URL) {
    do { try FileManager.default.moveItem(at: from, to: to) } catch {
      notice = "Cannot rename \(from.lastPathComponent): \(error.localizedDescription)"
      return
    }
    notice = "Renamed \(from.lastPathComponent) to \(to.lastPathComponent)"
    panel.undoManager?.registerUndo(withTarget: self) {
      $0.rename(to, to: from)
      $0.refresh()
    }
    var updated = usage
    updated[to.path] = updated.removeValue(forKey: from.path)  // it keeps its rank
    store_usage(updated)
    indexer.follow(LiveChanges(paths: [from.path], rescans: [to.path]))
    indexer.patch()  // now, not once macOS reports it
  }

  // Puts the file itself on the pasteboard, so it pastes as a file into Finder, Mail or Slack.
  @objc func copy_file() { copy_files(selected_urls) }
  func copy_files(_ files: [URL]) {
    if files.isEmpty { return }
    let shown = files.count == 1 ? "file \(files[0].lastPathComponent)" : "\(files.count) files"
    copy_to_pasteboard(files.map { $0 as NSURL }, shown: shown)
  }

  // Trashes once the user picked the selection, else deletes the query up to the cursor, as in any text
  // field. The undo stack is shared with the field's typing.
  @objc func trash_selected() {
    if !navigated { return field.currentEditor()?.deleteToBeginningOfLine(nil) ?? () }
    if selected_paths.isEmpty { return }
    var moved: [(pos: Int, from: URL, to: URL?)] = []
    var failure: String?
    for row in table.selectedRowIndexes {
      guard let path = results_path(row), let pos = result_pos(row) else { continue }
      let url = URL(fileURLWithPath: path)
      do { moved.append((pos, url, try trash(url))) } catch {
        failure = "Cannot trash \(url.lastPathComponent): \(error.localizedDescription)"
        break
      }
    }
    if !moved.isEmpty {
      let row = table.selectedRow, gone = Set(moved.map(\.pos))
      results = results.enumerated().filter { !gone.contains($0.offset) }.map(\.element)
      match_count -= moved.count
      table.deselectAll(nil)
      reload_rows()
      if n_rows > 0 { table.selectRowIndexes([min(row, n_rows - 1)], byExtendingSelection: false) }
      panel.undoManager?.registerUndo(withTarget: self) { controller in
        controller.notice = nil
        for case let (_, original, trashed?) in moved {
          do { try FileManager.default.moveItem(at: trashed, to: original) } catch {
            controller.notice = "Cannot restore \(original.lastPathComponent): \(error.localizedDescription)"
          }
        }
        controller.run_search()
      }
    }
    let shown = moved.count == 1 ? moved[0].from.lastPathComponent : "\(moved.count) items"
    notice = [moved.isEmpty ? nil : "Moved \(shown) to Trash  ·  ⌘Z puts it back", failure]
      .compactMap { $0 }.joined(separator: "  ·  ")
    update_status()
  }

  // A row less than half visible at the top doesn't count. Selecting it first routes through open_selected
  // like Enter.
  @objc func open_nth(_ sender: NSMenuItem) {
    let visible = table.visibleRect
    let first = table.row(at: NSPoint(x: visible.minX, y: visible.minY + table.rowHeight / 2))
    let row = first + sender.tag - 1
    if first < 0 || row >= n_rows { return }
    table.selectRowIndexes([row], byExtendingSelection: false)
    open_selected()
  }
}
