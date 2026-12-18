import AppKit
import Carbon.HIToolbox

// One nonactivating window keeps the text insertion point in Brave, including on click.
private final class SuggestionPanel: NSPanel {
  override var canBecomeKey: Bool { false }
  override var canBecomeMain: Bool { false }
}

// A single path for the fill and inset border keeps the corners transparent even over a colored button.
private final class SuggestionSurface: NSView {
  static func outline(_ bounds: NSRect) -> NSBezierPath {
    NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 14, yRadius: 14)
  }

  override func draw(_ dirtyRect: NSRect) {
    let outline = Self.outline(bounds)
    NSColor.windowBackgroundColor.withAlphaComponent(1).setFill()
    outline.fill()
    NSColor.separatorColor.setStroke()
    outline.stroke()
  }
}

// Brave stays active, so the usual key-window hover and first-click behavior doesn't apply.
private final class SuggestionButton: NSButton {
  private var hovered = false { didSet { needsDisplay = true } }

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  override func resetCursorRects() {
    if isEnabled { addCursorRect(bounds, cursor: .pointingHand) }
  }
  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    guard !trackingAreas.contains(where: { $0.owner === self }) else { return }
    addTrackingArea(
      NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
  }
  override func mouseEntered(with event: NSEvent) { hovered = true }
  override func mouseExited(with event: NSEvent) { hovered = false }
  override func viewDidHide() { super.viewDidHide(); hovered = false }

  override func draw(_ dirtyRect: NSRect) {
    if isEnabled && (hovered || isHighlighted) {
      NSColor.controlAccentColor.withAlphaComponent(isHighlighted ? 0.30 : 0.16).setFill()
      let background =
        title.isEmpty ? NSBezierPath(roundedRect: bounds, xRadius: 10, yRadius: 10) : SuggestionSurface.outline(bounds)
      background.fill()
    }
    if title.isEmpty { return super.draw(dirtyRect) }
    // Keep the title above the host while the entire row, including its icon, is one button.
    let title_frame = NSRect(x: 53, y: isFlipped ? 10 : 32, width: 172, height: 24)
    cell?.draw(withFrame: title_frame, in: self)
  }
}

final class BraveOverlay: NSObject {
  private static let compact_size = NSSize(width: 312, height: 66)
  private unowned let controller: Controller
  let panel: NSPanel = SuggestionPanel(
    contentRect: NSRect(origin: .zero, size: compact_size), styleMask: [.borderless, .nonactivatingPanel],
    backing: .buffered, defer: true)
  private let action = SuggestionButton()
  private let icon = NSImageView(frame: NSRect(x: 14, y: 18, width: 30, height: 30))
  private let progress = NSProgressIndicator(frame: NSRect(x: 17, y: 21, width: 24, height: 24))
  private let detail = NSTextField(labelWithString: "")
  private let next = SuggestionButton()
  private let add = SuggestionButton()
  private let close = SuggestionButton()
  private let compact = SuggestionSurface()
  private let picker = SuggestionSurface()
  private let heading = NSTextField(wrappingLabelWithString: "")
  private let menu = NSPopUpButton()
  private let suggestion = NSTextField(labelWithString: "Suggested")
  private lazy var confirm = NSButton(title: "Pair & Fill", target: self, action: #selector(pair_and_fill))
  private var timeout: DispatchWorkItem?
  private static let fill_key = Hotkey(
    code: UInt32(kVK_ANSI_O), modifiers: UInt32(controlKey | optionKey), label: "⌃⌥O")
  private let shortcut = NSTextField(labelWithString: fill_key.label)
  private var hotkey: EventHotKeyRef?
  private var observer: AXObserver?
  private var pending: DispatchWorkItem?
  private var generation = 0
  private var offered: BraveField?
  private var dismissed: BraveField?
  private var slots: [Int] = []
  private var selection = 0
  var preview: ((String) -> Void)? { didSet { activate() } }
  private let queue = DispatchQueue(label: "seek.brave", qos: .userInitiated)

  init(_ controller: Controller) {
    self.controller = controller
    super.init()
    panel.level = .floating
    panel.isFloatingPanel = true
    panel.acceptsMouseMovedEvents = true
    panel.hidesOnDeactivate = false
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = true
    panel.contentView = compact

    progress.style = .spinning
    progress.isDisplayedWhenStopped = false
    icon.image = NSImage(systemSymbolName: "touchid", accessibilityDescription: "Touch ID")
    icon.symbolConfiguration = .init(pointSize: 24, weight: .medium)
    icon.contentTintColor = .controlAccentColor
    detail.frame = NSRect(x: 53, y: 10, width: 198, height: 18)
    detail.font = .systemFont(ofSize: 12)
    detail.textColor = .secondaryLabelColor
    detail.lineBreakMode = .byTruncatingMiddle
    shortcut.frame = NSRect(x: 225, y: 33, width: 42, height: 19)
    shortcut.font = .systemFont(ofSize: 12, weight: .medium)
    shortcut.textColor = .secondaryLabelColor
    for button in [action, next, add, close] {
      button.isBordered = false
      button.target = self
      button.refusesFirstResponder = true
      button.title = ""
    }
    action.frame = compact.bounds
    action.alignment = .left
    action.font = .systemFont(ofSize: 14, weight: .semibold)
    for (button, origin, symbol, label, selector) in [
      (next, NSPoint(x: 251, y: 3), "arrow.triangle.2.circlepath", "Next token", #selector(next_token)),
      (add, NSPoint(x: 279, y: 3), "plus", "Pair another token", #selector(choose_account)),
      (close, NSPoint(x: 279, y: 33), "xmark", "Dismiss", #selector(dismiss)),
    ] {
      button.frame = NSRect(origin: origin, size: NSSize(width: 27, height: 29))
      button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
      button.toolTip = label
      button.action = selector
    }
    for view in [icon, progress, detail, shortcut, action, next, add, close] { compact.addSubview(view) }

    heading.font = .systemFont(ofSize: 14, weight: .semibold)
    heading.lineBreakMode = .byCharWrapping
    menu.frame = NSRect(x: 12, y: 50, width: 356, height: 28)
    menu.target = self
    menu.action = #selector(select_account)
    menu.setAccessibilityLabel("Authenticator account")
    suggestion.frame = NSRect(x: 15, y: 15, width: 144, height: 18)
    suggestion.font = .systemFont(ofSize: 12, weight: .medium)
    suggestion.textColor = .secondaryLabelColor
    let cancel = NSButton(title: "Cancel", target: self, action: #selector(dismiss))
    cancel.frame = NSRect(x: 184, y: 8, width: 76, height: 32)
    confirm.bezelColor = .controlAccentColor
    confirm.frame = NSRect(x: 272, y: 8, width: 96, height: 32)
    for view in [heading, menu, suggestion, cancel, confirm] { picker.addSubview(view) }
  }

  func start() {
    NSWorkspace.shared.notificationCenter.addObserver(
      self, selector: #selector(activate), name: NSWorkspace.didActivateApplicationNotification, object: nil)
    activate()
  }

  @objc private func activate(_ notification: Notification? = nil) {
    if let observer { CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes) }
    observer = nil
    dismissed = nil
    hide()
    guard let app = NSWorkspace.shared.frontmostApplication, app.executableURL?.path == BraveField.executable else {
      preview?("Switch to Brave and focus a code field. Filling is disabled.")
      return
    }
    guard AXIsProcessTrusted() else {
      preview?("Seek needs macOS Accessibility access.")
      return
    }
    preview?("Waiting for a code field in Brave.")
    let pid = app.processIdentifier
    guard
      AXObserverCreate(
        pid,
        { _, _, _, context in
          guard let context else { return }
          Unmanaged<BraveOverlay>.fromOpaque(context).takeUnretainedValue().refresh()
        }, &observer) == .success, let observer
    else {
      preview?("Cannot connect to Brave.")
      return
    }
    let browser = AXUIElementCreateApplication(pid)
    for name in [kAXFocusedUIElementChangedNotification, kAXFocusedWindowChangedNotification] {
      guard
        AXObserverAddNotification(observer, browser, name as CFString, Unmanaged.passUnretained(self).toOpaque())
          == .success
      else {
        self.observer = nil
        preview?("Brave did not allow focus notifications.")
        NSLog("Seek could not watch Brave focus changes")
        return
      }
    }
    CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
    refresh()
  }

  private func cancel_refresh() {
    pending?.cancel()
    generation += 1  // An AX lookup already running can still deliver its result.
  }

  // AX calls can stall if a renderer is busy. Follow scrolling only while an offer is visible.
  private func refresh() {
    guard observer != nil, !controller.panel.isVisible, !controller.auth_active else { return hide() }
    cancel_refresh()
    let request = generation
    let previewing = preview != nil
    let work = DispatchWorkItem { [weak self, offered, slots] in
      let field = try? BraveField.focused()
      let is_otp = field?.is_otp == true
      let frame = is_otp ? field?.frame : nil
      let choices = field.flatMap { field -> [Int]? in
        guard frame != nil else { return nil }
        if previewing { return [] }
        if offered?.same(as: field) == true { return slots }
        guard FileManager.default.fileExists(atPath: AuthVault.local.path) else { return nil }
        do { return try AuthVault.local.suggestions(for: field.host) } catch {
          NSLog("Seek could not read private site bindings")
          return nil
        }
      }
      DispatchQueue.main.async { [weak self] in
        guard let self, generation == request else { return }
        guard let field, let frame, let choices else {
          if field == nil {
            self.preview?("Focus an editable field on a top-level HTTPS page.")
          } else if !is_otp {
            self.preview?("This field has no recognized code label.")
          } else {
            self.preview?("Scroll the code field into view.")
          }
          dismissed = nil
          return hide()
        }
        if dismissed?.same(as: field) == true { return }
        dismissed = nil
        present(field, frame: frame, choices: choices)
      }
    }
    pending = work
    queue.asyncAfter(wallDeadline: .now() + 0.06, execute: work)
  }

  static func origin(field: CGRect, size: CGSize, screen: CGRect) -> CGPoint? {
    guard screen.contains(CGPoint(x: field.midX, y: field.midY)), size.width <= screen.width else { return nil }
    let left = min(max(field.minX, screen.minX), screen.maxX - size.width)
    let above = field.maxY + 6
    let bottom = above + size.height <= screen.maxY ? above : field.minY - size.height - 6
    guard bottom >= screen.minY else { return nil }
    return CGPoint(x: left.rounded(), y: bottom.rounded())
  }

  func present(_ field: BraveField, frame: CGRect, choices: [Int], unpaired: [PairingAccount]? = nil) {
    if offered?.same(as: field) != true || slots != choices || unpaired != nil {
      hide()
      offered = field
      slots = choices
      selection = 0
      if let unpaired {
        show_picker(unpaired, host: field.host)
      } else if preview != nil {
        // Demo accounts exercise the same picker without reading the vault or enabling confirmation.
        let sample = String(field.host.split(separator: ".").dropLast().last ?? "")
        show_picker(
          [
            PairingAccount(slot: 1, issuer: "Example", label: "Personal"),
            PairingAccount(slot: 2, issuer: sample.uppercased(), label: "Demo"),
          ], host: field.host)
      } else {
        if !slots.isEmpty { hotkey = Self.fill_key.register(.fill) }
        update_title()
      }
    }
    guard let top = NSScreen.screens.first?.frame.maxY else { return hide() }
    let anchor = CGRect(x: frame.minX, y: top - frame.maxY, width: frame.width, height: frame.height)
    guard
      let origin = NSScreen.screens.lazy.compactMap({
        Self.origin(field: anchor, size: self.panel.frame.size, screen: $0.visibleFrame)
      }).first
    else {
      preview?("No room for a suggestion by this field.")
      return hide()
    }
    if panel.frame.origin != origin { panel.setFrameOrigin(origin) }
    if !panel.isVisible {
      panel.orderFrontRegardless()
      panel.invalidateShadow()
      if let preview {
        let result = selected_account.map { "Suggested sample token \($0.slot)." } ?? "No unique match."
        preview(panel.isVisible ? "Chooser shown. \(result) Pairing is disabled." : "Chooser could not be shown.")
      }
    }
    pending = after(0.14) { [weak self] in self?.refresh() }
  }

  private func update_title() {
    guard let offered else { return }
    action.title = slots.isEmpty ? "Choose token…" : "Fill code · Token \(slots[selection])"
    action.action = slots.isEmpty ? #selector(choose_account) : #selector(choose)
    action.toolTip = slots.isEmpty ? "Show accounts with Touch ID" : "Fill with Touch ID"
    detail.stringValue = "Seek · " + offered.host
    add.isHidden = slots.isEmpty
    next.isHidden = slots.count < 2
    shortcut.isHidden = hotkey == nil
  }

  @objc private func next_token() {
    guard slots.count > 1 else { return }
    selection = (selection + 1) % slots.count
    update_title()
  }

  @objc func choose() {
    guard let field = offered, !slots.isEmpty, panel.contentView === compact, preview == nil, !controller.auth_active
    else { return }
    let slot = slots[selection]
    dismiss()
    controller.perform_auth(.site(slot, field.host, .fill), offered: field)
  }

  func show_approval_progress() {
    cancel_refresh()
    action.isEnabled = false
    action.title = "Waiting for Touch ID…"
    action.toolTip = nil
    for view in [icon, shortcut, next, add, close] { view.isHidden = true }
    progress.startAnimation(nil)
    panel.displayIfNeeded()
    CATransaction.flush()
  }

  @objc private func choose_account() {
    guard let field = offered, preview == nil, !controller.auth_active else { return }
    dismissed = field
    controller.perform_auth(title: "Could not choose a token") { [self, slots] in
      defer { if !action.isEnabled { hide() } }
      let (unpaired, frame) = try await AuthVault.local.pairing_accounts(for: field)
      guard preview == nil, !controller.panel.isVisible else { return nil }
      dismissed = nil
      present(field, frame: frame, choices: slots, unpaired: unpaired)
      return nil
    }
    show_approval_progress()
  }

  private func show_picker(_ unpaired: [PairingAccount], host: String) {
    heading.stringValue = (preview == nil ? "Pair with " : "Preview · ") + host
    let height = ceil(heading.sizeThatFits(NSSize(width: 350, height: CGFloat.greatestFiniteMagnitude)).height)
    heading.frame = NSRect(x: 15, y: 86, width: 350, height: height)
    panel.setContentSize(NSSize(width: 380, height: 100 + height))
    panel.contentView = picker
    let groups = Dictionary(grouping: unpaired) { $0.suggests(host) }
    let matches = groups[true] ?? []
    menu.addItem(withTitle: "Choose an account…")
    for (index, account) in (matches + (groups[false] ?? [])).enumerated() {
      menu.addItem(withTitle: account.title)
      menu.lastItem?.representedObject = account
      if matches.count > 1 && index < matches.count {
        menu.lastItem?.image = NSImage(systemSymbolName: "star", accessibilityDescription: "Suggested")
      }
    }
    if matches.count == 1 { menu.selectItem(at: 1) }
    select_account()
    timeout = after(45) { [weak self] in self?.dismiss() }
  }

  private var selected_account: PairingAccount? {
    menu.selectedItem?.representedObject as? PairingAccount
  }

  @objc private func select_account() {
    suggestion.isHidden = selected_account?.suggests(offered?.host ?? "") != true
    confirm.isEnabled = preview == nil && selected_account != nil
  }

  @objc private func pair_and_fill() {
    guard preview == nil, let field = offered, let account = selected_account else { return }
    dismiss()
    controller.perform_auth(.site(account.slot, field.host, .pair_and_fill(account)), offered: field)
  }

  @objc private func dismiss() {
    preview?("Suggestion dismissed. Refocus the code field to try again.")
    dismissed = offered
    hide()
  }

  func hide() {
    cancel_refresh()
    panel.orderOut(nil)
    if !action.isEnabled {
      progress.stopAnimation(nil)
      icon.isHidden = false
      close.isHidden = false
      action.isEnabled = true
    }
    if panel.contentView === picker {
      timeout?.cancel()
      menu.menu?.cancelTracking()
      menu.removeAllItems()
      heading.stringValue = ""
      panel.setContentSize(Self.compact_size)
      panel.contentView = compact
    }
    if let hotkey { UnregisterEventHotKey(hotkey) }
    hotkey = nil
    offered = nil
    slots = []
  }
}
