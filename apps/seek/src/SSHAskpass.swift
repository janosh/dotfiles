import Darwin
import Foundation

// OpenSSH invokes this executable once per prompt. Stdin is a private socket inherited from the
// parent. The answer goes straight into OpenSSH's stdout pipe, never into the command's output.
struct SSHAskpass {
  var sent_password = false
  var sent_code = false

  mutating func wants_code(_ prompt: String, login: String) throws -> Bool {
    let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
    let is_password = ["\(login)'s password:", "(\(login)) Password:"].contains(text)
    let is_code = ["(\(login)) Your OTP:", "(\(login)) OTP:"].contains(text)
    if is_password && !sent_password {
      sent_password = true
      return false
    }
    if is_code && !sent_code {
      sent_code = true
      return true
    }
    // OpenSSH limits prompts per method, so after a refusal the next method asks again.
    throw AuthError(
      "Unexpected or repeated SSH prompt. Stopped without retrying.", rejected: is_password || is_code)
  }

  func failure(_ messages: String) -> AuthError {
    let refusals = ["Permission denied (", "Too many authentication failures"]
    let denied = sent_password && refusals.contains(where: messages.contains)
    if sent_code { return AuthError("SSH failed after requesting an OTP", rejected: denied) }
    if !sent_password {
      return AuthError("SSH exited before requesting credentials. Check gateway, host key and askpass.")
    }
    if messages.contains("Authenticated using \"password\" with partial success.") {
      return AuthError("SSH accepted the password but stopped before requesting an OTP")
    }
    if denied {
      return AuthError("SSH denied password authentication before requesting an OTP", rejected: true)
    }
    return AuthError("SSH failed after the password and before any OTP request")
  }

  static func send(_ data: Data, to file: FileHandle) throws {
    guard !data.isEmpty, let count = UInt16(exactly: data.count) else { throw AuthError("Invalid SSH message length") }
    try file.write(contentsOf: withUnsafeBytes(of: count.bigEndian) { Data($0) })
    try file.write(contentsOf: data)
  }

  static func receive(_ file: FileHandle) throws -> Data {
    func exact(_ count: Int) throws -> Data {
      var data = Data()
      while data.count < count {
        guard let chunk = try file.read(upToCount: count - data.count), !chunk.isEmpty else {
          throw AuthError("SSH channel closed")
        }
        data.append(chunk)
      }
      return data
    }
    let size = try exact(2).withUnsafeBytes { Int(UInt16(bigEndian: $0.loadUnaligned(as: UInt16.self))) }
    return try exact(size)
  }

  static func reply(_ args: [String]) throws {
    guard args.count == 1, ProcessInfo.processInfo.environment["SSH_ASKPASS_PROMPT"] == nil else {
      throw AuthError("Unexpected SSH confirmation")
    }
    try send(Data(args[0].utf8), to: .standardInput)
    var answer = try receive(.standardInput)
    defer { answer.resetBytes(in: 0..<answer.count) }
    try FileHandle.standardOutput.write(contentsOf: answer)
  }

  mutating func respond(
    to child: Process, channel: FileHandle, diagnostics: FileHandle,
    login: String, password: Data, renewal: Renewal
  ) throws {
    let deadline = ProcessInfo.processInfo.systemUptime + 90
    var buffer = [UInt8](repeating: 0, count: 4096)
    var messages = Data()
    guard fcntl(diagnostics.fileDescriptor, F_SETFL, O_NONBLOCK) == 0 else { throw AuthError("Cannot monitor SSH") }
    var timeout = timeval(tv_sec: 2, tv_usec: 0)
    guard
      setsockopt(channel.fileDescriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0
    else { throw AuthError("Cannot time out SSH prompts") }
    while ProcessInfo.processInfo.systemUptime < deadline {
      let running = child.isRunning
      // The background master may keep stderr open. Never wait for EOF or relay its contents.
      for _ in 0..<8 {
        let count = read(diagnostics.fileDescriptor, &buffer, buffer.count)
        if count <= 0 { break }
        messages.append(contentsOf: buffer.prefix(count))
        if messages.count > 32768 { messages.removeFirst(messages.count - 32768) }
      }
      if !running {
        guard child.terminationStatus == 0 else { throw failure(String(decoding: messages, as: UTF8.self)) }
        return
      }
      var descriptor = pollfd(fd: channel.fileDescriptor, events: Int16(POLLIN), revents: 0)
      let ready = poll(&descriptor, 1, 150)
      if ready < 0 && errno != EINTR { throw AuthError("Cannot read SSH prompt") }
      if ready <= 0 { continue }
      if descriptor.revents & Int16(POLLHUP) != 0 { usleep(20000); continue }
      let prompt = String(decoding: try Self.receive(channel), as: UTF8.self)
      var reply = try wants_code(prompt, login: login) ? renewal.issue() : password
      defer { reply.resetBytes(in: 0..<reply.count) }
      try Self.send(reply, to: channel)
    }
    throw AuthError("SSH login timed out")
  }
}

extension SSHClient {
  func start(_ config: Config, password: Data, renewal: Renewal) throws {
    let alias = config.alias
    let control = try config.get("controlpath")
    var arguments = [
      "-F", "/dev/null", "-p", try config.get("port"), "-fN", "-S", control, "-oControlMaster=auto",
      "-oControlPersist=\(try config.get("controlpersist"))",
      "-oServerAliveInterval=60", "-oLogLevel=VERBOSE", "-oStrictHostKeyChecking=yes", "-oConnectTimeout=15",
      "-oNumberOfPasswordPrompts=1", "-oPreferredAuthentications=keyboard-interactive,password",
    ]
    if let gateway = config.gateway {
      arguments.append("-oProxyCommand=/usr/bin/ssh -oBatchMode=yes -oStrictHostKeyChecking=yes -W %h:%p \(gateway)")
    }
    let child = AuthProcess.make("/usr/bin/ssh", arguments + ["-l", config.user, config.host])
    child.environment?["SSH_ASKPASS"] = AuthProcess.executable
    child.environment?["SSH_ASKPASS_REQUIRE"] = "force"
    child.environment?["SEEK_SSH_ASKPASS"] = "1"
    var pair = [Int32](repeating: -1, count: 2)
    guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { throw AuthError("Cannot open private SSH channel") }
    let parent = FileHandle(fileDescriptor: pair[0], closeOnDealloc: true)
    let input = FileHandle(fileDescriptor: pair[1], closeOnDealloc: true)
    let diagnostics = Pipe()
    child.standardInput = input
    child.standardError = diagnostics
    try child.run()
    do {
      try input.close()
      var prompts = SSHAskpass()
      try prompts.respond(
        to: child, channel: parent, diagnostics: diagnostics.fileHandleForReading,
        login: "\(config.user)@\(config.host)", password: password, renewal: renewal)
    } catch {
      if child.isRunning { child.terminate(); child.waitUntilExit() }
      guard let error = error as? AuthError else { throw error }
      throw AuthError("\(alias): \(error)", rejected: error.rejected)
    }
    guard try config.connected() else { throw AuthError("\(alias) failed to establish an SSH master") }
  }
}
