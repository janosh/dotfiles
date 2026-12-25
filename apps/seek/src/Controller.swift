import AppKit
import Carbon.HIToolbox
import Contacts
import Quartz
import UserNotifications

let max_results = 100
let preview_width: CGFloat = 420
let quick_look_animation_seconds = 0.4

extension Hotkey {
  enum Action: UInt32 { case toggle = 1, fill, drawer }

  func register(_ action: Action) -> EventHotKeyRef? {
    let identifier = EventHotKeyID(signature: 0x7365_656B, id: action.rawValue)  // "seek"
    var ref: EventHotKeyRef?
    guard RegisterEventHotKey(code, modifiers, identifier, GetApplicationEventTarget(), 0, &ref) == noErr else {
      return nil
    }
    return ref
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
  private var registered: [Hotkey.Action: (key: Hotkey, ref: EventHotKeyRef)] = [:]
  private var hotkey_errors: [Hotkey.Action: String] = [:]
  var hotkey_error: String? { hotkey_errors.isEmpty ? nil : hotkey_errors.values.sorted().joined(separator: " ") }
  var config = SeekConfig()
  var config_path = SeekConfig.path
  var config_watch: ConfigWatch?
  var config_error: String?
  lazy var settings_window = SettingsWindow(controller: self)
  var on_status: (() -> Void)?  // keeps the Settings window current while it is open
  var answer: Answer?
  var auth_active = false
  lazy var brave_overlay = BraveOverlay(self)
  lazy var drawer = Drawer(self)
  var contacts: [FoldedContact] = []
  var contact_photo: (id: String, image: NSImage?)?  // the latest matched contact's, nil without one
  var settings_topics: [SettingsTopic] = []
  var content_process: Process?  // running mdfind of a "?" query, main thread only
  var folder_scan: FolderScan?  // main thread only
  var notice: String?  // shown until the query changes
  var find_port: CFMessagePort?  // answers `seek find` for as long as it is kept
  var renaming: (from: URL, query: String)?  // while the search field takes a new name
  var anchor_row = 0  // Shift+arrow selection runs from anchor_row to cursor_row
  var cursor_row = 0
  // Whether the user picked the selection since the query last changed: Cmd+Backspace trashes only
  // then, never the row a search selected on its own.
  var navigated = false
  var recall_pos: Int?  // position in query_history of the query Up recalled, until the user types
  let snippet_queue = OperationQueue()
  var history_store = UserDefaults.standard
  // Returns where the file went. Tests replace it.
  var trash: (URL) throws -> URL? = { url in
    var trashed: NSURL?
    try FileManager.default.trashItem(at: url, resultingItemURL: &trashed)
    return trashed as URL?
  }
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
    drawer.start()
    if !register_hotkey(config.hotkey) { open_settings() }
    register_hotkey(config.active_drawer_hotkey, for: .drawer)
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
    serve_find()
    // macOS asks once. Seek only notifies about stored logins.
    if !config.ssh.isEmpty { UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { _, _ in } }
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
    background.round_corners()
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

    status.font = subtitle_font
    status.textColor = .tertiaryLabelColor
    status.lineBreakMode = .byTruncatingTail
    status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)  // else long errors widen the panel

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
          switch action {
          case .toggle: controller.toggle()
          case .fill: controller.brave_overlay.choose()
          case .drawer: controller.drawer.toggle()
          }
        }
        return noErr
      }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), nil)
  }

  // Keep the working shortcut if another app owns a newly edited one.
  @discardableResult
  func register_hotkey(_ hotkey: Hotkey?, for action: Hotkey.Action = .toggle) -> Bool {
    hotkey_errors[action] = nil
    guard let hotkey else {
      unregister_hotkey(action)
      return true
    }
    let current = registered[action]?.key
    if current?.code == hotkey.code && current?.modifiers == hotkey.modifiers { return true }
    guard let replacement = hotkey.register(action) else {
      hotkey_errors[action] = "\(hotkey.label) is already in use. Record another shortcut."
      return false
    }
    unregister_hotkey(action)
    registered[action] = (hotkey, replacement)
    return true
  }

  func unregister_hotkey(_ action: Hotkey.Action) {
    if let old = registered.removeValue(forKey: action) { UnregisterEventHotKey(old.ref) }
  }

  // Menu items act only while the panel or Quick Look is in front, never on hidden results from Settings,
  // where Cmd+C still copies.
  var panel_in_front: Bool { panel.isKeyWindow || quick_look_visible }
  @objc func validateMenuItem(_ item: NSMenuItem) -> Bool {
    panel_in_front && renaming == nil || item.action == #selector(copy_selected)
  }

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
    _ = stop_renaming()
    _ = generation.next()
    stop_content_search()
    notice = nil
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
      after(60) { [self] in
        if !panel.isVisible && self.folder_scan === folder_scan { stop_folder_scan() }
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
    if let renaming {
      status.stringValue = "New name for \(renaming.from.lastPathComponent)  ·  ↩ rename  ·  esc cancel"
      return
    }
    var parts = [notice].compactMap { $0 }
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
    let recents = showing_recents && !results.isEmpty ? "recently opened" : nil
    parts += [indexer.failure, usage_error, config_error, hotkey_error, recents, "⌘/ help"]
      .compactMap { $0 }
    status.stringValue = parts.joined(separator: "  ·  ")
    on_status?()
  }

  // === Searching ===

  func controlTextDidChange(_ notification: Notification) {
    if renaming != nil { return }
    set_help(false)
    navigated = false
    recall_pos = nil
    run_search()
  }

  func run_search() {
    if renaming != nil { return }  // the field holds no query
    stop_content_search()
    let query = field.stringValue
    if query != results_query { notice = nil }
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
}
