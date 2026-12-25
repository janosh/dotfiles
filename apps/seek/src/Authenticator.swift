import CryptoKit
import Darwin
import Foundation
import LocalAuthentication
import Security

// Errors cross the CLI/UI boundary. Keep command output, secrets and server messages out of them.
struct AuthError: Error, CustomStringConvertible {
  let description: String
  let rejected: Bool  // the server refused the login, so repeating it risks a lockout
  init(_ message: String, rejected: Bool = false) { (description, self.rejected) = (message, rejected) }
}

func authorize(_ reason: String) async throws {
  let context = LAContext()
  context.localizedFallbackTitle = ""
  do {
    guard try await context.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, localizedReason: reason)
    else { throw AuthError("Touch ID declined") }
  } catch { throw AuthError("Touch ID approval failed or was cancelled") }
}

func private_file(_ path: String, limit: Int = 1 << 20) throws -> Data {
  let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
  guard descriptor >= 0 else { throw AuthError("Cannot open \(URL(fileURLWithPath: path).lastPathComponent)") }
  let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
  var info = stat()
  guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
    info.st_mode & 0o077 == 0, (1...limit).contains(Int(info.st_size)),
    let data = try file.read(upToCount: limit + 1), data.count == info.st_size
  else { throw AuthError("Expected a nonempty, owner-only regular file") }
  return data
}

func save_private(_ data: Data, to path: String) throws {
  let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
  guard descriptor >= 0 else { throw AuthError("Cannot create private file. Existing files are never overwritten.") }
  let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
  do {
    try file.write(contentsOf: data)
    try file.synchronize()
    try file.close()
  } catch {
    unlink(path)
    throw AuthError("Failed to save private file")
  }
}

func valid_hostname(_ host: String) -> Bool {
  host.utf8.count <= 253 && host.contains(".")
    && host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { part in
      (1...63).contains(part.utf8.count) && part.first != "-" && part.last != "-"
        && part.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
    }
}

// === TOTP ===

struct Token {
  let slot: Int
  let label: String
  let issuer: String
  let key: SymmetricKey

  static func valid_issuer(_ value: String) -> Bool {
    value.utf8.count <= 256 && value.utf8.allSatisfy { (32...126).contains($0) }
  }

  init(_ uri: String, slot: Int = 1) throws {
    self.slot = slot
    let prefix = "otpauth://totp/"
    let parts = uri.dropFirst(prefix.count).split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
    guard uri.hasPrefix(prefix), parts.count == 2, (1...256).contains(parts[0].utf8.count),
      parts[0].utf8.allSatisfy({ (32...126).contains($0) })
    else { throw AuthError("Expected a TOTP URI") }
    label = String(parts[0])
    var seed: String?
    var name: String?
    var seen = Set<Substring>()
    for parameter in parts[1].split(separator: "&", omittingEmptySubsequences: false) {
      let pair = parameter.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
      guard pair.count == 2, seen.insert(pair[0]).inserted else {
        throw AuthError("Invalid or repeated TOTP parameter")
      }
      let value = String(pair[1])
      switch pair[0] {
      case "secret": seed = value
      case "issuer" where Self.valid_issuer(value):
        name = value
      case "algorithm" where value.uppercased() == "SHA1", "digits" where value == "6", "period" where value == "30":
        break
      default: throw AuthError("Expected SHA1, six digits and a 30-second period")
      }
    }
    guard let seed else { throw AuthError("Missing TOTP key") }
    key = try Self.decode(seed)
    issuer = name ?? ""
  }

  static func decode(_ seed: String) throws -> SymmetricKey {
    let invalid = AuthError("Invalid Base32 key")
    var bytes = Data()
    defer { bytes.resetBytes(in: 0..<bytes.count) }
    var buffer = 0, bits = 0, symbols = 0, padding = 0
    for byte in seed.replacingOccurrences(of: "%3D", with: "=", options: .caseInsensitive).utf8 {
      let digit: Int
      switch byte {
      case 32, 45: continue
      case 61: padding += 1; continue
      case 65...90: digit = Int(byte) - 65
      case 97...122: digit = Int(byte) - 97
      case 50...55: digit = Int(byte) - 24
      default: throw invalid
      }
      guard padding == 0 else { throw invalid }
      symbols += 1
      buffer = (buffer << 5) | digit
      bits += 5
      if bits >= 8 {
        bits -= 8
        bytes.append(UInt8(buffer >> bits))
        buffer &= (1 << bits) - 1
      }
    }
    guard bytes.count >= 10, bits < 5, buffer == 0, padding == 0 || padding == (8 - symbols % 8) % 8
    else { throw invalid }
    return SymmetricKey(data: bytes)
  }

  func code(step: UInt64) -> Data {
    let message = withUnsafeBytes(of: step.bigEndian) { Data($0) }
    let digest = HMAC<Insecure.SHA1>.authenticationCode(for: message, using: key)
    let number = digest.withUnsafeBytes { bytes in
      let offset = Int(bytes[19] & 15)
      return UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) & 0x7fff_ffff
    }
    return Data(String(format: "%06u", number % 1_000_000).utf8)
  }

  static func parse(_ data: Data) throws -> [Token] {
    guard let text = String(data: data, encoding: .utf8) else { throw AuthError("Expected a UTF-8 token export") }
    let lines = text.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n")
    guard !lines.isEmpty else { throw AuthError("Empty token export") }
    return try lines.enumerated().map { index, line in
      do { return try Token(String(line), slot: index + 1) } catch {
        throw AuthError("Invalid or unsupported token at entry \(index + 1)")
      }
    }
  }

  static func unique(_ issuer: String, in tokens: [Token]) throws -> Token {
    let matches = tokens.filter { $0.issuer.lowercased() == issuer.lowercased() }
    guard matches.count == 1 else { throw AuthError("Expected exactly one matching OTP token") }
    return matches[0]
  }
}

func epoch_seconds() -> UInt64 { UInt64(Date().timeIntervalSince1970) }

// Hold the advisory lock for the entire SSH renewal or browser fill. Only the time step is persisted.
final class Renewal {
  private let file: FileHandle
  let token: Token
  init(directory: String, token: Token) throws {
    self.token = token
    // Slot numbers belong to the immutable vault. A renamed or removed SSH profile cannot reset them.
    let path = "\(directory)/site-\(token.slot).counter"
    let descriptor = open(path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
    guard descriptor >= 0 else { throw AuthError("Cannot open renewal counter") }
    file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    var info = stat()
    guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
      info.st_mode & 0o077 == 0, flock(descriptor, LOCK_EX | LOCK_NB) == 0
    else { throw AuthError("Another renewal is active or the counter cannot be locked") }
  }

  static func delay(now: UInt64, last: UInt64?) throws -> UInt64 {
    let current = now / 30
    if let last, last > current { throw AuthError("Clock moved backwards since last OTP") }
    let remaining = 30 - now % 30
    return current == last || remaining <= 6 ? remaining : 0
  }

  func issue() throws -> Data {
    try file.seek(toOffset: 0)
    let previous = try file.read(upToCount: 9) ?? Data()
    guard previous.isEmpty || previous.count == 8 else { throw AuthError("Invalid renewal counter") }
    let last =
      previous.isEmpty ? nil : previous.withUnsafeBytes { UInt64(bigEndian: $0.loadUnaligned(as: UInt64.self)) }
    while true {
      let now = epoch_seconds()
      let wait = try Self.delay(now: now, last: last)
      if wait == 0 {
        try file.seek(toOffset: 0)
        try file.write(contentsOf: withUnsafeBytes(of: (now / 30).bigEndian) { Data($0) })
        try file.synchronize()
        return token.code(step: now / 30)
      }
      Thread.sleep(forTimeInterval: Double(wait))
    }
  }
}

// === Authenticated encrypted storage ===

struct AuthVault {
  let directory: String
  var path: String { directory + "/authenticator.enc" }

  func token(_ profile: SSHProfile) throws -> Token {
    try Token.unique(profile.issuer, in: Token.parse(unlock().1))
  }

  // This service and the 32-byte ASCII identifier are part of the on-disk vault format.
  static func keychain_item(_ id: String) -> [CFString: Any] {
    [kSecClass: kSecClassGenericPassword, kSecAttrService: "cluster-login local authenticator", kSecAttrAccount: id]
  }

  static func generate_key() throws -> SecKey {
    let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeySizeInBits: 256]
    guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, nil) else {
      throw AuthError("Cannot create vault key")
    }
    return key
  }

  static func seal(_ data: Data, key: SecKey) throws -> Data {
    guard let public_key = SecKeyCopyPublicKey(key),
      let sealed = SecKeyCreateEncryptedData(public_key, .eciesEncryptionCofactorX963SHA256AESGCM, data as CFData, nil)
    else { throw AuthError("Cannot encrypt vault data") }
    return sealed as Data
  }

  static func open(_ sealed: Data, key: SecKey) throws -> Data {
    guard let data = SecKeyCreateDecryptedData(key, .eciesEncryptionCofactorX963SHA256AESGCM, sealed as CFData, nil)
    else { throw AuthError("Cannot authenticate encrypted data") }
    return data as Data
  }

  func unlock(_ pending: String? = nil) throws -> (SecKey, Data) {
    let data = try private_file(pending ?? path)
    guard data.count > 32, let id = String(data: data.prefix(32), encoding: .ascii), id.allSatisfy(\.isHexDigit)
    else { throw AuthError("Invalid authenticator vault") }
    var query = Self.keychain_item(id)
    query[kSecReturnData] = true
    var raw: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &raw)
    let attributes: [CFString: Any] = [
      kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeyClass: kSecAttrKeyClassPrivate,
    ]
    guard status == errSecSuccess, let bytes = raw as? Data,
      let key = SecKeyCreateWithData(bytes as CFData, attributes as CFDictionary, nil)
    else { throw AuthError("Cannot unlock the local Keychain item (OSStatus \(status))") }
    return (key, try Self.open(data.dropFirst(32), key: key))
  }

  // === Logins for unattended SSH ===

  func login_path(_ profile: SSHProfile) -> String { directory + "/login-\(profile.name).enc" }

  func has_login(_ profile: SSHProfile) -> Bool { FileManager.default.fileExists(atPath: login_path(profile)) }

  // The fingerprint ties a password to the profile its owner approved, so that editing config.json
  // cannot redirect it. It does not cover ~/.ssh/config or known_hosts.
  func login(_ profile: SSHProfile, key: SecKey) throws -> Data? {
    guard has_login(profile) else { return nil }
    var clear = try Self.open(private_file(login_path(profile)), key: key)
    defer { clear.resetBytes(in: 0..<clear.count) }
    let fingerprint = try profile.fingerprint()
    guard clear.starts(with: fingerprint) else {
      throw AuthError(
        "The \(profile.name) target changed. Run seek ssh allow \(profile.name) to approve it again, "
          + "or seek ssh forget \(profile.name) to use 1Password.")
    }
    return Data(clear.dropFirst(fingerprint.count))
  }

  func save_login(_ password: Data, for profile: SSHProfile, key: SecKey) throws {
    var clear = try profile.fingerprint() + password
    defer { clear.resetBytes(in: 0..<clear.count) }
    let sealed = try Self.seal(clear, key: key)
    try forget_login(profile)
    try save_private(sealed, to: login_path(profile))
  }

  func forget_login(_ profile: SSHProfile) throws {
    guard unlink(login_path(profile)) == 0 || errno == ENOENT else {
      throw AuthError("Cannot delete the stored login")
    }
  }

  func login_log() throws -> FileHandle {
    let flags = O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC
    let descriptor = Darwin.open(directory + "/unattended.log", flags, 0o600)
    guard descriptor >= 0 else { throw AuthError("Cannot open the log of unattended logins") }
    return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
  }

  func import_file(_ source: String) throws -> Int {
    let clear = try private_file(source, limit: (1 << 20) - 256)
    let count = try Token.parse(clear).count
    guard !FileManager.default.fileExists(atPath: path) else { throw AuthError("A vault already exists") }
    let key = try Self.generate_key()
    let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    let pending = directory + "/.\(id).pending"
    try FileManager.default.createDirectory(
      atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try save_private(Data(id.utf8) + Self.seal(clear, key: key), to: pending)
    defer { unlink(pending) }
    var item = Self.keychain_item(id)
    guard let raw = SecKeyCopyExternalRepresentation(key, nil) else { throw AuthError("Cannot save vault key") }
    item[kSecValueData] = raw
    let status = SecItemAdd(item as CFDictionary, nil)
    guard status == errSecSuccess else { throw AuthError("Cannot create Keychain item (OSStatus \(status))") }
    do {
      try publish(pending, expected: clear) { try unlock(pending).1 }
    } catch {
      guard SecItemDelete(Self.keychain_item(id) as CFDictionary) == errSecSuccess else {
        throw AuthError("Import failed and the new Keychain item could not be removed. Keep the export.")
      }
      throw error
    }
    return count
  }

  func publish(_ pending: String, expected: Data, verify: () throws -> Data) throws {
    guard try verify() == expected else { throw AuthError("Vault verification failed. Keep the export.") }
    guard link(pending, path) == 0 else { throw AuthError("Cannot publish vault. Keep the export.") }
  }

  func inspect(list: Bool, original: String? = nil) async throws -> String {
    try await authorize(
      list ? "show authenticator account names in Seek" : "verify the encrypted authenticator in Seek")
    let (_, clear) = try unlock()
    if let original, try private_file(original) != clear { throw AuthError("Vault and export differ") }
    let tokens = try Token.parse(clear)
    if list {
      return tokens.enumerated().map { "\($0.offset + 1)  \($0.element.issuer)  \($0.element.label)" }.joined(
        separator: "\n")
    }
    let step = epoch_seconds() / 30
    for token in tokens {
      guard token.code(step: step).count == 6 else { throw AuthError("Failed to generate a six-digit code") }
    }
    return "Verified \(tokens.count) encrypted tokens" + (original == nil ? "" : " against the original export")
  }
}
