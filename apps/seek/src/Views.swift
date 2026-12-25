import AppKit
import Carbon.HIToolbox
import Quartz

// === Row details ===

let byte_formatter = ByteCountFormatter()
let relative_formatter: RelativeDateTimeFormatter = {
  let formatter = RelativeDateTimeFormatter()
  formatter.unitsStyle = .short
  return formatter
}()

// Read live, so it is current even if the index isn't. `countable`: the folder's item count is worth
// loading.
func row_detail(_ path: String, item_count: String?) -> (text: String, missing: Bool, countable: Bool) {
  guard let info = file_info(path) else { return ("deleted since indexing", true, false) }
  let modified = Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec))
  let age = Date().timeIntervalSince(modified)
  let date_text =
    if age < 60 {
      "just now"
    } else if age < 7 * 86400 {
      relative_formatter.localizedString(for: modified, relativeTo: Date())
    } else if Calendar.current.isDate(modified, equalTo: Date(), toGranularity: .year) {
      modified.formatted(.dateTime.day().month(.abbreviated))
    } else {
      modified.formatted(.dateTime.day().month(.abbreviated).year())
    }
  let file_type = info.st_mode & S_IFMT
  if file_type == S_IFDIR {
    if path.hasSuffix(".app") { return (date_text, false, false) }
    return (item_count.map { "\($0)  ·  \(date_text)" } ?? date_text, false, item_count == nil)
  }
  if file_type == S_IFLNK { return ("symlink  ·  \(date_text)", false, false) }
  return ("\(byte_formatter.string(fromByteCount: Int64(info.st_size)))  ·  \(date_text)", false, false)
}

// Visible (non-hidden) entries of a folder, as Finder counts them, capped since folders can hold
// 100k+ files (~60-360 ms to list).
let max_item_count = 10_000
func item_count(_ path: String) -> String {
  guard let dir = opendir(path) else { return "no access" }
  defer { closedir(dir) }
  var count = 0
  while let entry = readdir(dir), count < max_item_count {
    if entry.pointee.d_name.0 != 46 { count += 1 }  // skips ., .. and dotfiles
  }
  if count == max_item_count { return "\(count.formatted())+ items" }
  return count == 1 ? "1 item" : "\(count.formatted()) items"
}

// Highlights whole grapheme clusters, as a folded NFD letter matches only its first bytes.
func highlighted(
  _ bytes: [UInt8], _ lo: Int, _ hi: Int, offsets: Set<Int>, prefix: String = "",
  normal: [NSAttributedString.Key: Any], highlight: [NSAttributedString.Key: Any]
) -> NSAttributedString {
  let out = NSMutableAttributedString(string: prefix, attributes: normal)
  var run = "", run_highlighted = false, offset = lo
  for cluster in String(decoding: bytes[lo..<hi], as: UTF8.self) {
    let width = cluster.utf8.count
    let is_match = (offset..<offset + width).contains { offsets.contains($0) }
    if is_match != run_highlighted && !run.isEmpty {
      out.append(NSAttributedString(string: run, attributes: run_highlighted ? highlight : normal))
      run = ""
    }
    run_highlighted = is_match
    run.append(cluster)
    offset += width
  }
  out.append(NSAttributedString(string: run, attributes: run_highlighted ? highlight : normal))
  return out
}

// === UI ===

// Cmd+Shift+Backspace, by key code: menu key equivalents for Backspace ignore Shift, so a menu item
// would also take Cmd+Backspace (line delete, or trash in the panel).
func clears_recents(_ event: NSEvent) -> Bool {
  event.keyCode == UInt16(kVK_Delete)
    && event.modifierFlags.intersection([.command, .shift, .option, .control]) == [.command, .shift]
}

final class Panel: NSPanel {
  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { true }
  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    if !clears_recents(event) { return super.performKeyEquivalent(with: event) }
    controller?.clear_recents()
    return true
  }
  var controller: Controller? { delegate as? Controller }
  // Esc while focus is outside the search field (e.g. after clicking the Quick Look pane)
  override func cancelOperation(_ sender: Any?) { controller?.escape() }
  // The system Quick Look panel asks the responder chain who feeds it previews.
  override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }
  override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
    controller?.quick_look_visible = true
    panel.dataSource = controller
    panel.delegate = controller
  }
  override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
    controller?.quick_look_visible = false
    controller?.quick_look_wanted = false  // closed by Quick Look's own button
    panel.dataSource = nil
    panel.delegate = nil
    // Closing Quick Look leaves no key window: hand focus back, or clicking elsewhere would never
    // resign key and hide the panel.
    if isVisible { makeKeyAndOrderFront(nil) }
  }
}

final class ResultCell: NSTableCellView {
  let icon = NSImageView()
  let title = NSTextField(labelWithString: "")
  let subtitle = NSTextField(labelWithString: "")
  let detail = NSTextField(labelWithString: "")
  // Space is kept for it on the recents list, though it shows only while hovered or selected.
  let remove = NSButton()
  lazy var remove_width = remove.widthAnchor.constraint(equalToConstant: 0)
  var removable = false {
    didSet { remove_width.constant = removable ? 16 : 0 }
  }
  var path = ""

  func show_remove(_ shown: Bool) { remove.isHidden = !(removable && shown) }

  init() {
    super.init(frame: .zero)
    remove.show_cross("Remove")
    remove.isHidden = true
    icon.unregisterDraggedTypes()  // else it would take files dropped on the drawer
    detail.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
    detail.alignment = .right
    for label in [title, subtitle] {
      label.maximumNumberOfLines = 1
      label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }
    detail.setContentCompressionResistancePriority(.required, for: .horizontal)
    for view in [icon, title, subtitle, detail, remove] {
      view.translatesAutoresizingMaskIntoConstraints = false
      addSubview(view)
    }
    NSLayoutConstraint.activate([
      icon.widthAnchor.constraint(equalToConstant: 24), icon.heightAnchor.constraint(equalToConstant: 24),
      icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
      icon.centerYAnchor.constraint(equalTo: centerYAnchor),
      remove_width, remove.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
      remove.centerYAnchor.constraint(equalTo: centerYAnchor),
      detail.trailingAnchor.constraint(equalTo: remove.leadingAnchor, constant: -2),
      detail.centerYAnchor.constraint(equalTo: centerYAnchor),
      title.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 10),
      title.trailingAnchor.constraint(equalTo: detail.leadingAnchor, constant: -12),
      title.bottomAnchor.constraint(equalTo: centerYAnchor, constant: 1),
      subtitle.leadingAnchor.constraint(equalTo: title.leadingAnchor),
      subtitle.trailingAnchor.constraint(equalTo: title.trailingAnchor),
      subtitle.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 1),
    ])
  }

  required init?(coder: NSCoder) { fatalError("not used") }
}

// An attributed string's paragraph style overrides the label's own lineBreakMode, so it goes here.
func line_style(_ mode: NSLineBreakMode) -> NSParagraphStyle {
  let style = NSMutableParagraphStyle()
  style.lineBreakMode = mode
  return style
}
let title_style: [NSAttributedString.Key: Any] = [
  .font: NSFont.systemFont(ofSize: 14, weight: .medium), .foregroundColor: NSColor.labelColor,
  .paragraphStyle: line_style(.byTruncatingMiddle),
]
// The accent color itself is too light on the gray panel (~2.9:1 contrast for systemBlue), so
// matched letters use it darkened in light mode (~5.7:1) and lightened in dark mode (~5:1).
let match_color = NSColor(name: nil) { appearance in
  appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    ? NSColor.controlAccentColor.blended(withFraction: 0.25, of: .white) ?? .controlAccentColor
    : NSColor.controlAccentColor.blended(withFraction: 0.35, of: .black) ?? .controlAccentColor
}
// In dark mode, a tint as light as the panel would leave the text on a selected row hard to read.
let selection_color = NSColor(name: nil) { appearance in
  appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    ? (NSColor.controlAccentColor.blended(withFraction: 0.5, of: .black) ?? .controlAccentColor).withAlphaComponent(0.7)
    : NSColor.controlAccentColor.withAlphaComponent(0.18)
}
let title_match_style = title_style.merging([
  .font: NSFont.systemFont(ofSize: 14, weight: .bold), .foregroundColor: match_color,
]) { $1 }
let subtitle_font = NSFont.systemFont(ofSize: 11)
let subtitle_style: [NSAttributedString.Key: Any] = [
  .font: subtitle_font, .foregroundColor: NSColor.secondaryLabelColor,
  .paragraphStyle: line_style(.byTruncatingHead),
]
let subtitle_match_style = subtitle_style.merging([
  .font: NSFont.systemFont(ofSize: 11, weight: .semibold), .foregroundColor: NSColor.labelColor,
]) { $1 }

// The system font has no "↩", and its fallback glyph (Lucida Grande) sits above the text's middle:
// this baseline offset moves the glyph's middle to half the cap height, level with the words beside it.
let return_arrow_offset: CGFloat = {
  let arrow = NSAttributedString(string: "↩", attributes: [.font: subtitle_font])
  return subtitle_font.capHeight / 2 - CTLineGetImageBounds(CTLineCreateWithAttributedString(arrow), nil).midY
}()

func arrow_subtitle(_ text: String) -> NSAttributedString {
  let result = NSMutableAttributedString(string: text, attributes: subtitle_style)
  for range in text.ranges(of: "↩") {
    result.addAttribute(.baselineOffset, value: return_arrow_offset, range: NSRange(range, in: text))
  }
  return result
}

// === Help (Cmd+/) ===

let help_sections: [(title: String, rows: [(syntax: String, meaning: String)])] = [
  (
    "Search",
    [
      ("wiki banner", "fuzzy match on names and folders"),
      (".pdf .png", "name ends in one of these"),
      ("kind:image  kind:code", "also video, audio, doc, archive"),
      ("\"2026 - test\"", "contains this text as is"),
      ("-draft  -.pdf  -in:tmp", "leave out what matches"),
      ("dir:  file:", "only folders / only files"),
      ("in:~/Documents  in:dev/wiki", "inside a folder (full or partial path)"),
      ("in:/opt/homebrew", "folders the index skips are scanned"),
      ("mod:7d  mod:12h", "modified within (h, d, w, mo, y), newest first"),
      (">100mb  <2k", "file size (b, k, m, g), largest first"),
      ("?example 2026", "search file contents"),
      ("2*3  5 ft in m", "calculate, convert units"),
      ("~/dev/notes.md", "jump to a pasted path"),
      ("ada", "matching contact"),
      ("text repl", "System Settings pane or topic"),
    ]
  ),
  (
    "Keys and actions",
    [
      ("↩\u{FE0E}  ⌘↩\u{FE0E}", "open / reveal in Finder"),
      ("⌘E  ⌘O", "open in your editor / another app"),
      ("⌘R", "rename"),
      ("⌘C  ⌘⇧C", "copy path / copy file"),
      ("⌘⌫  ⌘Z", "move to Trash / undo"),
      ("⌥⌫  ⌘⇧⌫", "remove from / clear recents and history"),
      ("⌘Y  ⌘P", "Quick Look / preview pane"),
      ("⇧↑  ⇧↓", "select several results"),
      ("⌘1–9", "open the nth visible result"),
      ("⇥  ⇧⇥", "search inside a folder / its parent"),
      ("↑", "earlier searches (in an empty field)"),
      ("⌘/  ⌘,", "this help / settings"),
      ("ssh", "status · ssh <alias> opens a shell"),
      ("otp", "accounts · otp check to verify"),
      ("otp fill", "token number + paired Brave host"),
    ]
  ),
]

// Four columns whose cells wrap, so the whole list fits without scrolling (\u{FE0E} keeps ↩ a text
// glyph, not an emoji).
func help_text() -> NSAttributedString {
  let widths: [CGFloat] = [25, 31, 10, 34]  // percent of the panel per column
  let table = NSTextTable()
  table.numberOfColumns = widths.count
  let syntax_font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
  let meaning_font = NSFont.systemFont(ofSize: 12)
  let out = NSMutableAttributedString()
  func cell(_ text: String, row: Int, column: Int, span: Int = 1, font: NSFont, color: NSColor) {
    let block = NSTextTableBlock(
      table: table, startingRow: row, rowSpan: 1, startingColumn: column, columnSpan: span)
    block.setValue(widths[column..<column + span].reduce(0, +), type: .percentageValueType, for: .width)
    block.setWidth(row == 0 ? 4 : 2, type: .absoluteValueType, for: .padding, edge: .minY)
    block.setWidth(2, type: .absoluteValueType, for: .padding, edge: .maxY)
    block.setWidth(10, type: .absoluteValueType, for: .padding, edge: .maxX)
    let style = NSMutableParagraphStyle()
    style.textBlocks = [block]
    out.append(
      NSAttributedString(
        string: text + "\n", attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style]))
  }
  let title_font = NSFont.systemFont(ofSize: 13, weight: .semibold)
  for (idx, section) in help_sections.enumerated() {
    cell(section.title, row: 0, column: 2 * idx, span: 2, font: title_font, color: .labelColor)
  }
  for row in 0..<(help_sections.map(\.rows.count).max() ?? 0) {
    for (idx, section) in help_sections.enumerated() {
      let (syntax, meaning) = row < section.rows.count ? section.rows[row] : ("", "")
      cell(syntax, row: row + 1, column: 2 * idx, font: syntax_font, color: match_color)
      cell(meaning, row: row + 1, column: 2 * idx + 1, font: meaning_font, color: .labelColor)
    }
  }
  return out
}

extension NSView {
  func track_hover() {
    if trackingAreas.contains(where: { $0.owner === self }) { return }  // .inVisibleRect follows the view, so one lasts
    addTrackingArea(
      NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
  }
}

extension NSVisualEffectView {
  func round_corners() {
    material = .popover
    state = .active
    // A mask image, not a clipped layer: the material and the window shadow then follow the rounded
    // shape, where a layer corner radius left the square's corners lighter. The cap insets keep the
    // corners as the image stretches.
    let radius: CGFloat = 14
    let mask = NSImage(size: NSSize(width: 2 * radius + 1, height: 2 * radius + 1), flipped: false) { rect in
      NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
      return true
    }
    mask.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
    maskImage = mask
  }
}

extension NSButton {
  func show_cross(_ description: String) {
    image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: description)
    isBordered = false
    contentTintColor = .tertiaryLabelColor
    refusesFirstResponder = true  // typing stays in the search field
  }
}

final class ActionItem: NSMenuItem {
  private let run: () -> Void

  init(_ title: String, run: @escaping () -> Void) {
    self.run = run
    super.init(title: title, action: #selector(pick), keyEquivalent: "")
    target = self
  }

  required init(coder: NSCoder) { fatalError("not used") }
  @objc private func pick() { run() }
}

func small_note(_ text: String = "") -> NSTextField {
  let note = NSTextField(wrappingLabelWithString: text)
  note.font = .systemFont(ofSize: 11)
  note.textColor = .secondaryLabelColor
  return note
}

// The search field keeps focus, so the table never draws its (active) selection: draw it here.
final class ResultRow: NSTableRowView {
  var hovered = false {
    didSet { update_remove() }
  }
  override var isSelected: Bool {
    didSet { update_remove() }
  }
  func update_remove() { subviews.lazy.compactMap { $0 as? ResultCell }.first?.show_remove(isSelected || hovered) }

  // tracked while Seek is inactive too: its panel never activates the app
  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    track_hover()
  }
  override func mouseEntered(with event: NSEvent) { hovered = true }
  override func mouseExited(with event: NSEvent) { hovered = false }

  override func drawSelection(in dirtyRect: NSRect) {
    selection_color.setFill()
    NSBezierPath(roundedRect: bounds.insetBy(dx: 4, dy: 1), xRadius: 7, yRadius: 7).fill()
  }
}
let home_bytes = Array(NSHomeDirectory().utf8)
