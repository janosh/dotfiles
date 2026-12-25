import CryptoKit
import Foundation

struct SSHProfile: Codable, Equatable {
  enum Access: Codable, Equatable {
    case master(port: UInt16, hosts: [String], gateway: String?, extra: [String]?)
    case certificate(identity: String, endpoint: String)
  }

  let name: String
  let login: String
  var account: String?  // sign-in address of the 1Password account that holds the login, else all are searched
  let issuer: String
  let domain: String
  let access: Access

  var aliases: [String] {
    switch access {
    case .certificate: return [name]
    case .master(_, let hosts, let gateway, let extra):
      return [gateway].compactMap { $0 } + hosts + (extra ?? [])
    }
  }

  func fingerprint() throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    return Data(SHA256.hash(data: try encoder.encode(self)))
  }

  func missing_masters(_ target: String, connected: (String) throws -> Bool) throws -> [String] {
    guard case .master(_, let hosts, let gateway, _) = access, target == name || aliases.contains(target)
    else { throw AuthError("Unknown SSH master") }
    let group = [gateway].compactMap { $0 } + hosts
    var missing = try (target == name ? group : [target]).filter { try !connected($0) }
    if target != name, !missing.isEmpty, let gateway, target != gateway, try !connected(gateway) {
      missing.insert(gateway, at: 0)
    }
    return missing
  }

  var help: String {
    switch access {
    case .certificate: return "\(name) (certificate)"
    case .master: return "\(name) (SSH masters) — " + aliases.joined(separator: ", ")
    }
  }

  func allows(_ host: String) -> Bool {
    valid_hostname(host) && host.hasSuffix("." + domain)
  }

  static func validate(_ profiles: [SSHProfile]) throws {
    // Names double as file components, SSH arguments and, for gateways, part of ProxyCommand.
    func valid(_ name: String) -> Bool {
      guard let first = name.utf8.first, (97...122).contains(first) || (48...57).contains(first) else { return false }
      return name.utf8.count <= 128
        && name.utf8.allSatisfy {
          (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }
    }
    var commands: Set<String> = ["status", "renew", "verify", "allow", "forget"]
    var issuers = Set<String>(), identities = Set<String>()
    for (index, profile) in profiles.enumerated() {
      let invalid = AuthError("Invalid or conflicting SSH profile at entry \(index + 1) in config.json")
      _ = try LoginReference(profile.login)
      let aliases = profile.aliases
      let targets = Set(aliases + [profile.name])
      guard targets.allSatisfy(valid), commands.isDisjoint(with: targets),
        aliases.count == Set(aliases).count, aliases == [profile.name] || !aliases.contains(profile.name),
        valid_hostname(profile.domain), profile.account.map(valid_hostname) ?? true, Token.valid_issuer(profile.issuer),
        !profile.issuer.isEmpty, profile.issuer == profile.issuer.trimmingCharacters(in: .whitespaces),
        issuers.insert(profile.issuer.lowercased()).inserted
      else { throw invalid }
      commands.formUnion(targets)
      switch profile.access {
      case .master(let port, let hosts, _, _):
        guard port > 0, !hosts.isEmpty else { throw invalid }
      case .certificate(let identity, let endpoint):
        let files = SSHCertificate(identity: identity).key_files
        guard valid(identity), identities.isDisjoint(with: files),
          let parts = URLComponents(string: endpoint), let host = parts.host, profile.allows(host),
          endpoint == "https://" + host + parts.percentEncodedPath
        else { throw invalid }
        identities.formUnion(files)
      }
    }
  }
}
