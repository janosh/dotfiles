import Darwin
import Foundation

struct SSHCertificate {
  let identity: String
  var key_files: [String] { [identity, identity + ".pub", identity + "-cert.pub"] }

  static func curl_input(user: String, password: Data, code: Data) -> Data {
    var data = Data("user = \"\(user):".utf8)
    for byte in password {
      if byte == 34 || byte == 92 { data.append(92) }
      data.append(byte)
    }
    data.append(code)
    data.append(contentsOf: [34, 10])
    return data
  }

  private func keygen(_ arguments: [String]) throws -> Data {
    let child = AuthProcess.make("/usr/bin/ssh-keygen", arguments)
    child.environment?["TZ"] = "UTC"
    return try AuthProcess.run(child, failure: "Invalid SSH key or certificate")
  }

  struct Revision: Equatable {
    let inode: ino_t
    let seconds: Int
    let nanoseconds: Int
  }

  func snapshot(_ directory: String) throws -> [Revision] {
    var versions: [Revision] = []
    for name in key_files {
      var info = stat()
      if lstat(directory + "/" + name, &info) == 0 {
        guard info.st_mode & S_IFMT == S_IFREG else { throw AuthError("Refusing non-regular SSH key file") }
        let changed = info.st_ctimespec
        versions.append(Revision(inode: info.st_ino, seconds: changed.tv_sec, nanoseconds: changed.tv_nsec))
      } else if errno != ENOENT {
        throw AuthError("Cannot check SSH keys")
      }
    }
    guard versions.isEmpty || versions.count == key_files.count else { throw AuthError("Incomplete SSH key set") }
    return versions
  }

  // nil without a key set. The certificate may have expired.
  func validity(_ directory: String, user: String) throws -> DateInterval? {
    guard try !snapshot(directory).isEmpty else { return nil }
    let invalid = AuthError("Mismatched or invalid SSH key, certificate or principal")
    let path = directory + "/" + identity
    // Derive from the private file explicitly. A matching .pub and certificate alone are insufficient.
    let derived = try keygen(["-y", "-P", "", "-f", path])
    let saved = try Data(contentsOf: URL(fileURLWithPath: path + ".pub"))
    func public_key(_ data: Data) -> [Substring] {
      Array(String(decoding: data, as: UTF8.self).split(whereSeparator: \.isWhitespace).prefix(2))
    }
    let fingerprint = String(decoding: try keygen(["-lf", path + ".pub"]), as: UTF8.self)
    let info = String(decoding: try keygen(["-Lf", path + "-cert.pub"]), as: UTF8.self)
    // Match whole fields. A key ID can contain "user certificate" or "Principals: user".
    let lines = info.split(separator: "\n").dropFirst().map { $0.drop(while: \.isWhitespace) }
    let principals = lines.drop(while: { !$0.hasPrefix("Principals:") }).dropFirst()
    guard public_key(derived) == public_key(saved),
      let hash = fingerprint.split(separator: " ").dropFirst().first,
      lines.first?.hasPrefix("Type: ") == true, lines.first?.hasSuffix(" user certificate") == true,
      lines.dropFirst().first?.split(separator: " ").last == hash,
      let dates = lines.first(where: { $0.hasPrefix("Valid: ") }),
      principals.prefix(while: { !$0.hasPrefix("Critical Options:") }).contains(Substring(user))
    else { throw invalid }
    let parts = dates.split(whereSeparator: \.isWhitespace)
    guard parts.count == 5, parts[1] == "from", parts[3] == "to" else { throw invalid }
    let format = DateFormatter()
    format.locale = Locale(identifier: "en_US_POSIX")
    format.timeZone = TimeZone(secondsFromGMT: 0)
    format.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
    guard let start = format.date(from: String(parts[2])), let end = format.date(from: String(parts[4])),
      start <= Date(), start <= end
    else { throw invalid }
    return DateInterval(start: start, end: end)
  }

  // Renew in the last twelfth of the lifetime (2 h of 24 h), so that access outlasts work about to start.
  static func renewal_due(_ validity: DateInterval?, now: Date = Date()) -> Bool {
    guard let validity else { return true }
    return validity.end.timeIntervalSince(now) < validity.duration / 12
  }

  static func status(_ validity: DateInterval?, now: Date = Date()) -> String {
    guard let validity, now < validity.end else { return "renewal needed" }
    let format = DateFormatter()
    format.locale = Locale(identifier: "en_US_POSIX")
    format.dateFormat = "yyyy-MM-dd HH:mm"
    let state = renewal_due(validity, now: now) ? "renewal due, certificate valid" : "certificate valid"
    return "\(state) until \(format.string(from: validity.end))"
  }

  // Hard links keep the old set available until every staged file is in place.
  func publish(_ stage: String, to directory: String, replacing previous: [Revision]) throws {
    let prior = !previous.isEmpty
    var installed: [String] = []
    do {
      guard try snapshot(directory) == previous else {
        throw AuthError("SSH keys changed during renewal. Existing keys preserved.")
      }
      if prior {
        for name in key_files {
          guard link(directory + "/" + name, stage + "/old-" + name) == 0 else {
            throw AuthError("Cannot preserve old SSH key")
          }
        }
      }
      for name in key_files {
        guard rename(stage + "/" + name, directory + "/" + name) == 0 else {
          throw AuthError("Cannot install SSH key")
        }
        installed.append(name)
      }
    } catch {
      for name in installed {
        let path = directory + "/" + name
        let result = prior ? rename(stage + "/old-" + name, path) : unlink(path)
        if result != 0 { throw AuthError("Rollback failed. Inspect \(stage)") }
      }
      try FileManager.default.removeItem(atPath: stage)
      throw error
    }
    try FileManager.default.removeItem(atPath: stage)
  }

  func install(_ response: Data, in directory: String, user: String, replacing previous: [Revision]) throws {
    let invalid = AuthError("SSH certificate service did not return a key and certificate")
    guard
      let kind = ["RSA", "OPENSSH"].first(where: { response.starts(with: "-----BEGIN \($0) PRIVATE KEY-----\n".utf8) }),
      let boundary = response.range(of: Data("-----END \(kind) PRIVATE KEY-----\n".utf8))?.upperBound,
      let certificate = String(data: response[boundary...], encoding: .utf8)?.trimmingCharacters(
        in: .whitespacesAndNewlines),
      !certificate.contains(where: \.isNewline),
      certificate.split(separator: " ").first?.hasSuffix("-cert-v01@openssh.com") == true
    else { throw invalid }
    let stage = directory + "/.seek-" + UUID().uuidString
    guard mkdir(stage, 0o700) == 0 else { throw AuthError("Cannot create SSH staging directory") }
    do {
      let path = stage + "/" + identity
      try save_private(response.prefix(boundary), to: path)
      try save_private(keygen(["-y", "-P", "", "-f", path]), to: path + ".pub")
      try save_private(Data((certificate + "\n").utf8), to: path + "-cert.pub")
      guard let validity = try validity(stage, user: user), Date() < validity.end else {
        throw AuthError("SSH certificate service returned an expired certificate")
      }
    } catch {
      try FileManager.default.removeItem(atPath: stage)
      throw error
    }
    try publish(stage, to: directory, replacing: previous)
  }

  static func failure(_ errors: String) -> AuthError {
    let denied = ["401", "403"].contains { errors.contains("returned error: \($0)") }
    return AuthError(
      denied ? "SSH certificate service refused the login" : "SSH certificate service request failed",
      rejected: denied)
  }
}

extension SSHClient {
  func certificate(_ profile: SSHProfile, keys: SSHCertificate, endpoint: String, force: Bool) throws -> String {
    let user = try Config(profile.name, profile: profile).user
    // Validate even for a forced renewal. Never overwrite a partial or mismatched set.
    let previous = try keys.snapshot(ssh_directory)
    let validity = try keys.validity(ssh_directory, user: user)
    if !force && !SSHCertificate.renewal_due(validity) {
      return "\(profile.name): \(SSHCertificate.status(validity))"
    }
    let outcome = try with_login(profile) { password, renewal in
      let code = try renewal.issue()
      var input = SSHCertificate.curl_input(user: user, password: password, code: code)
      defer { input.resetBytes(in: 0..<input.count) }
      let request = AuthProcess.make(
        "/usr/bin/curl",
        [
          "-q", "--globoff", "--silent", "--show-error", "--fail", "--proto", "=https", "--connect-timeout", "15",
          "--max-time", "45", "--max-filesize", "65536", "--data", "", "--config", "-", endpoint,
        ])
      var response = try AuthProcess.run(
        request, input: input, failure: "Cannot run curl", explain: SSHCertificate.failure)
      defer { response.resetBytes(in: 0..<response.count) }
      try keys.install(response, in: ssh_directory, user: user, replacing: previous)
      return "certificate renewed"
    }
    return "\(profile.name): \(outcome)"
  }
}
