// Standalone Swift checks driven by test_seek.py. Only public vectors and disposable keys are used.
import ApplicationServices
import CryptoKit
import Darwin
import Foundation

@main
struct SeekAuthTests {
  static let seed = "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ"
  static let uri = "otpauth://totp/test?secret=" + seed

  static func check(_ condition: @autoclosure () throws -> Bool, line: UInt = #line) throws {
    guard try condition() else { fatalError("Check failed at line \(line)") }
  }

  static func reject<T>(_ operation: @autoclosure () throws -> T, line: UInt = #line) {
    do { _ = try operation() } catch {
      precondition(!String(describing: error).contains(seed))
      return
    }
    fatalError("Expected failure at line \(line)")
  }

  static func codes() throws {
    let token = try Token(uri + "&issuer=Research&algorithm=SHA1&digits=6&period=30")
    let examples: [(UInt64, String)] = [
      (0, "755224"), (29, "755224"), (30, "287082"), (59, "287082"), (1_111_111_109, "081804"),
      (1_111_111_111, "050471"), (1_234_567_890, "005924"), (2_000_000_000, "279037"), (20_000_000_000, "353130"),
    ]
    for (time, expected) in examples {
      try check(token.code(step: time / 30) == Data(expected.utf8))
    }
    try check(Token.decode(seed.lowercased()) == token.key)
    try check(Token.decode("GEZDGNBVGY3TQOJQ").bitCount == 80)
    try check(Token.decode("GEZD-GNBV GY3T-QOJQ-GEZD-GNBV-GY3T-QOJQ") == token.key)
    try check(Token.decode("GEZDGNBVGY3TQOJQGE%3D%3D%3D%3D%3D%3D") == SymmetricKey(data: Data("12345678901".utf8)))
    for bad in [
      "", "123456", "ABCDEFGH", "GEZDGNBVGY3TQOI", "GEZDGNBVGY3TQOJQG", "GEZDGNBVGY3TQOJQGF======",
      "GEZDGNBVGY3TQOJQGE==", "GEZDGNBVGY3TQOJQG=E=====", "GEZDGNBVGY3TQOJ0", "not-a-secret!",
    ] {
      reject(try Token.decode(bad))
    }
    let longest = String(repeating: "a", count: 256)
    try check(Token("otpauth://totp/\(longest)?secret=\(seed)&issuer=\(longest)").issuer == longest)
    reject(try Token("otpauth://hotp/test?secret=\(seed)"))
    for label in ["", longest + "a", "label\u{1B}"] {
      reject(try Token("otpauth://totp/\(label)?secret=\(seed)"))
    }
    for suffix in [
      "&algorithm=SHA256", "&digits=8", "&period=60", "&secret=EXTRA", "&secret=\(seed)",
      "&algorithm=SHA1&algorithm=SHA1", "&digits=6&digits=6", "&period=30&period=30",
      "&issuer=one&issuer=two", "&issuer=\u{1B}X", "&issuer=\(longest)a",
    ] {
      reject(try Token(uri + suffix))
    }
    let other = "otpauth://totp/second?secret=GEZDGNBVGY3TQOJQ&issuer=Compute"
    let export = Data("\(uri)&issuer=Research\r\n\(uri)\r\n\(other)\r\n".utf8)
    let tokens = try Token.parse(export)
    try check(tokens.map(\.slot) == [1, 2, 3])
    try check(tokens.map(\.issuer) == ["Research", "", "Compute"])
    let service = tokens[0].account
    for host in ["research.org", "accounts.research.gov", "auth.login.research.edu"] {
      try check(service.suggests(host))
    }
    for host in [
      "research.org.evil.test", "login-research.org", "research2.org", "research", "research.co.uk",
      "research.org:8443",
    ] {
      try check(!service.suggests(host))
    }
    let prefix = PairingAccount(slot: 2, issuer: "", label: "Research%3Aname%40example.org")
    try check(prefix.suggests("login.research.org") && !prefix.suggests("example.org"))
    try check(prefix.title.contains("Research:name@example.org"))
    try check(!PairingAccount(slot: 2, issuer: "Other", label: "Research:me").suggests("research.org"))
    try check(!PairingAccount(slot: 2, issuer: "", label: "alice@research.org").suggests("research.org"))
    try check(!PairingAccount(slot: 2, issuer: "Example%0A", label: "%E2%80%AE").title.contains("\n"))
    let exact = PairingAccount(slot: 2, issuer: "LOGIN.RESEARCH.ORG", label: "Primary")
    try check(exact.suggests("login.research.org") && !exact.suggests("test.research.org"))
    for (site, expected) in [("research", token), ("COMPUTE", try Token(other))] {
      try check(Token.unique(site, in: tokens).key == expected.key)
      reject(try Token.unique(site, in: tokens + tokens))
      reject(try Token.unique(site, in: []))
    }
    reject(try Token.parse(Data()))
    reject(try Token.parse(export + Data("bad".utf8)))
    for ending in ["", "\n", "\r\n"] {
      for now: UInt64 in [0, 29, 30, 31] {
        try LoginReference.compare(Data("CONCEALED\n755224\(ending)".utf8), token: token, received: now)
      }
    }
    let next = Data("CONCEALED\n287082".utf8)
    try LoginReference.compare(next, token: token, received: 30)
    reject(try LoginReference.compare(next, token: token, received: 0))
    reject(try LoginReference.compare(Data("CONCEALED\n755224".utf8), token: token, received: 32))
    for wrong in ["CONCEALED\n000000", "STRING\n755224", "CONCEALED\n755224\nextra", "CONCEALED\n755224\n\n"] {
      reject(try LoginReference.compare(Data(wrong.utf8), token: token, received: 0))
    }
    let waits: [(UInt64, UInt64?, UInt64)] = [
      (23, nil, 0), (24, nil, 6), (29, 0, 1), (30, 0, 0), (30, 1, 30), (31, 1, 29), (59, 1, 1),
    ]
    for (now, previous, delay) in waits { try check(Renewal.delay(now: now, last: previous) == delay) }
    reject(try Renewal.delay(now: 0, last: 1))
  }

  static func profiles() throws {
    let source = """
      {"hotkey":{"code":49,"modifiers":256,"label":"⌘Space"},"editor":"dev.example.Editor","index_excludes":[],"ssh":[
        {"name":"lab","login":"Lab login", "issuer":"Research", "domain":"lab.test",
          "access":{"master":{"port":2222,"gateway":"gate","hosts":["cpu","gpu"],"extra":["dev"]}}},
        {"name":"solo","login":"Solo login", "account":"home.example", "issuer":"Independent", "domain":"solo.test",
          "access":{"master":{"port":22,"hosts":["solo"]}}},
        {"name":"remote","login":"Remote login", "issuer":"Compute", "domain":"example.org",
          "access":{"certificate":{"identity":"key_one","endpoint":"https://ca.example.org/issue"}}}
      ]}
      """
    let config = try SeekConfig.decode(Data(source.utf8))
    let profiles = config.ssh
    let lab = profiles[0], solo = profiles[1], remote = profiles[2]
    try check(lab.aliases == ["gate", "cpu", "gpu", "dev"])
    try check(lab.missing_masters("lab") { $0 == "cpu" } == ["gate", "gpu"])
    try check(lab.missing_masters("dev") { _ in false } == ["gate", "dev"])
    try check(lab.missing_masters("gpu") { $0 == "gate" } == ["gpu"])
    try check(lab.missing_masters("gpu") { $0 == "gpu" }.isEmpty)
    try check(solo.missing_masters("solo") { _ in false } == ["solo"])
    reject(try lab.missing_masters("unknown") { _ in false })
    reject(try remote.missing_masters("remote") { _ in false })
    let host = "user test\nhostname cpu.lab.test\nport 2222\ncontrolpath /tmp/control\nproxyjump gate\n"
    try check(SSHClient.Config(alias: "cpu", text: host, profile: lab).user == "test")
    let direct = "user test\nhostname node.solo.test\nport 22\ncontrolpath /tmp/control\n"
    try check(SSHClient.Config(alias: "solo", text: direct, profile: solo).gateway == nil)
    reject(try SSHClient.Config(alias: "solo", text: direct + "proxyjump gate\n", profile: solo))
    reject(try SSHClient.Config(alias: "solo", text: direct + "proxycommand other\n", profile: solo))
    func resolve(_ duplicate: String?) throws -> SSHClient.Masters {
      try SSHClient.Masters(profiles) { alias, profile in
        let text = profile == solo ? direct : host.replacingOccurrences(of: "cpu.lab", with: alias + ".lab")
        let route = alias == "gate" ? text.replacingOccurrences(of: "proxyjump gate", with: "") : text
        let path = "/tmp/" + (alias == duplicate ? "cpu" : alias)
        let config = route.replacingOccurrences(of: "/tmp/control", with: path)
        return try SSHClient.Config(alias: alias, text: config, profile: profile)
      }
    }
    reject(try resolve("gpu"))
    reject(try resolve("solo"))
    let masters = try resolve(nil)
    for alias in lab.aliases + solo.aliases { try check(masters[alias].alias == alias) }
    reject(try masters["remote"])
    let absent = direct.replacingOccurrences(of: "/tmp/control", with: "/tmp/" + UUID().uuidString)
    try check(!SSHClient.Config(alias: "solo", text: absent, profile: solo).connected())
    reject(try SSHClient.Config(alias: "gate", text: host, profile: lab))
    let cert = "user test\nhostname login.example.org\nidentityfile ~/.ssh/key_one\nidentitiesonly yes\n"
    try check(SSHClient.Config(alias: "remote", text: cert, profile: remote).user == "test")
    for (profile, text, original, replacement) in [
      (lab, host, "cpu.lab.test", "evillab.test"), (lab, host, "2222", "22"),
      (lab, host, "/tmp", "relative"), (lab, host, "gate", "other"),
      (remote, cert, "key_one", "wrong"), (remote, cert, "yes", "no"),
    ] {
      let changed = text.replacingOccurrences(of: original, with: replacement)
      reject(try SSHClient.Config(alias: profile.aliases.last!, text: changed, profile: profile))
    }
    for (original, replacement) in [
      ("Lab login", "a/b"), ("home.example", "--config"), ("modifiers", "modified"), ("256", "0"),
      ("Research", "COMPUTE"), ("Research", "   "), ("Research", "bad\\nissuer"),
      ("Research", String(repeating: "a", count: 257)),
      ("[]", #"[" padded"]"#), ("[]", #"["bad\u0000path"]"#),
      ("[]", #"[],"drawer_hotkey":{"code":2,"modifiers":512,"label":"⇧D"}"#),  // would take ⇧D from typing
      ("dev", "cpu"), ("dev", "remote"), ("dev", "verify"),
      ("dev", "-option"), ("gateway", "gatewy"), (#""gate""#, #""gate;exit""#),
      ("2222", "0"), ("key_one", "../bad"),
      ("https://", "http://"), ("ca.example.org", "ca.example.org.evil.test"),
      ("ca.example.org", "user@ca.example.org"), ("master", "unknown"),
    ] {
      reject(try SeekConfig.decode(Data(source.replacingOccurrences(of: original, with: replacement).utf8)))
    }
    for (original, replacement) in [
      ("Lab login", "Other"), ("home.example", "work.example"), ("Research", "Physics"), ("2222", "2223"),
      (#""gate""#, #""jump""#), (#""gpu""#, #""tpu""#), (#"["dev"]"#, #"["dev2"]"#), ("lab.test", "lab2.test"),
      ("key_one", "key_two"), ("/issue", "/other"),
    ] {
      let edited = try SeekConfig.decode(Data(source.replacingOccurrences(of: original, with: replacement).utf8))
      let changed = try zip(edited.ssh, profiles).filter { try $0.fingerprint() != $1.fingerprint() }
      try check(changed.count == 1)
    }
    let collision = SSHProfile(
      name: "second", login: remote.login, issuer: "Another", domain: remote.domain,
      access: .certificate(identity: "key_one-cert", endpoint: "https://ca.example.org/issue"))
    reject(try SSHProfile.validate([remote, collision]))
  }

  static func storage(_ directory: String) throws {
    let path = directory + "/config.json"
    let original = SeekConfig()
    try original.save(to: path)
    var edited = original
    edited.index_excludes = ["~/Videos"]
    try edited.save(to: path, replacing: original)
    reject(try original.save(to: path, replacing: original))
    reject(try original.save(to: path))
    try check(SeekConfig.read(path) == edited)
    try check(chmod(path, 0o644) == 0)
    reject(try SeekConfig.read(path))
    reject(try original.save(to: path, replacing: edited))
    let key = try AuthVault.generate_key()
    let clear = Data(String(repeating: uri + "\r\n", count: 10).utf8)
    let sealed = try AuthVault.seal(clear, key: key)
    try check(sealed.range(of: Data(seed.utf8)) == nil)
    try check(AuthVault.open(sealed, key: key) == clear)
    reject(try AuthVault.open(sealed, key: AuthVault.generate_key()))
    for index in [0, sealed.count / 2, sealed.count - 1] {
      var modified = sealed
      modified[index] ^= 1
      reject(try AuthVault.open(modified, key: key))
    }
    let vault = AuthVault(directory: directory)
    let binding = SiteBinding(slot: 3, host: "login.example.org")
    let record = try binding.seal(key: key)
    try binding.verify(record, key: key)
    try check(!record.contains(Data(binding.host.utf8)))
    try save_private(record, to: directory + "/site-3.enc")
    let second = SiteBinding(slot: 1, host: binding.host)
    let destination = directory + "/site-1.enc"
    do {
      try second.pair_and_fill(path: destination, key: key) {
        try second.verify(private_file(destination), key: key)
        throw AuthError("Focus lost during the wait.")
      }
      fatalError("Fill failure was swallowed")
    } catch let error as AuthError {
      try check(error.description.contains("Pairing saved") && error.description.contains("Focus lost"))
    }
    try second.verify(private_file(destination), key: key)
    reject(try second.pair_and_fill(path: destination, key: key) { fatalError("Replaced a binding") })
    for name in ["site-01.enc", "site-+1.enc", "site-1.tmp", "copy-1.enc", "site-0.enc"] {
      try save_private(private_file(destination), to: directory + "/" + name)
    }
    try check(vault.unpaired(Token.parse(clear)).map(\.slot) == [2, 4, 5, 6, 7, 8, 9, 10])
    try check(vault.suggestions(for: binding.host) == [1, 3])
    try check(vault.suggestions(for: "sub.login.example.org").isEmpty)
    try check(vault.suggestions(for: "login.example.org.evil.test").isEmpty)
    let changed = SiteBinding(slot: 3, host: "other.example.org")
    reject(try changed.verify(changed.hint + record.dropFirst(binding.hint.count), key: key))
    reject(try second.verify(second.hint + record.dropFirst(binding.hint.count), key: key))
    reject(try binding.verify(record, key: AuthVault.generate_key()))
    func target(_ endpoint: String) -> SSHProfile {
      SSHProfile(
        name: "remote", login: "Remote", issuer: "Research", domain: "example.org",
        access: .certificate(identity: "remote", endpoint: "https://\(endpoint).example.org/"))
    }
    let profile = target("ca")
    let password = Data("dummy pässword".utf8)
    try check(!vault.has_login(profile) && vault.login(profile, key: key) == nil)
    try vault.save_login(Data("old".utf8), for: profile, key: key)
    try vault.save_login(password, for: profile, key: key)
    let login = try private_file(vault.login_path(profile))
    try check(login.range(of: password) == nil)
    try check(vault.login(profile, key: key) == password)
    reject(try vault.login(target("other"), key: key))
    reject(try vault.login(profile, key: AuthVault.generate_key()))
    var notified: [String] = []
    let client = SSHClient(vault: vault, ssh_directory: directory, profiles: [profile]) {
      notified.append($0.name)
      return "not allowed"
    }
    try check(client.unattended(profile) { "remote: connected" } == "remote: connected")
    // Only a refusal deletes the stored login, a network failure keeps it.
    for kept in [true, false] {
      do {
        _ = try client.unattended(profile) { throw AuthError("refused", rejected: !kept) }
        try check(false)
      } catch let error as AuthError {
        try check(kept ? error.description == "refused" : error.description.hasPrefix("refused. Deleted"))
        try check(error.description.contains("seek ssh allow remote. No notification: not allowed") == !kept)
      }
      try check(vault.has_login(profile) == kept && notified == (kept ? [] : ["remote"]))
    }
    try vault.forget_login(profile)  // already gone
    let log = String(decoding: try private_file(directory + "/unattended.log"), as: UTF8.self).split(separator: "\n")
    try check(log.count == 3 && log.allSatisfy { $0.contains(#/^\d{4}-\d\d-\d\dT\S+ remote: \S/#) })
    try check(log[0].hasSuffix(" remote: connected") && log[1].hasSuffix(" refused") && log[2].contains("Deleted"))
    let source = directory + "/source"
    try save_private(clear, to: source)
    let pending = directory + "/pending"
    try save_private(sealed, to: pending)
    reject(try vault.publish(pending, expected: clear) { Data() })
    try check(!FileManager.default.fileExists(atPath: vault.path))
    try vault.publish(pending, expected: clear) { try AuthVault.open(private_file(pending), key: key) }
    reject(try vault.publish(source, expected: clear) { clear })
    reject(try save_private(clear, to: vault.path))
    reject(try vault.import_file(source))
    try check(private_file(vault.path) == sealed)
    try check(private_file(source, limit: clear.count) == clear)
    reject(try private_file(source, limit: clear.count - 1))
    // The target must be valid so a permission error cannot mask a followed symlink.
    let link = directory + "/site-2.counter"
    try check(symlink(source, link) == 0)
    reject(try private_file(link))
    reject(try Renewal(directory: directory, token: Token(uri, slot: 2)))
    try check(chmod(source, 0o644) == 0)
    reject(try private_file(source))
    let tokens = try Token.parse(Data("\(uri)&issuer=Research\n\(uri)\n\(uri)&issuer=Other".utf8))
    let renewal = try Renewal(directory: directory, token: Token.unique("research", in: tokens))
    try withExtendedLifetime(renewal) {
      reject(try Renewal(directory: directory, token: tokens[0]))
      _ = try Renewal(directory: directory, token: tokens[2])
    }
    let counter = directory + "/site-4.counter"
    let bad = try Token(uri, slot: 4)
    try save_private(Data(repeating: 0, count: 9), to: counter)
    reject(try Renewal(directory: directory, token: bad).issue())
    try check(chmod(counter, 0o644) == 0)
    reject(try Renewal(directory: directory, token: bad))
  }

  static func login() throws {
    for (text, field) in [("My lögin", "password"), ("My lögin/Work/SSH password", "Work/SSH password")] {
      let reference = try LoginReference(text + "\n")
      try check(reference.item == "My lögin" && reference.field == field)
    }
    for invalid in ["", " ", "vault/item", "item//field", "item/ /field", "item/section/field?otp", "a/b/c/d"] {
      reject(try LoginReference(invalid))
    }
    let decode = { (json: String) in try JSONDecoder().decode([LoginReference.Item].self, from: Data(json.utf8)) }
    let home = LoginReference.Account(url: "home.example", user_uuid: "U1")
    let office = LoginReference.Account(url: "office.example", user_uuid: "U2")
    let work = #"{"id":"i1","title":"Work","vault":{"id":"v1","name":"Personal"}}"#
    let listings = [
      (home, try decode("[\(work)]")),
      (
        office,
        try decode(
          #"[{"id":"i2","title":"Lab","vault":{"id":"v2","name":"Team"}},{"id":"i3","title":"Lab","vault":{"id":"v3","name":"Old"}}]"#
        )
      ),
    ]
    for moved in [listings, [(home, []), (office, try decode("[\(work)]"))]] {  // to another account
      let found = try LoginReference("Work").locate(in: moved)
      try check(found == (moved[0].1.isEmpty ? "U2" : "U1", "v1/i1"))
    }
    try check(try LoginReference("i3").locate(in: listings) == ("U2", "v3/i3"))
    for (name, reason) in [
      ("work", "No login named work in 1Password (home.example, office.example)"),
      (
        "Lab",
        "Several 1Password logins are named Lab: office.example Team, office.example Old. Rename one or use its ID."
      ),
    ] {
      do {
        _ = try LoginReference(name).locate(in: listings)
        try check(false)
      } catch let error as AuthError { try check(error.description == reason) }
    }
    let longest = String(repeating: "a", count: 1000)
    try check(!LoginReference.valid_password(Data([0xff])))
    let missing = "[ERROR] 2026/01/02 03:04:05 could not read a field\n"
    for (errors, reason) in [
      (missing, "could not read a field"), ("", "Check approval and app integration."),
    ] {
      let child = AuthProcess.make("/bin/sh", ["-c", "printf '%s' \"$0\" >&2; exit 1", errors])
      do {
        _ = try AuthProcess.run(child, failure: "not started", explain: LoginReference.failure)
        try check(false)
      } catch let error as AuthError { try check(error.description == "1Password read failed: " + reason) }
    }
    for (errors, rejected) in [
      ("curl: (22) The requested URL returned error: 401\n", true),
      ("curl: (22) The requested URL returned error: 403", true),
      ("curl: (22) The requested URL returned error: 503", false),
      ("curl: (28) Connection timed out after 15001 ms", false),
    ] {
      let child = AuthProcess.make("/bin/sh", ["-c", "printf '%s' \"$0\" >&2; exit 22", errors])
      do {
        _ = try AuthProcess.run(child, failure: "not started", explain: SSHCertificate.failure)
        try check(false)
      } catch let error as AuthError { try check(error.rejected == rejected) }
    }
    for invalid in ["", "\n\(seed)", "pw\r\n\(seed)", "pw\u{0}", longest + "a", String(repeating: "ā", count: 501)] {
      try check(!LoginReference.valid_password(Data(invalid.utf8)))
    }
    for valid in [" pw ", "pāss", longest] { try check(LoginReference.valid_password(Data(valid.utf8))) }
    let host = "login.example.org"
    let label = String(repeating: "a", count: 63)
    let domain = [label, label, label, String(label.prefix(61))].joined(separator: ".")
    try check(valid_hostname(domain) && valid_hostname("log-in2.example.org"))
    for suffix in ["", "/path?query", "#part"] { try check(BraveField.hostname("https://" + host + suffix) == host) }
    for value in [
      "http://" + host, "https://\(host).evil.test", "https://\(host)@evil.test", "https://evil.test/\(host)",
      "https://\(host):8443", "https://other.\(host)", "file:///tmp/other", "other://" + host,
    ] {
      try check(BraveField.hostname(value) != host)
    }
    for label in [
      "Enter your OTP", "user_totp_code", "One-Time Password", "MFA Code", "Security code",
      "6-digit verification code", "Authenticator code", "2FA", "Bestätigungscode", "Your MFA token",
      "OTP (6 digits)", "one time password", "Your one-time code",
    ] {
      try check(BraveField.looks_like_otp([label]))
    }
    for label in [
      "", "Search", "Username", "Password", "postal code", "Zip code", "hotpot", "Enter code",
      "Password and OTP", "Backup verification code", "OTP digit 1 of 6", "Recovery code", "OTP-0", "OTP 2 of 6",
      "Password + OTP", "OTP + password", "Card security code", "MFA email address",
      "MFA phone number", "OTP code 2",
    ] {
      try check(!BraveField.looks_like_otp([label]))
    }
    try check(!BraveField.looks_like_otp(["MFA", "current-password"]))
    for bad in [
      "login", "User@example.org", ".example.org", "example.org.", "*.example.org", "example.org/path", "example..org",
      "example.org:443", "Upper.example", "-start.example", "end-.example", label + "a.org", domain + "a",
    ] {
      try check(!valid_hostname(bad))
    }
    for (prompt, challenge) in [("(user@host) Password: ", "Your OTP:"), ("user@host's password: ", "OTP:")] {
      var prompts = SSHAskpass()
      try check(prompts.failure("").description.contains("before requesting credentials"))
      try check(!prompts.failure("gateway: Permission denied (password).").rejected)
      try check(!prompts.wants_code(prompt, login: "user@host"))
      try check(
        prompts.failure("secret Permission denied (password).").description
          == "SSH denied password authentication before requesting an OTP")
      try check(prompts.failure("Permission denied (password).").rejected)
      try check(
        prompts.failure("Authenticated using \"password\" with partial success.").description.contains("accepted"))
      try check(prompts.wants_code("(user@host) \(challenge) ", login: "user@host"))
      try check(prompts.failure("secret").description == "SSH failed after requesting an OTP")
      try check(!prompts.failure("Connection reset").rejected)
      try check(prompts.failure("Permission denied (keyboard-interactive).").rejected)
      try check(prompts.failure("disconnect from host: Too many authentication failures").rejected)
      // Asking again means that the server refused the last answer. Other questions say nothing about it.
      for (question, rejected) in [(prompt, true), ("(user@host) OTP:", true), ("Verify host key?", false)] {
        do {
          _ = try prompts.wants_code(question, login: "user@host")
          try check(false)
        } catch let error as AuthError { try check(error.rejected == rejected) }
      }
    }
    for wrong in [
      "(user@other) Password:", "Verify host key?", "Password:", "user@host's password: text",
      "(user@host) Password+OTP:", "user@other's password:",
    ] {
      var prompts = SSHAskpass()
      reject(try prompts.wants_code(wrong, login: "user@host"))
    }
    try check(
      SSHCertificate.curl_input(user: "user", password: Data("pw:\"\\ end ".utf8), code: Data("001234".utf8))
        == Data("user = \"user:pw:\\\"\\\\ end 001234\"\n".utf8))
  }

  static func certificates(_ directory: String) throws {
    func generate(_ arguments: [String]) throws {
      let child = AuthProcess.make("/usr/bin/ssh-keygen", ["-q"] + arguments)
      child.currentDirectoryURL = URL(fileURLWithPath: directory)
      _ = try AuthProcess.run(child, failure: "Test key generation failed")
    }
    func response(_ name: String, _ certificate: String) throws -> Data {
      try private_file(directory + "/" + name)
        + Data(contentsOf: URL(fileURLWithPath: directory + "/" + certificate + "-cert.pub"))
    }
    let keys = SSHCertificate(identity: "remote")
    func install(_ response: Data, user: String = "user") throws {
      try keys.install(response, in: directory, user: user, replacing: keys.snapshot(directory))
    }
    func installed() throws -> [Data] { try keys.key_files.map { try private_file(directory + "/" + $0) } }
    for name in ["ca", "key", "other"] { try generate(["-t", "ed25519", "-N", "", "-f", name]) }
    try generate(["-s", "ca", "-I", "test", "-n", "user", "-V", "-1m:+1h", "key.pub"])
    let good = try response("key", "key")
    try check(keys.validity(directory, user: "user") == nil)
    reject(try install(good + Data("# extra line\n".utf8)))
    try install(good)
    let original = try installed()
    let revision = try keys.snapshot(directory)
    try check(original[0] == private_file(directory + "/key"))
    // Swap only the private key. The public key and certificate still match each other.
    let identity = directory + "/" + keys.identity
    try private_file(directory + "/other").write(to: URL(fileURLWithPath: identity))
    reject(try keys.validity(directory, user: "user"))
    reject(try keys.install(good, in: directory, user: "user", replacing: revision))
    try check(private_file(identity) == private_file(directory + "/other"))
    try original[0].write(to: URL(fileURLWithPath: identity))
    let validity = try keys.validity(directory, user: "user")!
    try check(abs(validity.duration - 3660) <= 60 && validity.contains(Date()))
    let day = DateInterval(start: Date(timeIntervalSince1970: 0), duration: 86400)
    for (hour, due, state) in [
      (0.0, false, "certificate valid until "), (21.9, false, "certificate valid until "),
      (22.1, true, "renewal due, certificate valid until "), (24, true, "renewal needed"), (30, true, "renewal needed"),
    ] {
      let now = day.start + hour * 3600
      try check(SSHCertificate.renewal_due(day, now: now) == due)
      try check(SSHCertificate.status(day, now: now).hasPrefix(state))
    }
    try check(SSHCertificate.renewal_due(nil) && SSHCertificate.status(nil) == "renewal needed")
    reject(try install(good, user: "use"))
    reject(try install(response("other", "key")))
    reject(try install(Data("invalid".utf8)))
    for options in [["-V", "-2h:-1h"], ["-V", "+1h:+2h"], ["-h", "-V", "-1m:+1h"]] {
      try generate(["-s", "ca", "-I", "test", "-n", "user"] + options + ["key.pub"])
      reject(try install(response("key", "key")))
    }
    for (identifier, principals, flags) in [
      ("test", "other user", []), ("Principals: user ", "other", []), ("a user certificate", "user", ["-h"]),
    ] {
      try generate(["-s", "ca", "-I", identifier, "-n", principals, "-V", "-1m:+1h"] + flags + ["key.pub"])
      reject(try install(response("key", "key")))
    }
    let stage = directory + "/partial"
    try check(mkdir(stage, 0o700) == 0)
    try save_private(Data("replacement".utf8), to: stage + "/remote")
    reject(try keys.snapshot(stage))
    reject(try keys.publish(stage, to: directory, replacing: keys.snapshot(directory)))
    try check(installed() == original)
    try generate(["-t", "rsa", "-b", "2048", "-m", "PEM", "-N", "", "-f", "rsa"])
    try generate(["-s", "ca", "-I", "test", "-n", "user", "-V", "-1m:+1h", "rsa.pub"])
    try install(response("rsa", "rsa"))
    try check(installed()[0] == private_file(directory + "/rsa"))
    let public_key = directory + "/remote.pub"
    try check(unlink(public_key) == 0 && symlink(directory + "/rsa.pub", public_key) == 0)
    reject(try keys.snapshot(directory))
  }

  // Model both OpenSSH questions over the same duplex channel as a real master.
  static func challenge(_ directory: String) throws {
    let token = try Token(uri)
    if CommandLine.arguments.last == "--challenge" {
      try SSHAskpass.send(Data("user@host's password: ".utf8), to: .standardInput)
      try check(SSHAskpass.receive(.standardInput) == Data("dummy".utf8))
      try SSHAskpass.send(Data("(user@host) Your OTP: ".utf8), to: .standardInput)
      let code = try SSHAskpass.receive(.standardInput)
      let step = try private_file(directory + "/site-1.counter").withUnsafeBytes {
        UInt64(bigEndian: $0.loadUnaligned(as: UInt64.self))
      }
      try check(code == token.code(step: step))
      return
    }
    if CommandLine.arguments.last == "--refuse" {
      try SSHAskpass.send(Data("user@host's password: ".utf8), to: .standardInput)
      _ = try SSHAskpass.receive(.standardInput)
      FileHandle.standardError.write(Data("user@host: Permission denied (password).\n".utf8))
      exit(255)
    }
    let refused = try answer("--refuse", directory, token: token)
    try check(refused.error?.rejected == true && !refused.prompts.sent_code)
    let accepted = try answer("--challenge", directory, token: token)
    try check(accepted.error == nil && accepted.prompts.sent_password && accepted.prompts.sent_code)
  }

  static func answer(_ mode: String, _ directory: String, token: Token) throws -> (
    prompts: SSHAskpass, error: AuthError?
  ) {
    let child = AuthProcess.make(AuthProcess.executable, [directory, mode])
    var pair = [Int32](repeating: -1, count: 2)
    try check(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
    let parent = FileHandle(fileDescriptor: pair[0], closeOnDealloc: true)
    let input = FileHandle(fileDescriptor: pair[1], closeOnDealloc: true)
    let messages = Pipe()
    child.standardInput = input
    child.standardError = messages
    try child.run()
    try input.close()
    var prompts = SSHAskpass()
    do {
      try prompts.respond(
        to: child, channel: parent, diagnostics: messages.fileHandleForReading,
        login: "user@host", password: Data("dummy".utf8), renewal: Renewal(directory: directory, token: token))
    } catch let error as AuthError { return (prompts, error) }
    return (prompts, nil)
  }

  static func approval_focus() async throws {
    let app = AXUIElementCreateApplication(getpid())
    let field = BraveField(element: app, page: AXUIElementCreateSystemWide(), host: "login.example.org")
    // A matching element alone is insufficient for the overlay. This fake field has no OTP label.
    reject(try field.validate(field, require_otp: true))
    for other in [
      BraveField(element: field.page, page: field.page, host: field.host),
      BraveField(element: app, page: app, host: field.host),
    ] {
      reject(try field.validate(other, require_otp: false))
    }
    var attempts = 0
    let frame = try await field.wait_after_approval(require_otp: false) {
      attempts += 1
      return attempts == 1 ? nil : field
    }
    try check(attempts == 2 && frame == nil)
    let changed = BraveField(element: app, page: field.page, host: "other.example.org")
    attempts = 0
    do {
      try await field.wait_after_approval(require_otp: false) {
        attempts += 1
        return attempts == 1 ? changed : field
      }
      fatalError("Changed hostname accepted")
    } catch let error as AuthError { try check(attempts == 1 && error.description.contains("changed")) }
    do {
      try await field.wait_after_approval(timeout: .zero) { nil }
      fatalError("Missing focus accepted")
    } catch let error as AuthError { try check(error.description.contains("regain focus")) }
  }

  static func main() async throws {
    func target(_ domain: String) -> SSHProfile {
      SSHProfile(
        name: "lab", login: "Lab login", issuer: "Research", domain: domain,
        access: .master(port: 22, hosts: ["gpu"], gateway: nil, extra: nil))
    }
    if CommandLine.arguments[1] == "ssh" {
      try check(ProcessInfo.processInfo.environment["SEEK_SSH_SESSION"] == "1")
      do {
        print(
          try AuthProcess.session([], profile: target("lab.test")) {
            let child = AuthProcess.make(
              "/bin/sh", ["-c", "test ! -t 0 && test ! -t 1 && test -t 3 3<>/dev/tty && /bin/cat"])
            let input = Data(CommandLine.arguments.dropFirst().joined(separator: " ").utf8)
            let result = try AuthProcess.run(child, input: input, failure: "Terminal isolation failed")
            return String(decoding: result, as: UTF8.self)
          })
      } catch let error as AuthError {
        FileHandle.standardError.write(Data("Seek: \(error)".utf8))
        exit(1)
      }
      return
    }
    let directory = CommandLine.arguments[1]
    try challenge(directory)
    if CommandLine.arguments.last == "--challenge" { return }
    try codes()
    try profiles()
    try storage(directory)
    try login()
    try certificates(directory)
    try check(
      AuthProcess.session(["verify", "lab"], profile: target("lab.test")) { "ran in parent" } == "ssh verify lab")
    do {
      _ = try AuthProcess.session(["verify", "lab"], profile: target("changed.test")) { "ran in parent" }
      fatalError("Changed destination accepted")
    } catch let error as AuthError { try check(error.description.contains("target changed")) }
    try await approval_focus()
    print("Seek authentication tests passed")
  }
}
