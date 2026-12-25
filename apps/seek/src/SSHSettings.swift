import AppKit

// The form holds a draft only. Updating an unrelated launcher preference never commits a draft.
final class SSHSettings: NSObject, NSTextFieldDelegate {
  unowned let controller: Controller
  let view = NSView()
  let picker = NSPopUpButton()
  let method = NSPopUpButton()
  let name = NSTextField(), login = NSTextField(), issuer = NSTextField(), domain = NSTextField()
  let hosts = NSTextField(), gateway = NSTextField(), extra = NSTextField(), port = NSTextField()
  let identity = NSTextField(), endpoint = NSTextField(), account = NSTextField()
  let note = small_note()
  lazy var add = NSButton(title: "Add Target", target: self, action: #selector(new_target))
  lazy var remove = NSButton(title: "Remove", target: self, action: #selector(remove_target))
  lazy var save = NSButton(title: "Save Target", target: self, action: #selector(save_target))
  lazy var revert = NSButton(title: "Reload", target: self, action: #selector(reload))
  private var grid: NSGridView!
  private var baseline: [SSHProfile] = []
  private var selected: Int?
  private(set) var dirty = false

  init(_ controller: Controller) {
    self.controller = controller
    super.init()
    picker.target = self
    picker.action = #selector(select_target)
    method.addItems(withTitles: ["SSH master", "SSH certificate"])
    method.target = self
    method.action = #selector(change_method)
    let header = NSStackView(views: [picker, add, remove])
    let buttons = NSStackView(views: [revert, save])
    let rows = [
      ("Name", name, "research"), ("1Password", login, "Research"),
      ("Account", account, "Optional 1Password sign-in address, else all are searched"),
      ("OTP issuer", issuer, "Issuer from the authenticator"), ("Domain", domain, "example.org"),
      ("Hosts", hosts, "gpu, cpu"), ("Gateway", gateway, "Optional jump alias"),
      ("Extra aliases", extra, "Optional, excluded from the group"), ("Port", port, "22"),
      ("Identity", identity, "Key filename under ~/.ssh"), ("Endpoint", endpoint, "https://ca.example.org/issue"),
    ]
    var cells: [[NSView]] = [
      [NSTextField(labelWithString: "Target"), header], [NSTextField(labelWithString: "Access"), method],
    ]
    for (title, field, hint) in rows {
      field.placeholderString = hint
      field.delegate = self
      field.widthAnchor.constraint(equalToConstant: 390).isActive = true
      field.cell?.isScrollable = true
      cells.append([NSTextField(labelWithString: title), field])
    }
    note.widthAnchor.constraint(equalToConstant: 390).isActive = true
    cells += [[NSGridCell.emptyContentView, note], [NSGridCell.emptyContentView, buttons]]
    grid = NSGridView(views: cells)
    grid.column(at: 0).xPlacement = .trailing
    grid.column(at: 1).xPlacement = .leading
    grid.rowAlignment = .firstBaseline
    grid.rowSpacing = 9
    grid.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(grid)
    NSLayoutConstraint.activate([
      grid.centerXAnchor.constraint(equalTo: view.centerXAnchor),
      grid.topAnchor.constraint(equalTo: view.topAnchor, constant: 18),
      picker.widthAnchor.constraint(equalToConstant: 190),
    ])
  }

  func refresh(force: Bool = false) {
    if !force && dirty { return update(dirty: true) }
    let old_name = selected.map { baseline[$0].name }
    baseline = controller.config.ssh
    picker.removeAllItems()
    picker.addItems(withTitles: baseline.map(\.name))
    if let old_name, picker.item(withTitle: old_name) != nil { picker.selectItem(withTitle: old_name) }
    if baseline.isEmpty { picker.addItem(withTitle: "New target") }
    select_target()
  }

  @objc func select_target() {
    selected = baseline.indices.contains(picker.indexOfSelectedItem) ? picker.indexOfSelectedItem : nil
    let target = selected.map { baseline[$0] }
    name.stringValue = target?.name ?? ""
    login.stringValue = target?.login ?? ""
    account.stringValue = target?.account ?? ""
    issuer.stringValue = target?.issuer ?? ""
    domain.stringValue = target?.domain ?? ""
    for field in [hosts, gateway, extra, identity, endpoint] { field.stringValue = "" }
    port.stringValue = "22"
    switch target?.access {
    case .master(let number, let aliases, let jump, let others):
      method.selectItem(at: 0)
      port.stringValue = String(number)
      hosts.stringValue = aliases.joined(separator: ", ")
      gateway.stringValue = jump ?? ""
      extra.stringValue = others?.joined(separator: ", ") ?? ""
    case .certificate(let key, let url):
      method.selectItem(at: 1)
      identity.stringValue = key
      endpoint.stringValue = url
    case nil: method.selectItem(at: 0)
    }
    update(dirty: false)
  }

  @objc func new_target() {
    picker.addItem(withTitle: "New target")
    picker.selectItem(at: baseline.count)
    select_target()
    update(dirty: true)
    view.window?.makeFirstResponder(name)
  }

  @objc func change_method() { update(dirty: true) }
  func controlTextDidChange(_ notification: Notification) { update(dirty: true) }

  private func update(dirty: Bool) {
    self.dirty = dirty
    let master = method.indexOfSelectedItem == 0
    for row in 7...10 { grid.row(at: row).isHidden = !master }
    for row in 11...12 { grid.row(at: row).isHidden = master }
    picker.isEnabled = !dirty && !baseline.isEmpty
    add.isEnabled = !dirty && !baseline.isEmpty
    remove.isEnabled = !dirty && selected != nil
    save.isEnabled = dirty && baseline == controller.config.ssh && controller.config_error == nil
    note.textColor = .secondaryLabelColor
    note.stringValue = "Enter the name of the 1Password login. Never enter a password or OTP key."
    if dirty && baseline != controller.config.ssh { warn("Targets changed on disk. Reload before saving this draft.") }
  }

  private func warn(_ text: String) {
    note.stringValue = text
    note.textColor = .systemRed
  }

  @objc func reload() {
    controller.reload_config()
    if controller.config_error == nil { refresh(force: true) }
  }

  @objc func save_target() {
    func value(_ field: NSTextField) -> String { field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) }
    func optional(_ field: NSTextField) -> String? { value(field).isEmpty ? nil : value(field) }
    func list(_ field: NSTextField) -> [String] {
      value(field).split { $0 == "," || $0.isWhitespace }.map(String.init)
    }
    let access: SSHProfile.Access
    if method.indexOfSelectedItem == 0 {
      guard let number = UInt16(value(port)), number > 0 else { return warn("Use a port from 1 to 65535.") }
      let others = list(extra)
      access = .master(
        port: number, hosts: list(hosts), gateway: optional(gateway), extra: others.isEmpty ? nil : others)
    } else {
      access = .certificate(identity: value(identity), endpoint: value(endpoint))
    }
    let target = SSHProfile(
      name: value(name), login: value(login), account: optional(account), issuer: value(issuer),
      domain: value(domain), access: access)
    var targets = baseline
    if let selected { targets[selected] = target } else { targets.append(target) }
    commit(targets, select: target.name)
  }

  @objc func remove_target() {
    guard let selected else { return }
    let snapshot = baseline
    let alert = NSAlert()
    alert.messageText = "Remove \(baseline[selected].name) from Seek?"
    alert.informativeText = "The 1Password login, OTP and SSH keys will be kept."
    alert.addButton(withTitle: "Cancel")
    alert.addButton(withTitle: "Remove")
    guard alert.runModal() == .alertSecondButtonReturn else { return }
    remove_confirmed(selected, from: snapshot)
  }

  func remove_confirmed(_ index: Int, from snapshot: [SSHProfile]) {
    guard snapshot == baseline else { return warn("Targets changed. Confirm the removal again.") }
    var targets = snapshot
    targets.remove(at: index)
    commit(targets, select: nil)
  }

  private func commit(_ targets: [SSHProfile], select name: String?) {
    guard baseline == controller.config.ssh else { return warn("Targets changed on disk. Reload before saving.") }
    let previous = baseline
    do {
      try controller.save_config { $0.ssh = targets }
      refresh(force: true)
      if let name { picker.selectItem(withTitle: name); select_target() }
      // A stored login only opens for the exact profile it was approved for.
      for profile in previous where !targets.contains(profile) { try AuthVault.local.forget_login(profile) }
    } catch { warn(auth_message(error)) }
  }
}
