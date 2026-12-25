import Carbon.HIToolbox
import Quartz
import QuickLookThumbnailing
import UniformTypeIdentifiers

final class DrawerTable: NSTableView {
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }  // Seek is never the active app
  // As from Finder, which moves within a drive and copies to another. Dropping back on the drawer does nothing.
  override func draggingSession(
    _ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext
  ) -> NSDragOperation { context == .outsideApplication ? [.copy, .move, .link, .generic] : [] }
}

// For the drawer, which can take keys without making Seek the active app, and its preview, which never does.
final class DrawerPanel: NSPanel {
  weak var drawer: Drawer?
  private var takes_keys = false
  init(_ content: NSVisualEffectView) {
    super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
    level = .floating
    hidesOnDeactivate = false
    collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
    isOpaque = false
    backgroundColor = .clear
    contentView = content
    content.round_corners()
  }
  // Only when asked, as macOS else gives the keyboard to the drawer once the search panel closes.
  override var canBecomeKey: Bool { takes_keys }
  func take_keys() {
    takes_keys = true
    makeKey()
  }
  override func sendEvent(_ event: NSEvent) {
    if event.type == .keyDown, !event.modifierFlags.contains(.command) {
      drawer?.keyDown(with: event)
    } else {
      super.sendEvent(event)
    }
  }
  override func resignKey() {
    super.resignKey()
    takes_keys = false
    drawer?.close_preview()
  }
}

extension NSPasteboard {
  var file_paths: [String] {
    let urls = readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
    return (urls ?? []).map(\.path)
  }
}

// Appears at the screen edge when a file drag starts in any app, keeps what is dropped on it until that is
// dragged out again. It holds paths, not copies, and forgets them when Seek quits.
final class Drawer: NSVisualEffectView, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
  static let width: CGFloat = 170, header: CGFloat = 34, row_height: CGFloat = 40, margin: CGFloat = 8
  private unowned let controller: Controller
  private(set) lazy var panel = DrawerPanel(self)
  let preview = DrawerPanel(NSVisualEffectView()),
    preview_view: QLPreviewView = QLPreviewView(frame: .zero, style: .normal)
  let table = DrawerTable()
  let label = NSTextField(labelWithString: "")
  private let symbol = NSImageView()
  private let clear_button = NSButton()
  private(set) var paths: [String] = [] {
    didSet {
      if let previewed, !paths.contains(previewed) { close_preview() }
      let selected = table.selectedRowIndexes.map { oldValue[$0] }  // rows shift
      table.reloadData()
      select(selected)
      update()
    }
  }
  private var removed: [String] = []
  private var share: NSSharingServicePicker?  // kept while it shows
  private var previewed: String?  // set before the preview shows, as sizing it takes a moment
  var drag_board = NSPasteboard(name: .drag), clipboard = NSPasteboard.general  // tests replace them
  private var seen_drag = 0  // the drag pasteboard's change count when the mouse went down or the drawer opened
  private var closing: DispatchWorkItem?
  private var side: DrawerSide { controller.config.drawer ?? .right }

  init(_ controller: Controller) {
    self.controller = controller
    super.init(frame: .zero)
    panel.drawer = self
    preview.contentView?.addSubview(preview_view)
    registerForDraggedTypes([.fileURL])

    table.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("path")))
    table.headerView = nil
    table.rowHeight = Self.row_height
    table.intercellSpacing = .zero
    table.style = .plain
    table.backgroundColor = .clear
    table.allowsMultipleSelection = true
    table.refusesFirstResponder = true  // else selected names turn white on the pale selection
    table.dataSource = self
    table.delegate = self
    table.target = self
    table.action = #selector(take_keys)  // not for drags, after which typing should go on where it was
    table.doubleAction = #selector(open_clicked)
    let scroll = NSScrollView()
    scroll.documentView = table
    scroll.drawsBackground = false
    scroll.hasVerticalScroller = true
    label.font = .systemFont(ofSize: 12, weight: .medium)
    symbol.image = NSImage(systemSymbolName: "tray.and.arrow.down", accessibilityDescription: "Drop files here")
    symbol.symbolConfiguration = .init(pointSize: 30, weight: .regular)
    symbol.unregisterDraggedTypes()  // image views take drops by default
    let menu = NSMenu()
    menu.allowsContextMenuPlugIns = false  // else macOS puts Ask Siri on top
    menu.delegate = self
    table.menu = menu  // not the header's too, where clickedRow would be out of date
    clear_button.show_cross("Remove all")
    clear_button.target = self
    clear_button.action = #selector(clear)
    for view in [label, clear_button, symbol, scroll] as [NSView] {
      view.translatesAutoresizingMaskIntoConstraints = false
      addSubview(view)
    }
    NSLayoutConstraint.activate([
      label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
      label.centerYAnchor.constraint(equalTo: topAnchor, constant: Self.header / 2),
      clear_button.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10.5),  // as in rows
      clear_button.centerYAnchor.constraint(equalTo: label.centerYAnchor),
      symbol.centerXAnchor.constraint(equalTo: centerXAnchor),
      symbol.centerYAnchor.constraint(equalTo: centerYAnchor),
      scroll.topAnchor.constraint(equalTo: topAnchor, constant: Self.header),
      scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
      scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
      scroll.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Self.margin),
    ])
    highlight(false)
    update()
  }

  required init?(coder: NSCoder) { fatalError("not used") }

  // === Showing ===

  // Mouse events from other apps need no permission, unlike keys.
  func start() {
    _ = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged]) { [unowned self] in
      mouse_event($0.type)
    }
  }

  // An app fills the drag pasteboard when a drag starts, not when a window or a text selection is dragged.
  func mouse_event(_ type: NSEvent.EventType) {
    let count = drag_board.changeCount
    if type == .leftMouseDown { seen_drag = count }
    // The count goes up before the files are there: keep looking until they are.
    guard count != seen_drag, drag_board.types?.contains(.fileURL) == true else { return }
    seen_drag = count
    drag_began()
  }

  func drag_began() {
    if side == .off { return }
    close_preview()
    show()
    close_after_drag()
  }

  // By shortcut it opens even if empty, to restore files or add copied ones, and hides without losing any.
  func toggle() {
    closing?.cancel()
    if panel.isVisible { return hide() }
    show()
    take_keys()
  }

  private func hide() {
    close_preview()
    panel.orderOut(nil)
  }

  @objc private func take_keys() { panel.take_keys() }

  private func show() {
    let mouse = NSEvent.mouseLocation
    guard let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) else { return }
    paths.removeAll { !FileManager.default.fileExists(atPath: $0) }
    panel.setFrame(Self.frame(rows: paths.count, side: side, visible: screen.visibleFrame, mouse: mouse), display: true)
    panel.orderFrontRegardless()
  }

  // Polled, as no event tells every way that a drag from another app can end. A drop arrives after the button is up.
  private func close_after_drag() {
    closing?.cancel()
    let dragging = NSEvent.pressedMouseButtons & 1 == 1
    closing = after(0.5) { [unowned self] in dragging ? close_after_drag() : update() }
  }

  // At the middle of the edge, but clear of the mouse, or a short drag would end on the drawer.
  static func frame(rows: Int, side: DrawerSide, visible: NSRect, mouse: NSPoint) -> NSRect {
    let most = min(8, Int((visible.height / 2 - 40 - header - margin) / row_height))  // fits above or below the mouse
    let height = header + row_height * CGFloat(min(max(rows, 2), most)) + margin
    var frame = NSRect(
      x: side == .left ? visible.minX + margin : visible.maxX - width - margin, y: visible.midY - height / 2,
      width: width, height: height)
    if frame.insetBy(dx: -40, dy: -40).contains(mouse) {
      frame.origin.y = mouse.y > visible.midY ? mouse.y - 40 - height : mouse.y + 40
    }
    return frame
  }

  // As large as the thumbnail. Folders and others without one only show their icon. Thumbnails of text are a whole
  // page, so short files get what they need in the viewer's font.
  static func preview_size(_ file: URL, _ thumbnail: CGImage?) -> NSSize {
    guard let thumbnail else { return NSSize(width: 200, height: 200) }
    var size = NSSize(width: thumbnail.width, height: thumbnail.height)
    let values = try? file.resourceValues(forKeys: [.contentTypeKey, .fileSizeKey])
    if let type = values?.contentType, type.conforms(to: .plainText) || type == .json,
      !type.conforms(to: .delimitedText),  // shown as a table
      values?.fileSize ?? .max < 20_000, let text = try? String(contentsOf: file, encoding: .utf8)
    {
      let used = (text as NSString).boundingRect(
        with: NSSize(width: size.width - 20, height: .infinity), options: .usesLineFragmentOrigin,
        attributes: [.font: NSFont(name: "Menlo", size: 11)!])
      size = NSSize(width: min(size.width, ceil(used.width) + 20), height: min(size.height, ceil(used.height) + 20))
    }
    return NSSize(width: max(size.width, 120), height: max(size.height, 120))
  }

  // Beside the drawer and level with the previewed row, which is as wide as the drawer, but all on screen.
  static func preview_frame(_ size: NSSize, side: DrawerSide, visible: NSRect, row: NSRect) -> NSRect {
    let width = size.width + 2 * margin, height = size.height + 2 * margin
    return NSRect(
      x: side == .left ? row.maxX + margin : row.minX - margin - width,
      y: min(max(row.midY - height / 2, visible.minY), visible.maxY - height), width: width, height: height)
  }

  // Grows or shrinks in place, and closes once empty.
  func update() {
    label.stringValue = paths.count == 1 ? "1 item" : "\(paths.count) items"
    label.isHidden = paths.isEmpty
    symbol.isHidden = !paths.isEmpty
    clear_button.isHidden = paths.isEmpty
    if paths.isEmpty || side == .off { return hide() }
    guard panel.isVisible, let visible = panel.screen?.visibleFrame else { return }
    var frame = Self.frame(rows: paths.count, side: side, visible: visible, mouse: .zero)
    frame.origin.y = min(max(panel.frame.midY - frame.height / 2, visible.minY), visible.maxY - frame.height)
    panel.setFrame(frame, display: true)
  }

  // === Contents ===

  private func highlight(_ targeted: Bool) {
    label.textColor = targeted ? .controlAccentColor : .secondaryLabelColor
    symbol.contentTintColor = label.textColor
  }

  // Held modifier keys narrow what the source offers. The drawer only notes where the files are.
  override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
    let offered = sender.draggingSourceOperationMask
    let operation = [.copy, .link, .generic].first { offered.contains($0) } ?? []
    highlight(operation != [])
    return operation
  }
  override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { draggingEntered(sender) }
  override func draggingExited(_ sender: NSDraggingInfo?) { highlight(false) }
  override func draggingEnded(_ sender: NSDraggingInfo) { highlight(false) }
  override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
    add(sender.draggingPasteboard.file_paths)
    return true
  }

  // What was dropped together is selected, so that dragging any of it takes all of it.
  func add(_ dropped: [String]) {
    let moved = Set(dropped)
    paths = paths.filter { !moved.contains($0) } + dropped
    removed.removeAll(where: moved.contains)
    select(dropped)
    table.scrollRowToVisible(paths.count - 1)
  }

  private func select(_ chosen: [String]) {
    let chosen = Set(chosen), rows = paths.indices.filter { chosen.contains(paths[$0]) }
    table.selectRowIndexes(IndexSet(rows), byExtendingSelection: false)
  }

  func remove(_ gone: [String]) {
    removed = gone
    paths.removeAll(where: Set(gone).contains)
  }
  @objc func clear() { remove(paths) }
  @objc private func remove_clicked(_ sender: NSView) { remove([(sender.superview as! ResultCell).path]) }

  func numberOfRows(in tableView: NSTableView) -> Int { paths.count }
  func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { ResultRow() }

  func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
    let cell = ResultCell(), path = paths[row], url = URL(fileURLWithPath: path)
    cell.path = path
    cell.removable = true
    cell.remove.target = self
    cell.remove.action = #selector(remove_clicked)
    let small = title_style.merging([.font: NSFont.systemFont(ofSize: 12, weight: .medium)]) { $1 }
    cell.title.attributedStringValue = NSAttributedString(string: url.lastPathComponent, attributes: small)
    let folder = (url.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath
    cell.subtitle.attributedStringValue = NSAttributedString(string: folder, attributes: subtitle_style)
    controller.set_icon(cell, path: path, is_dir: url.hasDirectoryPath)
    return cell
  }

  func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
    URL(fileURLWithPath: paths[row]) as NSURL
  }

  func tableView(
    _ tableView: NSTableView, draggingSession session: NSDraggingSession, willBeginAt screen_point: NSPoint,
    forRowIndexes rows: IndexSet
  ) { close_preview() }  // it may cover where they go

  // Refused or cancelled drops leave the files in the drawer.
  func tableView(
    _ tableView: NSTableView, draggingSession session: NSDraggingSession, endedAt screen_point: NSPoint,
    operation: NSDragOperation
  ) {
    if operation != [] { remove(session.draggingPasteboard.file_paths) }
  }

  // === Opening and context menu ===

  // The clicked file alone, though those dropped with it are selected too.
  @objc private func open_clicked() {
    if table.clickedRow >= 0 { NSWorkspace.shared.open(URL(fileURLWithPath: paths[table.clickedRow])) }
  }

  // Space previews the highlighted item, as in Finder, and the arrow keys go through them.
  override func keyDown(with event: NSEvent) {
    switch Int(event.keyCode) {
    case kVK_UpArrow, kVK_DownArrow: table.keyDown(with: event)  // which passes other keys back here
    case kVK_Escape, kVK_Space:
      if event.isARepeat { return }  // held down
      if previewed != nil {
        close_preview()
      } else if event.keyCode == kVK_Escape {
        hide()
      } else if table.selectedRow >= 0 {
        quick_look(table.selectedRow)
      }
    default: break
    }
  }

  func tableViewSelectionDidChange(_ notification: Notification) {
    if previewed != nil, table.selectedRow >= 0 { quick_look(table.selectedRow) }
  }

  func close_preview() {
    previewed = nil
    preview.orderOut(nil)
    preview_view.previewItem = nil  // else sound plays on
  }

  // Not the system's Quick Look panel, which only takes keys in the active app and which the search panel uses too.
  func quick_look(_ row: Int) {
    let path = paths[row], file = URL(fileURLWithPath: path)
    take_keys()
    if path == previewed { return }
    previewed = path
    let request = QLThumbnailGenerator.Request(
      fileAt: file, size: NSSize(width: 600, height: 600), scale: 1, representationTypes: .thumbnail)
    QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { thumbnail, _ in
      let size = Self.preview_size(file, thumbnail?.cgImage)
      DispatchQueue.main.async { [self] in
        guard previewed == path, let row = paths.firstIndex(of: path), let visible = panel.screen?.visibleFrame
        else { return }
        table.scrollRowToVisible(row)
        let row_frame = panel.convertToScreen(table.convert(table.rect(ofRow: row), to: nil))
        preview.setFrame(Self.preview_frame(size, side: side, visible: visible, row: row_frame), display: true)
        preview_view.frame = NSRect(origin: NSPoint(x: Self.margin, y: Self.margin), size: size)
        preview_view.previewItem = file as NSURL
        preview.orderFrontRegardless()
      }
    }
  }

  // For the selection if it was clicked, else for the clicked row alone, as in Finder.
  func menuNeedsUpdate(_ menu: NSMenu) {
    let row = table.clickedRow
    let rows = table.selectedRowIndexes.contains(row) ? table.selectedRowIndexes : row < 0 ? [] : [row]
    let files = rows.map { URL(fileURLWithPath: paths[$0]) }
    menu.removeAllItems()
    if !files.isEmpty {
      let apps = controller.app_menu(files) { [controller] in controller.open(files, with: $0) }
      if !apps.items.isEmpty { menu.addItem(withTitle: "Open With", action: nil, keyEquivalent: "").submenu = apps }
      menu.items += [
        ActionItem("Quick Look") { [self] in
          select([paths[row]])
          quick_look(row)
        },
        ActionItem("Share…") { [self] in  // the standard item does nothing in an inactive app
          share = NSSharingServicePicker(items: files)
          share?.show(relativeTo: table.rect(ofRow: row), of: table, preferredEdge: .minX)
        },
        ActionItem("Copy") { [controller] in controller.copy_files(files) },
        ActionItem("Show in Finder") { [controller] in controller.reveal(files) },
      ]
    }
    let restorable = removed.filter(FileManager.default.fileExists)
    var additions: [NSMenuItem] = []
    if !restorable.isEmpty {
      additions.append(ActionItem("Restore Last Removed Files") { [self] in add(restorable) })
    }
    if clipboard.types?.contains(.fileURL) == true {
      additions.append(ActionItem("Add Clipboard Contents to Drawer") { [self] in add(clipboard.file_paths) })
    }
    if !files.isEmpty, !additions.isEmpty { menu.addItem(.separator()) }
    menu.items += additions
  }
}
