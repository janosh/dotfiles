import AppKit
import UserNotifications

enum AuthCommand: Equatable {
  case status(json: Bool), connect(SSHProfile, String), renew(SSHProfile), verify(SSHProfile)
  case allow(SSHProfile), forget(SSHProfile)
  case list, check, audit(String), import_file(String), site(Int, String, SiteAction)

  static let usage = """
    \(find_usage)
    seek ssh status [--json]
    seek ssh <profile-or-alias>
    seek ssh renew <certificate-profile>
    seek ssh verify <profile>
    seek ssh allow|forget <profile>
    seek otp list | check
    seek otp import|audit <export-file>
    seek otp bind|fill <token-number> <exact-hostname>
    """

  init?(_ args: [String], profiles: [SSHProfile]) {
    guard args.count >= 2 else { return nil }
    switch (args[0], args[1], args.count) {
    case ("ssh", "status", 2): self = .status(json: false)
    case ("ssh", "status", 3) where args[2] == "--json": self = .status(json: true)
    case ("ssh", let name, 2):
      guard let profile = profiles.first(where: { $0.name == name || $0.aliases.contains(name) })
      else { return nil }
      self = .connect(profile, name)
    case ("ssh", let action, 3):
      guard let profile = profiles.first(where: { $0.name == args[2] }) else { return nil }
      switch (action, profile.access) {
      case ("verify", _): self = .verify(profile)
      case ("allow", _): self = .allow(profile)
      case ("forget", _): self = .forget(profile)
      case ("renew", .certificate): self = .renew(profile)
      default: return nil
      }
    case ("otp", "list", 2): self = .list
    case ("otp", "check", 2): self = .check
    case ("otp", "audit", 3): self = .audit(args[2])
    case ("otp", "import", 3): self = .import_file(args[2])
    case ("otp", "bind", 4), ("otp", "fill", 4):
      guard let slot = Int(args[2]), slot > 0, String(slot) == args[2], valid_hostname(args[3]) else {
        return nil
      }
      self = .site(slot, args[3], args[1] == "bind" ? .bind : .fill)
    default: return nil
    }
  }

  static func panel(_ query: String, profiles: [SSHProfile]) -> AuthCommand? {
    let words = query.split(maxSplits: 4, whereSeparator: \.isWhitespace).map(String.init)
    if words == ["ssh"] { return .status(json: false) }
    if words == ["otp"] { return .list }
    guard let command = AuthCommand(words, profiles: profiles) else { return nil }
    switch command {
    case .audit, .import_file, .site(_, _, .bind), .status(true): return nil
    default: return command
    }
  }

  var answer: Answer {
    let subtitle =
      self == .status(json: false)
      ? "↩ check local sessions" : shell_host == nil ? "↩ run in Seek" : "↩ open a shell in Rio"
    return Answer(
      title: title, subtitle: subtitle, copy: "", open: nil,
      symbol: "lock.shield", outranks_files: true, auth: self)
  }

  // Where the panel opens a shell once connected, nil for a group of hosts.
  var shell_host: String? {
    guard case .connect(let profile, let name) = self, profile.aliases.contains(name) else { return nil }
    return name
  }

  var title: String {
    switch self {
    case .status: return "Check SSH access"
    case .connect(_, let name): return (shell_host == nil ? "Ensure SSH access to " : "Connect to ") + name
    case .renew(let profile): return "Replace the \(profile.name) certificate"
    case .verify(let profile): return "Verify \(profile.name) with 1Password"
    case .allow(let profile): return "Allow unattended \(profile.name) logins"
    case .forget(let profile): return "Require approval for \(profile.name) logins"
    case .list: return "Show authenticator accounts"
    case .check: return "Verify the encrypted authenticator"
    case .audit: return "Compare the export with the vault"
    case .import_file: return "Import authenticator accounts"
    case .site(let slot, let host, let action): return "\(action == .fill ? "Fill" : "Pair") token \(slot) on \(host)"
    }
  }

  func run(profiles: [SSHProfile], offered: BraveField? = nil) async throws -> String {
    let vault = AuthVault.local
    let ssh = SSHClient(
      vault: vault, ssh_directory: AuthProcess.home + "/.ssh", profiles: profiles, notify: notify_dropped)
    switch self {
    case .status(let json): return try ssh.status(json: json)
    case .connect(let profile, let alias):
      return try AuthProcess.session([alias], profile: profile) { try ssh.ensure(profile, target: alias) }
    case .renew(let profile):
      return try AuthProcess.session(["renew", profile.name], profile: profile) {
        try ssh.ensure(profile, target: profile.name, force: true)
      }
    case .verify(let profile):
      return try AuthProcess.session(["verify", profile.name], profile: profile) { try ssh.verify(profile) }
    case .allow(let profile):
      // Ask in the process that stores the login: a caller can set the worker's environment itself.
      if AuthProcess.is_worker {
        try await authorize(
          "let anything running as you log in to \(profile.name) (\(profile.domain)) without approval")
      }
      return try AuthProcess.session(["allow", profile.name], profile: profile) { try ssh.allow(profile) }
    case .forget(let profile):
      try vault.forget_login(profile)
      return "\(profile.name): logins need 1Password approval"
    case .list: return try await vault.inspect(list: true)
    case .check: return try await vault.inspect(list: false)
    case .audit(let path): return try await vault.inspect(list: false, original: path)
    case .import_file(let path): return "Imported and verified \(try vault.import_file(path)) tokens"
    case .site(let slot, let host, let action):
      return try await vault.website(slot: slot, host: host, action: action, offered: offered)
    }
  }
}

// A running Rio takes no command, so this starts another.
func open_shell(on host: String) async throws {
  guard let rio = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.raphaelamorim.rio") else {
    throw AuthError("Rio is not installed")
  }
  let configuration = NSWorkspace.OpenConfiguration()
  configuration.arguments = ["-e", "/usr/bin/ssh", host]
  configuration.createsNewApplicationInstance = true
  do { try await NSWorkspace.shared.openApplication(at: rio, configuration: configuration) } catch {
    throw AuthError("Cannot open Rio: \(error.localizedDescription)")
  }
}

// The worker is Seek's own executable, so macOS shows this as coming from Seek. Returns why it could not.
func notify_dropped(_ profile: SSHProfile) -> String? {
  let content = UNMutableNotificationContent()
  content.title = "\(profile.name) refused Seek's login"
  content.body = "Agents can no longer log in. Check the password, then run seek ssh allow \(profile.name)."
  let done = DispatchSemaphore(value: 0)
  var failure: String? = "macOS did not answer"
  UNUserNotificationCenter.current().add(
    UNNotificationRequest(identifier: "dropped-\(profile.name)", content: content, trigger: nil)
  ) { error in
    failure = error?.localizedDescription
    done.signal()
  }
  _ = done.wait(timeout: .now() + 5)
  return failure
}

func auth_message(_ error: Error) -> String {
  (error as? AuthError)?.description ?? "Authentication operation failed. Check file permissions and access."
}

func run_auth_cli(_ args: [String]) -> Never {
  let command: AuthCommand
  let profiles: [SSHProfile]
  do {
    profiles = args.first == "otp" ? [] : try SeekConfig.read().ssh
    if args.count == 1 || args == ["ssh", "--help"] || args == ["otp", "--help"] {
      print(AuthCommand.usage)
      for profile in profiles {
        print("  " + profile.help + (AuthVault.local.has_login(profile) ? " [unattended]" : ""))
      }
      exit(0)
    }
    guard let parsed = AuthCommand(args, profiles: profiles) else { fail(AuthCommand.usage, status: 2) }
    command = parsed
  } catch { fail(auth_message(error)) }
  Task.detached {
    do {
      print(try await command.run(profiles: profiles))
      exit(0)
    } catch { fail(auth_message(error)) }
  }
  // Security and LocalAuthentication can require the calling application's main run loop.
  RunLoop.main.run()
  fail("Authentication interrupted")
}

extension Controller {
  func perform_auth(_ command: AuthCommand, offered: BraveField? = nil) {
    perform_auth(title: command.title, hide_panel: offered == nil) { [self] in
      if case .status = command, let config_error { throw AuthError(config_error) }
      let message = try await command.run(profiles: config.ssh, offered: offered)
      if case .site = command { return nil }
      if let host = command.shell_host {
        try await open_shell(on: host)
        return nil
      }
      return message
    }
  }

  func perform_auth(title: String, hide_panel: Bool = false, operation: @escaping @MainActor () async throws -> String?)
  {
    guard !auth_active else { NSSound.beep(); return }
    auth_active = true
    // Let Brave regain focus before the command captures its field.
    if hide_panel {
      hide()
      field.stringValue = ""
    }
    Task(priority: .userInitiated) { @MainActor in
      defer { auth_active = false }
      let result: String?
      do { result = try await operation() } catch { result = auth_message(error) }
      guard let result else { return }
      let alert = NSAlert()
      alert.messageText = title
      alert.informativeText = result
      NSApp.activate(ignoringOtherApps: true)
      alert.runModal()
    }
  }
}
