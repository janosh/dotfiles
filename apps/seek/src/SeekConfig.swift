import Carbon.HIToolbox
import Foundation

struct Hotkey: Codable, Equatable {
  let code: UInt32
  let modifiers: UInt32  // Carbon masks
  let label: String  // Naming a key code needs the layout it was typed on.

  var valid: Bool {
    code <= 127 && !label.isEmpty && modifiers & UInt32(cmdKey | controlKey | optionKey) != 0
      && modifiers & ~UInt32(cmdKey | controlKey | optionKey | shiftKey) == 0
  }
}

enum DrawerSide: String, Codable, CaseIterable { case right, left, off }

struct SeekConfig: Codable, Equatable {
  static let path = AuthProcess.home + "/.config/seek/config.json"
  var hotkey = Hotkey(code: UInt32(kVK_Space), modifiers: UInt32(cmdKey), label: "⌘Space")
  var editor = "dev.zed.Zed"
  var index_excludes: [String] = []
  var ssh: [SSHProfile] = []
  var drawer: DrawerSide?  // right if left out
  var drawer_hotkey: Hotkey?  // ⌃⌥⌘D if left out

  // Nil while the drawer is off, so that other apps get the keys.
  var active_drawer_hotkey: Hotkey? {
    if drawer == .off { return nil }
    return drawer_hotkey
      ?? Hotkey(code: UInt32(kVK_ANSI_D), modifiers: UInt32(controlKey | optionKey | cmdKey), label: "⌃⌥⌘D")
  }

  static func read(_ path: String = path) throws -> Self {
    try decode(private_file(path))
  }

  static func decode(_ data: Data) throws -> Self {
    let result: Self
    do { result = try JSONDecoder().decode(Self.self, from: data) } catch {
      throw AuthError("Invalid config.json. Check the JSON syntax and required fields.")
    }
    // Codable silently drops unknown keys. A misspelled gateway could turn a jump into a direct login.
    guard let supplied = try JSONSerialization.jsonObject(with: data) as? NSDictionary,
      supplied.isEqual(try JSONSerialization.jsonObject(with: JSONEncoder().encode(result)))
    else {
      throw AuthError("Unknown or null field in config.json")
    }
    guard result.hotkey.valid, result.drawer_hotkey?.valid != false else {
      throw AuthError("Invalid shortcut in config.json")
    }
    guard !result.editor.isEmpty, result.editor.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
      result.index_excludes.allSatisfy({
        !$0.isEmpty && $0 == $0.trimmingCharacters(in: .whitespaces) && !$0.contains(where: \.isNewline)
          && !$0.utf8.contains(0)
      })
    else { throw AuthError("Check the editor and exclusions in config.json") }
    try SSHProfile.validate(result.ssh)
    return result
  }

  func encoded() throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    return try encoder.encode(self) + Data([10])
  }

  // Never overwrite an unreadable file or edits made since the pane was loaded.
  func save(to path: String = path, replacing previous: Self? = nil) throws {
    let data = try encoded()
    guard data.count <= 1 << 20 else { throw AuthError("config.json exceeds 1 MiB") }
    _ = try Self.decode(data)
    let directory = (path as NSString).deletingLastPathComponent
    try FileManager.default.createDirectory(
      atPath: directory, withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    let temp = directory + "/.seek-" + UUID().uuidString
    try save_private(data, to: temp)
    defer { unlink(temp) }
    if let previous {
      guard try Self.read(path) == previous else {
        throw AuthError("config.json changed on disk. Reload before saving.")
      }
      guard rename(temp, path) == 0 else { throw AuthError("Cannot replace config.json") }
    } else {
      guard link(temp, path) == 0 else { throw AuthError("Cannot create config.json. Existing files are preserved.") }
    }
  }

  // Called during installation only. Reinstalling validates the user's file without rewriting it.
  static func initialize() throws {
    var info = stat()
    if lstat(path, &info) == 0 { _ = try read(); return }
    guard errno == ENOENT else { throw AuthError("Cannot inspect config.json") }
    try Self().save()
  }
}
