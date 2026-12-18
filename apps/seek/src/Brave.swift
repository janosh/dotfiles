import AppKit
import ApplicationServices
import CryptoKit

struct BraveField {
  static let executable = "/Applications/Brave Browser.app/Contents/MacOS/Brave Browser"
  let element: AXUIElement
  let page: AXUIElement
  let host: String

  static func hostname(_ url: String) -> String? {
    guard url.hasPrefix("https://") else { return nil }
    let host = String(url.dropFirst(8).prefix { !"/?#".contains($0) })
    return valid_hostname(host) ? host : nil
  }

  private static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
    return value
  }

  static func focused() throws -> BraveField {
    guard let field = try current() else {
      throw AuthError("Focus a single editable code field on a top-level HTTPS page in Brave")
    }
    return field
  }

  private static func current() throws -> BraveField? {
    guard AXIsProcessTrusted() else { throw AuthError("Brave fill requires macOS Accessibility permission") }
    func child(_ element: AXUIElement, _ name: String) -> AXUIElement? {
      guard let value = attribute(element, name), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
      return .some(value as! AXUIElement)
    }
    guard let field = child(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute) else { return nil }
    var pid: pid_t = 0
    var editable = DarwinBoolean(false)
    guard AXUIElementGetPid(field, &pid) == .success, let app = NSRunningApplication(processIdentifier: pid),
      app.isActive, app.executableURL?.path == executable,
      attribute(field, kAXRoleAttribute) as? String == kAXTextFieldRole,
      AXUIElementIsAttributeSettable(field, kAXValueAttribute as CFString, &editable) == .success, editable.boolValue
    else { return nil }
    var parent = field
    var result: BraveField?
    for _ in 0..<64 {
      guard let ancestor = child(parent, kAXParentAttribute),
        let role = attribute(ancestor, kAXRoleAttribute) as? String
      else { return nil }
      parent = ancestor
      if role == "AXWebArea" {
        let address = attribute(parent, kAXURLAttribute)
        guard result == nil, let url = (address as? URL)?.absoluteString ?? (address as? String),
          let host = hostname(url)
        else { throw AuthError("Refusing a frame or unexpected website") }
        result = BraveField(element: field, page: parent, host: host)
      }
      if role == kAXWindowRole { return result }
      if role == kAXApplicationRole { break }
    }
    return nil
  }

  // Never query AXValue. Use only labels and field identifiers, even on a paired page.
  static func looks_like_otp(_ labels: [String]) -> Bool {
    let text = labels.joined(separator: " ").lowercased()
      .split(whereSeparator: { !$0.isLetter && !$0.isNumber }).joined(separator: " ")
      .replacingOccurrences(of: #"\bone ?time password\b"#, with: "otp", options: .regularExpression)
    func matches(_ pattern: String) -> Bool { text.range(of: pattern, options: .regularExpression) != nil }
    guard
      !matches(
        #"\b(recovery|backup|postal|zip|coupon|promo|cvv|cvc|card|captcha|username|password|email address|phone number|[1-9] of [1-9]|digit [1-9]|otp(?: code)? [0-9](?! digit))\b"#
      )
    else { return false }
    return matches(
      #"\b((t?otp|2fa|mfa)(code|input|token)?|one ?time (code|passcode|pin)|(verification|authentication|authenticator|security|login|two factor|two step|6 digit|six digit) (code|passcode|token)|bestätigungscode|einmalpasswort|sicherheitscode)\b"#
    )
  }

  var is_otp: Bool {
    let names = [kAXTitleAttribute, kAXDescriptionAttribute, kAXPlaceholderValueAttribute, "AXDOMIdentifier"]
    return Self.looks_like_otp(names.compactMap { Self.attribute(element, $0) as? String })
  }

  var frame: CGRect? {
    func rect(_ item: AXUIElement) -> CGRect? {
      var origin = CGPoint.zero
      var size = CGSize.zero
      guard let position = Self.attribute(item, kAXPositionAttribute), CFGetTypeID(position) == AXValueGetTypeID(),
        let dimensions = Self.attribute(item, kAXSizeAttribute), CFGetTypeID(dimensions) == AXValueGetTypeID(),
        AXValueGetValue(position as! AXValue, .cgPoint, &origin),
        AXValueGetValue(dimensions as! AXValue, .cgSize, &size), size.width > 0, size.height > 0
      else { return nil }
      return CGRect(origin: origin, size: size)
    }
    guard let field = rect(element), let bounds = rect(page), bounds.contains(CGPoint(x: field.midX, y: field.midY))
    else { return nil }
    return field
  }

  func same(as other: BraveField) -> Bool {
    host == other.host && CFEqual(element, other.element) && CFEqual(page, other.page)
  }

  // Only an overlay offer requires a recognized label and a visible anchor.
  @discardableResult
  func validate(_ current: BraveField, require_otp: Bool) throws -> CGRect? {
    let changed = AuthError("The focused Brave field changed")
    guard same(as: current) else { throw changed }
    guard require_otp else { return nil }
    guard current.is_otp, let frame = current.frame else { throw changed }
    return frame
  }

  // Keychain, Touch ID and hiding Seek's panel can return before macOS restores keyboard focus.
  // A different editable field, a frame or a permission error must fail immediately.
  static func refocused(timeout: Duration, read: () throws -> BraveField? = current) async throws -> BraveField? {
    let deadline = ContinuousClock.now + timeout
    repeat {
      try Task.checkCancellation()
      if let field = try read() { return field }
      if ContinuousClock.now >= deadline { return nil }
      try await Task.sleep(for: .milliseconds(100))
    } while true
  }

  @discardableResult
  func wait_after_approval(
    require_otp: Bool = true, timeout: Duration = .seconds(6), read: () throws -> BraveField? = BraveField.current
  ) async throws -> CGRect? {
    guard let field = try await Self.refocused(timeout: timeout, read: read) else {
      throw AuthError("Brave did not regain focus after approval. Refocus the original code field and try again.")
    }
    return try validate(field, require_otp: require_otp)
  }

  func fill(_ code: Data, require_otp: Bool) throws {
    try validate(Self.focused(), require_otp: require_otp)
    let value = String(decoding: code, as: UTF8.self)
    guard AXUIElementSetAttributeValue(element, kAXValueAttribute as CFString, value as CFString) == .success
    else { throw AuthError("Brave rejected the field update") }
  }
}

// Only names and slot numbers live in the chooser. Never retain a Token or a vault key here.
struct PairingAccount: Equatable {
  let slot: Int
  let issuer: String
  let label: String

  private func display(_ raw: String) -> String {
    guard let decoded = raw.removingPercentEncoding,
      decoded.unicodeScalars.allSatisfy({
        !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0)
      })
    else { return raw }
    return decoded.trimmingCharacters(in: .whitespaces)
  }

  var title: String {
    let name = display(issuer)
    let account = display(label)
    let prefix = name.isEmpty || account.hasPrefix(name + ":") || account == name ? "" : name + " · "
    return "\(slot)   \(prefix)\(account)"
  }

  // This is a ranking hint only. Never match a username, email domain, arbitrary subdomain or substring.
  func suggests(_ host: String) -> Bool {
    guard valid_hostname(host) else { return false }
    let name = (issuer.isEmpty ? String(display(label).prefix { $0 != ":" }) : display(issuer)).lowercased()
    if name == host { return true }
    let parts = host.split(separator: ".")
    let brand = parts[parts.count - 2]
    guard brand.count >= 3, !["com", "org", "net", "gov", "edu", "www"].contains(brand),
      !brand.hasPrefix("xn--"), brand.contains(where: \.isLetter)
    else { return false }
    return name == brand || name == parts.suffix(2).joined(separator: ".")
  }
}

extension Token {
  var account: PairingAccount { PairingAccount(slot: slot, issuer: issuer, label: label) }
}

enum SiteAction: Equatable {
  case bind, fill, pair_and_fill(PairingAccount)
}

struct SiteBinding {
  let slot: Int
  let host: String
  static func filename(_ slot: Int) -> String { "site-\(slot).enc" }
  var description: String { "token \(slot) on https://\(host)" }
  private var data: Data { Data(description.utf8) }
  // The digest is only a discovery hint. The encrypted binding always authorizes the fill.
  var hint: Data { Data(SHA256.hash(data: data)) }

  func seal(key: SecKey) throws -> Data { try hint + AuthVault.seal(data, key: key) }

  func verify(_ bytes: Data, key: SecKey) throws {
    let hint = self.hint
    guard bytes.starts(with: hint), try AuthVault.open(bytes.dropFirst(hint.count), key: key) == data else {
      throw AuthError("Site does not match the saved binding")
    }
  }

  // Persist the owner's approved pairing before a possible wait for the next code.
  func pair_and_fill(path: String, key: SecKey, fill: () throws -> Void) throws {
    try save_private(seal(key: key), to: path)
    do { try fill() } catch {
      let reason = (error as? AuthError)?.description ?? "Brave could not be filled."
      throw AuthError("Pairing saved. \(reason) Refocus the code field to retry.")
    }
  }
}

extension AuthVault {
  static let local = AuthVault(directory: AuthProcess.home + "/.config/seek/auth")

  func unpaired(_ tokens: [Token]) throws -> [PairingAccount] {
    let files = Set(try FileManager.default.contentsOfDirectory(atPath: directory))
    return tokens.filter { !files.contains(SiteBinding.filename($0.slot)) }.map(\.account)
  }

  func pairing_accounts(for field: BraveField) async throws -> ([PairingAccount], CGRect) {
    // Prompt for the displayed host immediately. Do the AX walk after both system prompts
    // and before disclosing names. Pair & Fill performs its own fresh checks and approval.
    try await authorize("show unpaired authenticator accounts for https://\(field.host) in Seek")
    let accounts = try unpaired(Token.parse(unlock().1))
    guard !accounts.isEmpty else { throw AuthError("All tokens are already paired.") }
    guard let frame = try await field.wait_after_approval() else {
      throw AuthError("The original code field is no longer visible")
    }
    return (accounts, frame)
  }

  func suggestions(for host: String) throws -> [Int] {
    guard valid_hostname(host) else { return [] }
    let files = try FileManager.default.contentsOfDirectory(atPath: directory)
    return try files.compactMap { name -> Int? in
      guard let slot = Int(name.dropFirst(5).dropLast(4)), slot > 0, name == SiteBinding.filename(slot)
      else { return nil }
      let bytes = try private_file(directory + "/" + name, limit: 1024)
      let hint = SiteBinding(slot: slot, host: host).hint
      return bytes.count > hint.count && bytes.starts(with: hint) ? slot : nil
    }.sorted()
  }

  func website(slot: Int, host: String, action: SiteAction, offered: BraveField? = nil) async throws -> String {
    guard slot > 0, valid_hostname(host) else {
      throw AuthError("Expected a token number and exact lowercase host")
    }
    let path = directory + "/" + SiteBinding.filename(slot)
    let pairing = SiteBinding(slot: slot, host: host)
    let exists = FileManager.default.fileExists(atPath: path)
    if action != .fill && exists { throw AuthError("This token already has a site binding") }
    if action == .fill && !exists { throw AuthError("No site binding. Ask the owner to pair this token.") }
    let field = action == .bind ? nil : try await BraveField.refocused(timeout: .seconds(1)) ?? BraveField.focused()
    if let field {
      guard field.host == host else { throw AuthError("The focused Brave site changed") }
      try offered?.validate(field, require_otp: true)
    }
    let reason: String
    switch action {
    case .bind: reason = "allow future approved fills of \(pairing.description)"
    case .fill: reason = "fill the focused Brave field with \(pairing.description)"
    case .pair_and_fill(let account):
      guard offered != nil, account.slot == slot else { throw AuthError("Missing or invalid pairing selection") }
      reason = "pair and fill \(pairing.description) and allow future approved fills"
    }
    try await authorize(reason)
    let (key, clear) = try unlock()
    let tokens = try Token.parse(clear)
    guard slot <= tokens.count else { throw AuthError("Unknown token") }
    guard let field else {
      try save_private(pairing.seal(key: key), to: path)
      return "Bound \(pairing.description)"
    }
    let token = tokens[slot - 1]
    if case .pair_and_fill(let account) = action {
      guard account == token.account else { throw AuthError("The selected account changed") }
    } else {
      try pairing.verify(private_file(path, limit: 1024), key: key)
    }
    try await field.wait_after_approval(require_otp: offered != nil)
    func fill() throws {
      let renewal = try Renewal(directory: directory, token: token)
      try withExtendedLifetime(renewal) {
        try field.fill(renewal.issue(), require_otp: offered != nil)
      }
    }
    if case .pair_and_fill = action {
      try pairing.pair_and_fill(path: path, key: key, fill: fill)
    } else {
      try fill()
    }
    return "Filled \(pairing.description)"
  }
}
