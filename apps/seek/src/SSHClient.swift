import CryptoKit
import Darwin
import Foundation

// Only fixed executables receive data over pipes. No passwords in arguments, environment or diagnostics.
struct AuthProcess {
  static var executable: String { Bundle.main.executableURL!.resolvingSymlinksInPath().path }
  static let home = FileManager.default.homeDirectoryForCurrentUser.path

  static func make(_ program: String, _ arguments: [String]) -> Process {
    let child = Process()
    child.executableURL = URL(fileURLWithPath: program)
    child.arguments = arguments
    child.environment = ["PATH": "/usr/bin:/bin", "LC_ALL": "C", "HOME": home]
    child.standardInput = FileHandle.nullDevice
    child.standardOutput = FileHandle.nullDevice
    child.standardError = FileHandle.nullDevice
    return child
  }

  static func run(_ child: Process, input: Data? = nil, failure: String, relay_status: Bool = false) throws -> Data {
    let output = Pipe()
    child.standardOutput = output
    if relay_status { child.standardError = output }
    let source = input.map { _ in Pipe() }
    if let source { child.standardInput = source }
    do {
      try child.run()
      if let input, let source {
        try source.fileHandleForWriting.write(contentsOf: input)
        try source.fileHandleForWriting.close()
      }
      let data = try output.fileHandleForReading.readToEnd() ?? Data()
      child.waitUntilExit()
      guard child.terminationStatus == 0 else {
        if relay_status, let message = String(data: data, encoding: .utf8), message.hasPrefix("Seek: ") {
          throw AuthError(String(message.dropFirst(6)).trimmingCharacters(in: .newlines))
        }
        throw AuthError(failure)
      }
      return data
    } catch let error as AuthError { throw error } catch {
      if child.isRunning { child.terminate() }
      throw AuthError(failure)
    }
  }

  // Only the one-shot child detaches from the caller's terminal. Only status text leaves it.
  static func session(_ arguments: [String], profile: SSHProfile, perform: () throws -> String) throws -> String {
    // Both processes resolve the alias. Stop if the target changed before the worker started.
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    let fingerprint = Data(SHA256.hash(data: try encoder.encode(profile)))
    if ProcessInfo.processInfo.environment["SEEK_SSH_SESSION"] == "1" {
      guard try FileHandle.standardInput.readToEnd() == fingerprint else {
        throw AuthError("SSH target changed while starting the request")
      }
      return try with_terminal(perform)
    }
    let child = make(executable, ["ssh"] + arguments)
    child.environment?["SEEK_SSH_SESSION"] = "1"
    let result = try run(child, input: fingerprint, failure: "SSH request failed", relay_status: true)
    return String(decoding: result, as: UTF8.self).trimmingCharacters(in: .newlines)
  }

  private static func with_terminal(_ operation: () throws -> String) throws -> String {
    let failure = AuthError("Cannot create isolated 1Password terminal")
    var master: Int32 = -1, slave: Int32 = -1
    guard openpty(&master, &slave, nil, nil, nil) == 0 else { throw failure }
    defer {
      // Closing our own terminal sends SIGHUP to this session leader. The one-shot
      // worker still needs to return its result to the panel or CLI.
      signal(SIGHUP, SIG_IGN)
      close(slave)
      close(master)
    }
    if getpgrp() == getpid() && setpgid(0, getpgid(getppid())) != 0 { throw failure }
    guard fcntl(master, F_SETFD, FD_CLOEXEC) == 0, fcntl(slave, F_SETFD, FD_CLOEXEC) == 0,
      setsid() != -1, ioctl(slave, TIOCSCTTY, 0) == 0
    else { throw failure }
    return try operation()
  }
}

struct LoginReference {
  let account: String
  let item: String
  let password: String

  init(_ mapping: String) throws {
    let fields = mapping.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ", maxSplits: 1)
    let invalid = AuthError("Expected ACCOUNT VAULT/ITEM or ACCOUNT VAULT/ITEM/SECTION/FIELD")
    func valid(_ text: Substring, extra: String) -> Bool {
      text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || extra.contains($0)) }
    }
    guard fields.count == 2, valid(fields[0], extra: ".-"), valid(fields[1], extra: " ._-/") else { throw invalid }
    let parts = fields[1].split(separator: "/", omittingEmptySubsequences: false)
    guard [2, 4].contains(parts.count), parts.allSatisfy({ !$0.trimmingCharacters(in: .whitespaces).isEmpty })
    else { throw invalid }
    account = String(fields[0])
    item = parts.prefix(2).joined(separator: "/")
    password = parts.count == 2 ? item + "/password" : String(fields[1])
  }

  func read(verify: Bool) throws -> Data {
    let args = ["--account", account, "--cache=false"]
    let command = verify ? ["inject"] : ["read", "--no-newline", "op://\(password)"]
    let template = "{{ op://\(password)?attribute=type }}\n{{ op://\(item)/one-time password?attribute=otp }}"
    return try AuthProcess.run(
      AuthProcess.make("/opt/homebrew/bin/op", args + command), input: verify ? Data(template.utf8) : nil,
      failure: "1Password read failed. Check approval, app integration and the selected fields.")
  }

  static func valid_password(_ data: Data) -> Bool {
    guard !data.isEmpty, data.count <= 1000, let text = String(data: data, encoding: .utf8) else { return false }
    return text.rangeOfCharacter(from: .controlCharacters) == nil
  }

  static func compare(_ result: Data, token: Token, received: UInt64) throws {
    var lines = String(decoding: result, as: UTF8.self)
    if lines.last == "\n" || lines.last == "\r\n" { lines.removeLast() }
    let fields = lines.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
    guard fields.count == 2, fields[0].uppercased() == "CONCEALED" else {
      throw AuthError("Expected a concealed password and one code")
    }
    let code = Data(fields[1].utf8)
    guard token.code(step: received / 30) == code || token.code(step: (received > 2 ? received - 2 : 0) / 30) == code
    else { throw AuthError("Seek and 1Password disagree on the OTP") }
  }
}

struct SSHClient {
  let vault: AuthVault
  let ssh_directory: String
  let profiles: [SSHProfile]

  func verify(_ profile: SSHProfile) throws -> String {
    let data = try LoginReference(profile.login).read(verify: true)
    // Timestamp before Keychain approval, which can take longer than the code's lifetime.
    let received = epoch_seconds()
    try LoginReference.compare(data, token: vault.token(profile), received: received)
    return "\(profile.name): password field found and Seek OTP matches 1Password"
  }

  func with_login(_ profile: SSHProfile, _ work: (Data, Renewal) throws -> String) throws -> String {
    var password = try LoginReference(profile.login).read(verify: false)
    defer { password.resetBytes(in: 0..<password.count) }
    guard LoginReference.valid_password(password) else { throw AuthError("Invalid or multiline 1Password field") }
    return try work(password, Renewal(directory: vault.directory, token: vault.token(profile)))
  }

  struct Config {
    let alias: String
    private let settings: [String: String]
    let user: String
    let host: String
    var gateway: String? { settings["proxyjump"] }

    init(_ alias: String, profile: SSHProfile) throws {
      let data = try AuthProcess.run(
        AuthProcess.make("/usr/bin/ssh", ["-G", alias]), failure: "Cannot resolve \(alias)")
      try self.init(alias: alias, text: String(decoding: data, as: UTF8.self), profile: profile)
    }

    init(alias: String, text: String, profile: SSHProfile) throws {
      self.alias = alias
      var options: [String: String] = [:]
      for line in text.split(separator: "\n") {
        let pair = line.split(separator: " ", maxSplits: 1)
        if pair.count == 2, options[String(pair[0])] == nil { options[String(pair[0])] = String(pair[1]) }
      }
      settings = options
      guard let user = options["user"], let host = options["hostname"], profile.allows(host),
        user.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) })
      else { throw AuthError("Invalid SSH user or hostname for \(alias)") }
      self.user = user
      self.host = host
      switch profile.access {
      case .certificate(let identity, _):
        guard try get("identityfile") == "~/.ssh/" + identity, try get("identitiesonly") == "yes"
        else { throw AuthError("Check \(alias) IdentityFile and IdentitiesOnly") }
      case .master(let port, _, let gateway, _):
        guard try get("port") == String(port), try get("controlpath").hasPrefix("/")
        else { throw AuthError("Unexpected SSH port or control path for \(alias)") }
        if options["proxycommand"] != nil || self.gateway != (alias == gateway ? nil : gateway) {
          throw AuthError("Unexpected SSH gateway for \(alias)")
        }
      }
    }

    func get(_ name: String) throws -> String {
      guard let value = settings[name] else { throw AuthError("Missing SSH setting \(name)") }
      return value
    }

    func same_destination(as other: Config) -> Bool {
      (host, user, gateway, settings["port"]) == (other.host, other.user, other.gateway, other.settings["port"])
    }

    func connected() throws -> Bool {
      let process = AuthProcess.make(
        "/usr/bin/ssh", ["-F", "/dev/null", "-S", try get("controlpath"), "-O", "check", host])
      let output = Pipe()
      process.standardError = output
      try process.run()
      let message = String(decoding: try output.fileHandleForReading.readToEnd() ?? Data(), as: UTF8.self)
      process.waitUntilExit()
      if process.terminationStatus == 0 { return true }
      if message.contains("Control socket connect")
        && (message.contains("No such file or directory") || message.contains("Connection refused"))
      {
        return false
      }
      throw AuthError("Cannot check \(alias) control socket. Check SSH configuration and permissions.")
    }
  }

  // Validate all routes before trusting a live socket, including an already connected gateway.
  struct Masters {
    private var configs: [String: Config] = [:]

    init(_ profiles: [SSHProfile], resolve: (String, SSHProfile) throws -> Config = Config.init) throws {
      var sockets: [String: Config] = [:]
      for profile in profiles {
        guard case .master = profile.access else { continue }
        for alias in profile.aliases {
          let config = try resolve(alias, profile)
          let path = try config.get("controlpath")
          if let other = sockets.updateValue(config, forKey: path), !config.same_destination(as: other) {
            throw AuthError("Conflicting SSH control path for \(alias) and \(other.alias)")
          }
          configs[alias] = config
        }
      }
    }

    subscript(alias: String) -> Config {
      get throws {
        guard let config = configs[alias] else { throw AuthError("Unknown SSH master") }
        return config
      }
    }
  }

  func status(json: Bool) throws -> String {
    var states: [(String, String)] = []
    let masters = try Masters(profiles)
    for profile in profiles {
      switch profile.access {
      case .certificate(let identity, _):
        let keys = SSHCertificate(identity: identity)
        let valid = try keys.valid(ssh_directory, user: Config(profile.name, profile: profile).user)
        states.append((profile.name, valid ? "certificate valid" : "renewal needed"))
      case .master:
        for host in profile.aliases {
          states.append((host, try masters[host].connected() ? "master up" : "master down"))
        }
      }
    }
    if json {
      let data = try JSONSerialization.data(
        withJSONObject: Dictionary(uniqueKeysWithValues: states), options: [.sortedKeys])
      return String(decoding: data, as: UTF8.self)
    }
    return states.map { "\($0): \($1)" }.joined(separator: "\n")
  }

  func ensure(_ profile: SSHProfile, target: String, force: Bool = false) throws -> String {
    switch profile.access {
    case .certificate(let identity, let endpoint):
      return try certificate(profile, keys: SSHCertificate(identity: identity), endpoint: endpoint, force: force)
    case .master:
      let masters = try Masters(profiles)
      let missing = try profile.missing_masters(target) { try masters[$0].connected() }
      if missing.isEmpty { return "\(target): already connected" }
      return try with_login(profile) { password, renewal in
        for alias in missing {
          let config = try masters[alias]
          if try config.connected() { continue }
          if let gateway = config.gateway, try !masters[gateway].connected() {
            throw AuthError("SSH gateway unavailable")
          }
          try start(config, password: password, renewal: renewal)
        }
        return "\(target): connected"
      }
    }
  }
}
