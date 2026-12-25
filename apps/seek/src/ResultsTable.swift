import AppKit
import UniformTypeIdentifiers

// Rows drag out as files (copy into other apps). The panel floats above all windows and would
// cover drop targets, so it hides once a drag leaves it, as Spotlight does; the drag session
// outlives the hidden window.
final class ResultTable: NSTableView {
  override func draggingSession(
    _ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext
  ) -> NSDragOperation { context == .outsideApplication ? .copy : .link }  // the drawer takes links, text fields don't

  // NSTableView doesn't implement this optional method, so there is no super to call.
  override func draggingSession(_ session: NSDraggingSession, movedTo screen_point: NSPoint) {
    guard let window, window.isVisible, !NSMouseInRect(screen_point, window.frame, false),
      let controller = window.delegate as? Controller
    else { return }
    controller.hide()
    controller.drawer.drag_began()
  }
}

extension Controller {
  // === Rows and selection ===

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

  var selected_path: String? { table.selectedRowIndexes.isEmpty ? nil : results_path(cursor_row) }
  var selected_paths: [String] { table.selectedRowIndexes.compactMap(results_path) }
  var selected_urls: [URL] { selected_paths.map { URL(fileURLWithPath: $0) } }
  func results_path(_ row: Int) -> String? {
    guard let index = results_index, let pos = result_pos(row) else { return nil }
    return index.path(Int(results[pos].idx))
  }

  func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
    results_path(row).map { URL(fileURLWithPath: $0) as NSURL }
  }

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
        cell.remove.toolTip = "Remove from recents (⌥⌫)"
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
    let in_home = (path_bytes[..<parent_end] + [47]).starts(with: home_bytes + [47])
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
    let type_icon =
      type_icons[type_key]
      ?? NSWorkspace.shared.icon(for: is_dir ? .folder : UTType(filenameExtension: type_key) ?? .data)
    type_icons[type_key] = type_icon
    cell.icon.image = type_icon
    DispatchQueue.global(qos: .userInitiated).async {
      let image = NSWorkspace.shared.icon(forFile: path)
      _ = image.cgImage(forProposedRect: nil, context: nil, hints: nil)  // decode off the main thread
      DispatchQueue.main.async {
        self.icon_cache.setObject(image, forKey: path as NSString)
        if cell.path == path { cell.icon.image = image }
      }
    }
  }

  // === Answer row ===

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
}
