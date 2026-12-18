import AppKit
import Carbon.HIToolbox
import Contacts
import Quartz
import UniformTypeIdentifiers

extension Hotkey {
  enum Action: UInt32 { case toggle = 1, fill }

  func register(_ action: Action) -> EventHotKeyRef? {
    let identifier = EventHotKeyID(signature: 0x7365_656B, id: action.rawValue)  // "seek"
    var ref: EventHotKeyRef?
    guard RegisterEventHotKey(code, modifiers, identifier, GetApplicationEventTarget(), 0, &ref) == noErr else {
      return nil
    }
    return ref
  }
}

// === Draggable results table ===

// Rows drag out as files (copy into other apps). The panel floats above all windows and would
// cover drop targets, so it hides once a drag leaves it, as Spotlight does; the drag session
// outlives the hidden window.
final class ResultTable: NSTableView {
  override func draggingSession(
    _ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext
  ) -> NSDragOperation { context == .outsideApplication ? .copy : [] }

  // NSTableView doesn't implement this optional method, so there is no super to call.
  override func draggingSession(_ session: NSDraggingSession, movedTo screen_point: NSPoint) {
    guard let window, window.isVisible, !NSMouseInRect(screen_point, window.frame, false) else { return }
    (window.delegate as? Controller)?.hide()
  }
}

final class Controller: NSObject, NSApplicationDelegate, NSTextFieldDelegate, NSTableViewDataSource,
  NSTableViewDelegate, NSWindowDelegate, QLPreviewPanelDataSource, QLPreviewPanelDelegate
{
  var panel: Panel!
  let field = NSTextField()
  let table = ResultTable()
  let status = NSTextField(labelWithString: "")
  let preview: QLPreviewView = QLPreviewView(frame: .zero, style: .compact)
  var scroll_trailing: NSLayoutConstraint!
  let scroll = NSScrollView()
  let help = NSTextView.scrollableTextView()
  lazy var indexer = Indexer(controller: self)
  var index: PathIndex? { indexer.index }
  // What the table shows. results_index is the index `results` points into, swapped together with
  // them: `index` may already be a newer reload whose path indices mean different files.
  var results: [Hit] = []
  var results_index: PathIndex?
  var results_query = ""
  var match_count = 0
  let generation = Generation()
  let search_queue = DispatchQueue(label: "seek.search", qos: .userInteractive)
  var narrowing = NarrowingSearch()  // only touched on search_queue
  // The boosts are rebuilt on search_queue when the index or usage_stamp changes.
  var usage: [String: Usage] = [:]
  var usage_error: String?
  var usage_stamp = 0
  var boosts: Boosts?
  var boosts_key: (index: PathIndex, stamp: Int)?
  let icon_cache = NSCache<NSString, NSImage>()
  var item_counts: [String: String] = [:]  // folder path -> "12 items", cleared on every show
  var snippets: [String: String] = [:]  // content hit -> its matching line ("" while loading or none)
  var counting: Set<String> = []  // folders whose item count is loading
  var type_icons: [String: NSImage] = [:]
  private var registered: (key: Hotkey, ref: EventHotKeyRef)?
  var hotkey_error: String?
  var config = SeekConfig()
  var config_path = SeekConfig.path
  var config_watch: ConfigWatch?
  var config_error: String?
  lazy var settings_window = SettingsWindow(controller: self)
  var on_status: (() -> Void)?  // keeps the Settings window current while it is open
  var answer: Answer?
  var auth_active = false
  lazy var brave_overlay = BraveOverlay(self)
  var contacts: [FoldedContact] = []
  var contact_photo: (id: String, image: NSImage?)?  // the latest matched contact's, nil without one
  var settings_topics: [SettingsTopic] = []
  var content_process: Process?  // running mdfind of a "?" query, main thread only
  var folder_scan: FolderScan?  // main thread only
  var content_error: String?
  var anchor_row = 0  // Shift+arrow selection runs from anchor_row to cursor_row
  var cursor_row = 0
  // Whether the user picked the selection since the query last changed: Cmd+Backspace trashes only
  // then, never the row a search selected on its own.
  var navigated = false
  var recall_pos: Int?  // position in query_history of the query Up recalled, until the user types
  let snippet_queue = OperationQueue()

  func applicationDidFinishLaunching(_ notification: Notification) {
    // the hidden accessory app's main thread would idle at default priority (31), level with every
    // busy process; Cmd+Space and typing must preempt them as a foreground app's main thread (47) does
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0)
    build_panel()
    // Order the panel in once, invisibly, so the first Cmd+Space finds its views, layers and backing
    // store built: that brought the first open after launch from ~230 ms to ~70 (later ones ~20-60).
    panel.alphaValue = 0
    panel.orderFrontRegardless()
    panel.displayIfNeeded()
    CATransaction.flush()
    panel.orderOut(nil)
    panel.alphaValue = 1
    build_menu()
    install_hotkey_handler()
    watch_config()
    brave_overlay.start()
    if !register_hotkey(config.hotkey) { open_settings() }
    load_usage_store()
    refresh_contacts()
    DispatchQueue.global(qos: .utility).async {
      let topics = load_settings_topics()
      DispatchQueue.main.async { self.settings_topics = topics }
    }
    NotificationCenter.default.addObserver(
      forName: .CNContactStoreDidChange, object: nil, queue: .main
    ) { [unowned self] _ in refresh_contacts() }
    snippet_queue.maxConcurrentOperationCount = 2
    icon_cache.countLimit = 300  // ~10 KB each
    indexer.start()
  }

  func build_panel() {
    panel = Panel(
      contentRect: NSRect(x: 0, y: 0, width: 760, height: 460),
      styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    panel.isFloatingPanel = true
    panel.level = .modalPanel
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = true
    panel.delegate = self

    let background = NSVisualEffectView()
    background.material = .popover
    background.state = .active
    // A mask image, not a clipped layer: the material and the window shadow then follow the rounded
    // shape, where a layer corner radius left the square's corners lighter. The cap insets keep the
    // corners as the image stretches.
    let radius: CGFloat = 14
    let mask = NSImage(size: NSSize(width: 2 * radius + 1, height: 2 * radius + 1), flipped: false) { rect in
      NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
      return true
    }
    mask.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
    background.maskImage = mask
    panel.contentView = background

    let font = NSFont.systemFont(ofSize: 22)
    field.font = font
    // the default placeholder color is almost as dark as typed text on this material
    field.placeholderAttributedString = NSAttributedString(
      string: "Find files  ·  .pdf in:~/x mod:7d >10mb filter  ·  ?text searches contents",
      attributes: [.font: font, .foregroundColor: NSColor.tertiaryLabelColor])
    field.isBordered = false
    field.drawsBackground = false
    field.focusRingType = .none
    field.delegate = self
    field.cell?.usesSingleLineMode = true  // pasted newlines become spaces

    let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("path"))
    table.addTableColumn(column)
    table.headerView = nil
    table.rowHeight = 40
    table.style = .plain
    table.backgroundColor = .clear
    table.dataSource = self
    table.delegate = self
    table.refusesFirstResponder = true  // keep typing, arrows and Esc in the search field
    table.allowsMultipleSelection = true
    table.target = self
    table.action = #selector(row_clicked)
    scroll.documentView = table
    scroll.drawsBackground = false
    scroll.hasVerticalScroller = true

    status.font = status_font
    status.textColor = .tertiaryLabelColor

    preview.isHidden = true

    if let help_view = help.documentView as? NSTextView {
      help_view.isEditable = false
      help_view.isSelectable = false  // keep clicks from taking focus out of the search field
      help_view.drawsBackground = false
      help_view.textContainerInset = NSSize(width: 12, height: 10)
      help_view.textStorage?.setAttributedString(help_text())
    }
    help.drawsBackground = false
    help.isHidden = true

    let divider = NSBox()
    divider.boxType = .separator
    for view in [field, divider, scroll, help, preview, status] as [NSView] {
      view.translatesAutoresizingMaskIntoConstraints = false
      background.addSubview(view)
    }
    scroll_trailing = scroll.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -6)
    NSLayoutConstraint.activate([
      field.topAnchor.constraint(equalTo: background.topAnchor, constant: 16),
      field.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 18),
      field.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -18),
      divider.topAnchor.constraint(equalTo: field.bottomAnchor, constant: 12),
      divider.leadingAnchor.constraint(equalTo: background.leadingAnchor),
      divider.trailingAnchor.constraint(equalTo: background.trailingAnchor),
      scroll.topAnchor.constraint(equalTo: divider.bottomAnchor, constant: 4),
      scroll.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 6),
      scroll_trailing,
      scroll.bottomAnchor.constraint(equalTo: status.topAnchor, constant: -6),
      help.topAnchor.constraint(equalTo: scroll.topAnchor),
      help.bottomAnchor.constraint(equalTo: scroll.bottomAnchor),
      help.leadingAnchor.constraint(equalTo: scroll.leadingAnchor),
      help.trailingAnchor.constraint(equalTo: scroll.trailingAnchor),
      preview.topAnchor.constraint(equalTo: scroll.topAnchor),
      preview.bottomAnchor.constraint(equalTo: scroll.bottomAnchor),
      preview.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -6),
      preview.widthAnchor.constraint(equalToConstant: preview_width),
      status.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 18),
      status.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -18),
      status.bottomAnchor.constraint(equalTo: background.bottomAnchor, constant: -8),
    ])
  }

  // Accessory apps get no menu bar, but key equivalents still go through NSApp.mainMenu: without
  // these items Cmd+V/X/A/Z have no handler in the search field and just beep.
  func build_menu() {
    let edit = NSMenu(title: "Edit")
    let items: [(String, Selector, String)] = [
      ("Undo", Selector(("undo:")), "z"), ("Redo", Selector(("redo:")), "Z"), ("Cut", #selector(NSText.cut(_:)), "x"),
      ("Copy", #selector(copy_selected), "c"), ("Paste", #selector(NSText.paste(_:)), "v"),
      ("Select All", #selector(NSText.selectAll(_:)), "a"), ("Quick Look", #selector(toggle_quick_look), "y"),
      ("Preview Pane", #selector(toggle_preview), "p"), ("Help", #selector(toggle_help), "/"),
      ("Reveal in Finder", #selector(reveal_selected), "\r"), ("Settings…", #selector(open_settings), ","),
      ("Close Window", #selector(NSWindow.performClose(_:)), "w"),
    ]
    for (title, action, key) in items { edit.addItem(withTitle: title, action: action, keyEquivalent: key) }
    add_action_items(edit)
    let edit_item = NSMenuItem()
    edit_item.submenu = edit
    NSApp.mainMenu = NSMenu()
    NSApp.mainMenu?.addItem(edit_item)
  }

  func install_hotkey_handler() {
    var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
    InstallEventHandler(
      GetApplicationEventTarget(),
      { _, event, user_data in
        let controller = Unmanaged<Controller>.fromOpaque(user_data!).takeUnretainedValue()
        var hotkey = EventHotKeyID()
        guard
          GetEventParameter(
            event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
            nil, MemoryLayout<EventHotKeyID>.size, nil, &hotkey) == noErr,
          let action = Hotkey.Action(rawValue: hotkey.id)
        else { return OSStatus(eventNotHandledErr) }
        DispatchQueue.main.async {
          if action == .fill { controller.brave_overlay.choose() } else { controller.toggle() }
        }
        return noErr
      }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), nil)
  }

  // Keep the working shortcut if another app owns a newly edited one.
  @discardableResult
  func register_hotkey(_ hotkey: Hotkey) -> Bool {
    hotkey_error = nil
    if registered?.key.code == hotkey.code && registered?.key.modifiers == hotkey.modifiers { return true }
    guard let replacement = hotkey.register(.toggle) else {
      hotkey_error = "Another app uses \(hotkey.label). Record another shortcut."
      return false
    }
    unregister_hotkey()
    registered = (hotkey, replacement)
    return true
  }

  func unregister_hotkey() {
    if let registered { UnregisterEventHotKey(registered.ref) }
    registered = nil
  }

  // Menu items act only while the panel or Quick Look is in front, never on hidden results from Settings,
  // where Cmd+C still copies.
  var panel_in_front: Bool { panel.isKeyWindow || quick_look_visible }
  @objc func validateMenuItem(_ item: NSMenuItem) -> Bool { panel_in_front || item.action == #selector(copy_selected) }

  // Without a working hotkey, opening Seek.app again is the only way in.
  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
    open_settings()
    return false
  }

  @objc func open_settings() {
    hide()
    settings_window.load()
    settings_window.window.center()
    NSApp.activate(ignoringOtherApps: true)
    settings_window.window.makeKeyAndOrderFront(nil)
  }

  // === Showing and hiding ===

  func toggle() {
    if panel.isVisible { hide() } else { show() }
  }

  func show() {
    brave_overlay.hide()
    let mouse = NSEvent.mouseLocation
    let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
    guard let frame = screen?.visibleFrame else { return }  // no display connected
    index?.prefetch()
    panel.setFrameOrigin(
      NSPoint(x: frame.midX - panel.frame.width / 2, y: frame.minY + frame.height * 0.62 - panel.frame.height / 2))
    // The non-activating panel takes key without activating Seek: activating would switch away from
    // a full-screen app's Space to the desktop.
    panel.makeKeyAndOrderFront(nil)
    panel.makeFirstResponder(field)
    field.currentEditor()?.selectAll(nil)
    CATransaction.flush()  // on screen now with its last contents, before the refresh below
    item_counts = [:]
    reload_rows()  // refresh sizes, counts and dates
    update_preview()
    update_status()
    if field.stringValue.isEmpty || field.stringValue != results_query || results_index !== index { run_search() }
    navigated = false
  }

  @objc func toggle_help() { set_help(help.isHidden) }

  func set_help(_ shown: Bool) {
    help.isHidden = !shown
    scroll.isHidden = shown
  }

  func hide() {
    set_help(false)
    _ = generation.next()
    stop_content_search()
    quick_look_pending?.cancel()
    quick_look_pending = nil
    quick_look_wanted = false
    if quick_look_visible {
      quick_look_visible = false
      QLPreviewPanel.shared().orderOut(nil)
    }
    panel.orderOut(nil)
    preview.previewItem = nil  // stop playing media
    if let folder_scan {  // can hold as many paths as the index: keep it only to reopen soon
      DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [self] in
        if !panel.isVisible && self.folder_scan === folder_scan {
          stop_folder_scan()
        }
      }
    }
    // rows outlive reloads, and a hidden panel may never get the mouse-exited event
    table.enumerateAvailableRowViews { row_view, _ in (row_view as? ResultRow)?.hovered = false }
  }

  @objc func toggle_preview() {
    preview.isHidden.toggle()
    scroll_trailing.constant = preview.isHidden ? -6 : -(preview_width + 12)
    let delta = (preview.isHidden ? -1 : 1) * (preview_width + 6)
    var frame = panel.frame
    frame.origin.x -= delta / 2
    frame.size.width += delta
    panel.setFrame(frame, display: true)
    update_preview()
  }

  func update_preview() {
    preview.previewItem = preview.isHidden ? nil : selected_path.map { URL(fileURLWithPath: $0) as NSURL }
  }

  func tableViewSelectionDidChange(_ notification: Notification) {
    if table.selectedRowIndexes.count <= 1 {
      (anchor_row, cursor_row) = (max(0, table.selectedRow), max(0, table.selectedRow))
    }
    update_preview()
    if quick_look_visible { QLPreviewPanel.shared().reloadData() }
  }

  // Quick Look's own panel taking key is not the user leaving Seek.
  func windowDidResignKey(_ notification: Notification) { if !quick_look_visible { hide() } }

  // === System Quick Look panel (Cmd+Y, as in Finder) ===

  // Whether Quick Look is ordered in, tracked here rather than read from the panel's isVisible, which
  // lags its animations. Set before ordering the panel so windowDidResignKey already sees it, and
  // kept in sync by begin/endPreviewPanelControl.
  var quick_look_visible = false
  // What Cmd+Y and Esc asked for. Ordering Quick Look in or out while it still animates leaves key
  // focus in flux (Quick Look takes key late and Seek hides, or swallows an Esc), so changes during
  // the animation are applied once it settles: one pending apply, of the latest wish.
  var quick_look_wanted = false
  var quick_look_settles_at = Date.distantPast
  var quick_look_pending: DispatchWorkItem?

  @objc func toggle_quick_look() { set_quick_look(!quick_look_wanted) }

  // Esc closes Quick Look if it's open or opening, else Seek, whichever window has key.
  func escape() {
    if !help.isHidden { return set_help(false) }
    if quick_look_wanted { set_quick_look(false) } else { hide() }
  }

  func set_quick_look(_ wanted: Bool) {
    quick_look_wanted = wanted && selected_path != nil
    quick_look_pending?.cancel()
    quick_look_pending = nil
    let wait = quick_look_settles_at.timeIntervalSinceNow
    if wait > 0 {
      let work = DispatchWorkItem { [self] in set_quick_look(quick_look_wanted) }
      quick_look_pending = work
      DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: work)
      return
    }
    if quick_look_wanted == quick_look_visible { return }
    quick_look_settles_at = Date(timeIntervalSinceNow: quick_look_animation_seconds)
    quick_look_visible = quick_look_wanted
    if quick_look_wanted {
      // Seek's panel works without activating the app, Quick Look's doesn't: it opened but took no keys
      NSApp.activate(ignoringOtherApps: true)
      QLPreviewPanel.shared().makeKeyAndOrderFront(nil)
    } else {
      QLPreviewPanel.shared().orderOut(nil)
    }
  }

  func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { selected_paths.count }

  func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! {
    let paths = selected_paths
    return index < paths.count ? URL(fileURLWithPath: paths[index]) as NSURL : nil
  }

  func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
    guard event.type == .keyDown else { return false }
    if event.keyCode == 125 {  // down arrow
      move_selection(1)
    } else if event.keyCode == 126 {  // up arrow
      move_selection(-1)
    } else if event.keyCode == 53 {  // Esc, also while Quick Look still animates
      escape()
    } else {
      return false
    }
    return true
  }

  // === Index and status ===

  func index_changed() {
    if panel.isVisible { return run_search() }
    // Reranking the last query or checking recent paths would wake idle disks. Release the old
    // index and refresh on show instead.
    (results, answer) = ([], nil)
    results_index = nil
    match_count = 0
    table.noteNumberOfRowsChanged()
    search_queue.async {
      self.narrowing = NarrowingSearch()
      self.boosts_key = nil
      self.boosts = nil
    }
  }

  func update_status() {
    var parts: [String] = []
    if !showing_recents {
      parts.append(match_count == 1 ? "1 match" : "\(match_count.formatted()) matches")
    }
    if let folder_scan {
      let name = (folder_scan.root as NSString).lastPathComponent, count = folder_scan.paths.n_live.formatted()
      let outcome = folder_scan.outcome
      parts.append(outcome == nil ? "scanning \(name)… \(count) paths" : "\(count) paths in \(name)")
      parts += outcome?.notes ?? []
    } else if let index {
      parts.append("\(index.n_live.formatted()) paths")
    }
    if indexer.scan != nil { parts.append("re-indexing…") }
    if let failure = indexer.failure { parts.append(failure) }
    if let usage_error { parts.append(usage_error) }
    if let config_error { parts.append(config_error) }
    if let hotkey_error { parts.append(hotkey_error) }
    if showing_recents && !results.isEmpty {
      parts.append("recently opened")
    }
    if let content_error { parts.append(content_error) }
    parts.append("⌘/ help")
    status.stringValue = parts.joined(separator: "  ·  ")
    on_status?()
  }

  // === Searching ===

  func controlTextDidChange(_ notification: Notification) {
    set_help(false)
    navigated = false
    recall_pos = nil
    run_search()
  }

  func run_search() {
    stop_content_search()
    let query = field.stringValue
    let gen = generation.next()  // also drops results still in flight for the previous query
    let scanned = folder_scan_for(query)?.paths
    if let words = content_words(query) { return run_content_search(query, words: words, gen: gen) }
    guard let index = scanned ?? index else {  // still loading: no files yet, but the calculator works
      return show_results([], in: PathIndex(bytes: []), query: query, match_count: 0)
    }
    let usage = self.usage, usage_stamp = self.usage_stamp
    search_queue.async {
      self.update_boosts(index, usage: usage, stamp: usage_stamp)
      guard
        let result = self.narrowing.run(
          index, query: query, limit: max_results, boosts: self.boosts, generation: self.generation, gen: gen)
      else { return }
      let hits = pin_pasted_path(query, index, result.hits, limit: max_results)
      DispatchQueue.main.async {
        guard self.generation.current() == gen else { return }
        self.show_results(hits, in: index, query: query, match_count: result.matches.count)
      }
    }
  }

  // search_queue only.
  func update_boosts(_ index: PathIndex, usage: [String: Usage], stamp: Int) {
    if boosts_key?.index === index && boosts_key?.stamp == stamp { return }
    boosts = make_boosts(index, usage: usage, now: Date().timeIntervalSince1970)
    boosts_key = (index, stamp)
  }

  func show_results(_ hits: [Hit], in index: PathIndex, query: String, match_count: Int) {
    // a live reload re-runs the same query: keep the selected row selected, not the first one
    let kept_path = results_query == query ? selected_path : nil
    let kept_answer = results_query == query && answer_selected
    if query != results_query {
      snippets = [:]
      snippet_queue.cancelAllOperations()
    }
    results = hits
    results_index = index
    results_query = query
    self.match_count = match_count
    answer =
      AuthCommand.panel(query, profiles: config.ssh)?.answer
      ?? make_answer(query, contacts: contacts, settings_topics: settings_topics)
    reload_rows()
    let kept_row = kept_answer ? answer_row : (0..<n_rows).first { kept_path != nil && results_path($0) == kept_path }
    if n_rows > 0 {
      table.selectRowIndexes([kept_row ?? 0], byExtendingSelection: false)
      table.scrollRowToVisible(kept_row ?? 0)
    }
    update_status()
  }

  // === Keyboard and actions ===

  func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
    if !help.isHidden {
      set_help(false)  // arrows, Enter and Esc first close help rather than act on hidden results
      return true
    }
    if selector == #selector(NSResponder.moveDown(_:)) {
      move_selection(1)
    } else if selector == #selector(NSResponder.moveUp(_:)) {
      if !recall_query() { move_selection(-1) }
    } else if selector == #selector(NSResponder.moveDownAndModifySelection(_:)) {
      extend_selection(1)
    } else if selector == #selector(NSResponder.moveUpAndModifySelection(_:)) {
      extend_selection(-1)
    } else if selector == #selector(NSResponder.deleteToBeginningOfLine(_:)) {
      trash_selected()  // Cmd+Backspace, here rather than a menu key so it stays line delete in Settings
    } else if selector == #selector(NSResponder.deleteWordBackward(_:)) {
      forget_selected()
    } else if selector == #selector(NSResponder.insertTab(_:)) {
      drill_in()
    } else if selector == #selector(NSResponder.insertBacktab(_:)) {
      drill_up()
    } else if selector == #selector(NSResponder.insertNewline(_:)) {
      open_selected()  // Cmd+Enter is the Reveal in Finder menu item
    } else if selector == #selector(NSResponder.cancelOperation(_:)) {
      escape()
    } else {
      return false
    }
    return true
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

  // The best match is the top row, which a search selects: the answer if it outranks files, else the
  // first file with the answer right below it.
  var answer_row: Int? { answer.map { $0.outranks_files || results.isEmpty ? 0 : 1 } }
  var answer_selected: Bool { answer_row.map { table.selectedRowIndexes == [$0] } ?? false }
  var n_rows: Int { results.count + (answer == nil ? 0 : 1) }
  // The position in `results` of a table row, nil for the answer's.
  func result_pos(_ row: Int) -> Int? {
    let pos = answer_row.map { row > $0 ? row - 1 : row } ?? row
    return row != answer_row && results.indices.contains(pos) ? pos : nil
  }
  var showing_recents: Bool { results_query.trimmingCharacters(in: .whitespaces).isEmpty }

  // A click opens the result, as Enter does. Cmd- and Shift-clicks only change the selection (to
  // open, copy or trash several), and a drag out of the table sends no click.
  @objc func row_clicked() {
    navigated = true
    let extending = NSApp.currentEvent?.modifierFlags.intersection([.command, .shift]).isEmpty == false
    if table.clickedRow >= 0 && !extending { open_selected() }
  }

  var history_store = UserDefaults.standard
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

  func answer_cell(_ answer: Answer) -> ResultCell {
    let identifier = NSUserInterfaceItemIdentifier("answer")
    let cell = table.makeView(withIdentifier: identifier, owner: nil) as? ResultCell ?? ResultCell()
    cell.identifier = identifier
    cell.icon.contentTintColor = .secondaryLabelColor
    cell.icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 18, weight: .regular)
    cell.title.attributedStringValue = NSAttributedString(string: answer.title, attributes: title_style)
    cell.subtitle.attributedStringValue = arrow_subtitle(answer.subtitle)
    cell.icon.image =
      answer.contact_id.flatMap(contact_image)
      ?? NSImage(systemSymbolName: answer.symbol, accessibilityDescription: nil)
    return cell
  }

  // Loads thumbnails off the main thread, for matched contacts only: all of them hold ~50 MB. The
  // latest is kept, as typing on mostly matches the same contact.
  func contact_image(_ id: String) -> NSImage? {
    if contact_photo?.id == id { return contact_photo?.image }
    contact_photo = (id, nil)
    DispatchQueue.global(qos: .userInitiated).async {
      let image = load_contact_photo(id)
      DispatchQueue.main.async {
        guard self.contact_photo?.id == id else { return }
        self.contact_photo = (id, image)
        if self.answer?.contact_id == id, let row = self.answer_row {
          self.table.reloadData(forRowIndexes: [row], columnIndexes: [0])
        }
      }
    }
    return nil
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

  // Asks for access once, as macOS remembers the answer.
  func refresh_contacts() {
    CNContactStore().requestAccess(for: .contacts) { granted, _ in
      guard granted else { return }  // denied: no contact rows (System Settings > Privacy > Contacts)
      let outcome = Result { try load_contacts() }
      DispatchQueue.main.async {
        do {
          self.contacts = try outcome.get()
        } catch {
          self.status.stringValue = "cannot read contacts: \(error.localizedDescription)"
        }
      }
    }
  }

  func copy_to_pasteboard(_ objects: [NSPasteboardWriting], shown: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.writeObjects(objects)
    status.stringValue = "Copied \(shown)"
  }

  var selected_path: String? { table.selectedRowIndexes.isEmpty ? nil : results_path(cursor_row) }
  var selected_paths: [String] { table.selectedRowIndexes.compactMap(results_path) }
  func results_path(_ row: Int) -> String? {
    guard let index = results_index, let pos = result_pos(row) else { return nil }
    return index.path(Int(results[pos].idx))
  }

  // Records the selected paths as opened, hides Seek and returns them as URLs.
  func take_selected() -> [URL] {
    let paths = selected_paths
    if paths.isEmpty { return [] }
    remember_query(field.stringValue)
    paths.forEach(record_open)
    hide()
    return paths.map { URL(fileURLWithPath: $0) }
  }

  @objc func open_selected() {
    if answer_selected { return open_answer() }
    take_selected().forEach { NSWorkspace.shared.open($0) }
  }

  // Opens the containing folder in Finder with the item selected. Seek is never the active app
  // (its panel doesn't activate it), and macOS won't let an inactive app bring Finder forward via
  // activateFileViewerSelecting alone. Opening the folder through LaunchServices does, like Enter.
  @objc func reveal_selected() {
    let urls = take_selected()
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
    let urls = take_selected()
    if urls.isEmpty { return }
    NSWorkspace.shared.open(urls, withApplicationAt: editor, configuration: NSWorkspace.OpenConfiguration()) {
      _, error in
      if let error { DispatchQueue.main.async { NSAlert(error: error).runModal() } }
    }
  }

  // Puts the file itself on the pasteboard, so it pastes as a file into Finder, Mail or Slack.
  @objc func copy_file() {
    let paths = selected_paths
    if paths.isEmpty { return }
    let shown = paths.count == 1 ? "file \((paths[0] as NSString).lastPathComponent)" : "\(paths.count) files"
    copy_to_pasteboard(paths.map { URL(fileURLWithPath: $0) as NSURL }, shown: shown)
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
      var trashed: NSURL?
      do {
        try FileManager.default.trashItem(at: url, resultingItemURL: &trashed)
      } catch {
        failure = "Cannot trash \(url.lastPathComponent): \(error.localizedDescription)"
        break
      }
      moved.append((pos, url, trashed as URL?))
    }
    if !moved.isEmpty {
      let row = table.selectedRow, gone = Set(moved.map(\.pos))
      results = results.enumerated().filter { !gone.contains($0.offset) }.map(\.element)
      table.deselectAll(nil)
      reload_rows()
      if n_rows > 0 { table.selectRowIndexes([min(row, n_rows - 1)], byExtendingSelection: false) }
      panel.undoManager?.registerUndo(withTarget: self) { controller in
        for case let (_, original, trashed?) in moved {
          do {
            try FileManager.default.moveItem(at: trashed, to: original)
          } catch {
            controller.status.stringValue =
              "Cannot restore \(original.lastPathComponent): \(error.localizedDescription)"
          }
        }
        controller.run_search()
      }
    }
    let shown = moved.count == 1 ? moved[0].from.lastPathComponent : "\(moved.count) items"
    status.stringValue = [moved.isEmpty ? nil : "Moved \(shown) to Trash  ·  ⌘Z puts it back", failure]
      .compactMap { $0 }.joined(separator: "  ·  ")
  }

  // A row less than half visible at the top doesn't count. Selecting it first routes through open_selected
  // like Enter.
  @objc func open_nth(_ sender: NSMenuItem) {
    let visible = table.visibleRect
    let first = table.row(at: NSPoint(x: visible.minX, y: visible.minY + table.rowHeight / 2))
    if first < 0 { return }
    let row = first + sender.tag - 1
    if row >= n_rows { return }
    table.selectRowIndexes([row], byExtendingSelection: false)
    open_selected()
  }

  // === Dragging results out ===

  func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
    results_path(row).map { URL(fileURLWithPath: $0) as NSURL }
  }

  // === Table ===

  func numberOfRows(in tableView: NSTableView) -> Int { n_rows }

  // Refills the rows on screen in place. A full reloadData() never recycles row or cell views, so
  // each keystroke built every visible row anew (most of the ~70 ms of main thread it took);
  // reloading by index keeps them.
  func reload_rows() {
    table.noteNumberOfRowsChanged()
    table.reloadData(forRowIndexes: IndexSet(integersIn: 0..<n_rows), columnIndexes: [0])
  }

  func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { ResultRow() }

  func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
    if let answer, row == answer_row { return answer_cell(answer) }
    guard let index = results_index, let pos = result_pos(row) else { return nil }
    let identifier = NSUserInterfaceItemIdentifier("cell")
    let cell =
      tableView.makeView(withIdentifier: identifier, owner: nil) as? ResultCell
      ?? {
        let cell = ResultCell()
        cell.identifier = identifier
        cell.remove.target = self
        cell.remove.action = #selector(remove_clicked)
        return cell
      }()
    let idx = Int(results[pos].idx)
    let path_bytes = index.path_bytes(idx)
    let end = path_bytes.count, base = index.base(idx)
    let path = String(decoding: path_bytes, as: UTF8.self)
    let words = content_words(results_query)
    let offsets = words == nil ? match_offsets(index, idx: idx, query: parse_query(results_query).text) : []
    cell.path = path
    cell.toolTip = path
    cell.removable = showing_recents
    cell.show_remove(
      table.selectedRowIndexes.contains(row)
        || (table.rowView(atRow: row, makeIfNecessary: false) as? ResultRow)?.hovered == true)
    cell.title.attributedStringValue = highlighted(
      path_bytes, base, end, offsets: offsets, normal: title_style, highlight: title_match_style)
    let parent_end = max(1, base - 1)
    let parent_bytes = path_bytes[..<parent_end]
    let in_home =
      parent_bytes.starts(with: home_bytes)
      && (parent_bytes.count == home_bytes.count || path_bytes[home_bytes.count] == 47)
    cell.subtitle.attributedStringValue = highlighted(
      path_bytes, in_home ? home_bytes.count : 0, parent_end, offsets: offsets,
      prefix: in_home ? "~" : "", normal: subtitle_style, highlight: subtitle_match_style)
    if let words { set_snippet(cell, path: path, words: words) }
    set_detail(cell, path: path)
    set_icon(cell, path: path, is_dir: index.is_dir(idx))
    return cell
  }

  func set_snippet(_ cell: ResultCell, path: String, words: [Substring]) {
    if let snippet = snippets[path] {
      if !snippet.isEmpty {
        cell.subtitle.attributedStringValue = NSAttributedString(string: snippet, attributes: subtitle_style)
      }
      return
    }
    snippets[path] = ""
    let query = results_query
    snippet_queue.addOperation {
      let snippet = content_snippet(path, words: words) ?? ""
      DispatchQueue.main.async {
        guard self.results_query == query else { return }
        self.snippets[path] = snippet
        if cell.path == path { self.set_snippet(cell, path: path, words: words) }
      }
    }
  }

  // Folder item counts load in the background like icons: listing a huge folder can take 0.3 s.
  func set_detail(_ cell: ResultCell, path: String) {
    let (text, missing, countable) = row_detail(path, item_count: item_counts[path])
    cell.detail.stringValue = text
    cell.detail.textColor = missing ? .systemRed : .secondaryLabelColor
    if !countable || !counting.insert(path).inserted { return }
    DispatchQueue.global(qos: .userInitiated).async {
      let count = item_count(path)
      DispatchQueue.main.async {
        self.counting.remove(path)
        self.item_counts[path] = count
        if cell.path == path { self.set_detail(cell, path: path) }
      }
    }
  }

  // Shows a cached per-type icon at once and loads the file's own icon (app icons, custom folder
  // icons) in the background: NSWorkspace can take 10-70 ms per file, too slow for every keystroke.
  func set_icon(_ cell: ResultCell, path: String, is_dir: Bool) {
    if let cached = icon_cache.object(forKey: path as NSString) {
      cell.icon.image = cached
      return
    }
    let type_key = is_dir ? "/" : (path as NSString).pathExtension.lowercased()
    if let type_icon = type_icons[type_key] {
      cell.icon.image = type_icon
    } else {
      let type_icon =
        is_dir
        ? NSWorkspace.shared.icon(for: .folder)
        : NSWorkspace.shared.icon(for: UTType(filenameExtension: type_key) ?? .data)
      type_icons[type_key] = type_icon
      cell.icon.image = type_icon
    }
    DispatchQueue.global(qos: .userInitiated).async {
      let image = NSWorkspace.shared.icon(forFile: path)
      _ = image.cgImage(forProposedRect: nil, context: nil, hints: nil)  // decode off the main thread
      DispatchQueue.main.async {
        self.icon_cache.setObject(image, forKey: path as NSString)
        if cell.path == path { cell.icon.image = image }
      }
    }
  }
}

// === Usage tracking ===

extension Controller {
  func load_usage_store() {
    do {
      usage = try load_usage(default_usage_path)
    } catch {
      usage_error = "cannot read \(default_usage_path): \(error.localizedDescription)"
    }
  }

  func record_open(_ path: String) {
    var updated = usage
    record_usage(&updated, path: path, now: Date().timeIntervalSince1970)
    store_usage(updated)
    if index?.in_collapsed(path) == true { indexer.follow(LiveChanges(paths: [path])) }  // now shown
  }

  // Option+Backspace forgets the selected opened results (their recents entry and ranking boost) once
  // the user picked them or the field is empty, as on the recents list; else it deletes a word.
  func forget_selected() {
    let paths = selected_paths.filter { usage[$0] != nil }
    if paths.isEmpty || !(navigated || field.stringValue.isEmpty) {
      field.currentEditor()?.deleteWordBackward(nil)
      return
    }
    forget(paths)
  }

  @objc func remove_clicked(_ sender: NSButton) {
    if let cell = sender.superview as? ResultCell { forget([cell.path]) }
  }

  func forget(_ paths: [String]) {
    replace_usage(
      usage.filter { !paths.contains($0.key) },
      done: "Removed \(paths.count == 1 ? "1 item" : "\(paths.count) items") from recents")
  }

  // Cmd+Shift+Backspace forgets every opened path (the recents list and all ranking boosts) and the
  // searches Up recalls. One Cmd+Z restores both: the undo manager groups a key event's undos.
  func clear_recents() {
    if usage_error != nil { return update_status() }  // keep the history too while usage can't be saved
    let history = query_history
    history_store.removeObject(forKey: "query_history")
    recall_pos = nil
    panel.undoManager?.registerUndo(withTarget: self) { controller in
      controller.history_store.set(history, forKey: "query_history")
    }
    replace_usage([:], done: "Cleared recents and search history")
  }

  func replace_usage(_ updated: [String: Usage], done: String) {
    if usage_error != nil { return update_status() }
    let previous = usage
    store_usage(updated)
    panel.undoManager?.registerUndo(withTarget: self) { controller in
      controller.store_usage(previous)
      controller.run_search()
    }
    // the recents list drops the forgotten rows; ranked results keep them until the next keystroke
    if showing_recents, let index = results_index {
      results = results.filter { updated[index.path(Int($0.idx))] != nil }
      reload_rows()
      if !results.isEmpty { table.selectRowIndexes([0], byExtendingSelection: false) }
    }
    status.stringValue = "\(done)  ·  ⌘Z puts it back"
  }

  func store_usage(_ updated: [String: Usage]) {
    if usage_error != nil { return }  // never overwrite a store that failed to load
    usage = updated
    usage_stamp += 1
    let snapshot = usage, stamp = usage_stamp, index = index
    search_queue.async {
      if let index { self.update_boosts(index, usage: snapshot, stamp: stamp) }  // before the next show
      do {
        try save_usage(snapshot, to: default_usage_path)
      } catch {
        DispatchQueue.main.async {
          self.usage_error = "cannot write \(default_usage_path): \(error.localizedDescription)"
          self.update_status()
        }
      }
    }
  }

  // === Content search UI ===

  // mdfind runs off the main thread. A newer query terminates it (run_search) and bumps the
  // generation, so stale results are dropped.
  func run_content_search(_ query: String, words: [Substring], gen: Int) {
    let nothing = PathIndex(bytes: [])
    if words.isEmpty { return show_content_results(nothing, query: query) }
    let process: Process
    do {
      process = try launch_content_search(words)
    } catch {
      content_error = "cannot run mdfind: \(error.localizedDescription)"
      return show_content_results(nothing, query: query)
    }
    content_process = process
    DispatchQueue.global(qos: .userInitiated).async {
      let outcome = Result { try collect_content_paths(process, limit: max_results) }
      DispatchQueue.main.async {
        guard self.generation.current() == gen else { return }
        self.content_process = nil
        do {
          self.show_content_results(try outcome.get(), query: query)
        } catch {
          self.content_error = "\(error)"
          self.show_content_results(nothing, query: query)
        }
      }
    }
  }

  // Content hits are rows 0..<n of their own small PathIndex, so selected_path and the cells work
  // unchanged.
  func show_content_results(_ found: PathIndex, query: String) {
    let hits = (0..<found.count).map { Hit(idx: Int32($0), score: 0, length: 0) }
    show_results(hits, in: found, query: query, match_count: found.count)
  }

  func stop_content_search() {
    content_process?.terminate()
    content_process = nil
    content_error = nil
  }

  // === Folder scan UI ===

  // Keeps, starts or drops the scan for the query's deepest in: folder (see FolderScan.serves).
  func folder_scan_for(_ query: String) -> FolderScan? {
    let folder = content_words(query) == nil ? deepest_in_folder(query) : nil
    let filter = WatchFilter(config.index_excludes, drives: indexer.drives, index: index)
    let wanted = folder.map { needs_scan($0, filter) } ?? false
    if let scan = folder_scan, let folder, scan.serves(folder, wanted: wanted) { return scan }
    stop_folder_scan()
    guard wanted, let folder else { return nil }
    let scan = FolderScan(root: folder)
    folder_scan = scan
    // typing on into a subfolder drops this scan, so start it only after a pause
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [self] in
      guard folder_scan === scan else { return }
      do {
        let process = try launch_folder_scan(folder, exclude_lines: config.index_excludes)
        scan.process = process
        DispatchQueue.global(qos: .userInitiated).async {
          let (paths, outcome) = collect_folder_scan(process) { partial in
            DispatchQueue.main.async { self.scan_progressed(scan, paths: partial, outcome: nil) }
          }
          DispatchQueue.main.async { self.scan_progressed(scan, paths: paths, outcome: outcome) }
        }
      } catch {
        let outcome = ScanOutcome(truncated: false, unreadable: 0, error: "cannot scan: \(error)")
        scan_progressed(scan, paths: scan.paths, outcome: outcome)
      }
    }
    return scan
  }

  func stop_folder_scan() {
    folder_scan?.process?.terminate()
    folder_scan = nil
  }

  // A hidden panel picks up the new paths on show(), whose results then come from an older index.
  func scan_progressed(_ scan: FolderScan, paths: PathIndex, outcome: ScanOutcome?) {
    guard folder_scan === scan else { return }
    scan.paths = paths
    scan.outcome = outcome
    if panel.isVisible { run_search() }
  }
}
