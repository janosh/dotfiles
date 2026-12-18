import AppKit
import Contacts

// === Calculator ===

// Recursive descent; ^ (or **) is right-associative and binds tighter than unary minus (-2^2 = -4).
// Only a query using an operator or function counts, so bare numbers and file names ("2026 - Test")
// stay file searches; a leading "=" forces it ("=pi"). Numbers with leading zeros ("2026-01-15")
// are dates or file names, not numbers.

enum CalcToken { case number(Double), name(String), op(String) }

let calc_ops: [Character: String] = [
  "+": "+", "-": "-", "−": "-", "*": "*", "×": "*", "/": "/", "÷": "/", "%": "%", "^": "^", "(": "(", ")": ")",
]

let calc_number = #/[0-9.]+([eE][+-]?[0-9]+)?/#  // compiled once: a literal in the loop is again for every token

func calc_tokens(_ text: String) -> [CalcToken]? {
  var tokens: [CalcToken] = [], rest = text[...]
  while let char = rest.first {
    if let number = rest.prefixMatch(of: calc_number)?.output.0 {
      let has_leading_zero = number.first == "0" && number.dropFirst().first?.isNumber == true
      guard !has_leading_zero, let value = Double(number) else { return nil }  // "1.2.3"
      tokens.append(.number(value))
      rest = rest[number.endIndex...]
    } else if char.isLetter {
      let name = rest.prefix(while: \.isLetter)
      tokens.append(.name(name.lowercased()))
      rest = rest[name.endIndex...]
    } else if rest.hasPrefix("**") {
      tokens.append(.op("^"))
      rest = rest.dropFirst(2)
    } else {
      guard let op = calc_ops[char] ?? (char.isWhitespace ? "" : nil) else { return nil }
      if !op.isEmpty { tokens.append(.op(op)) }
      rest = rest.dropFirst()
    }
  }
  return tokens
}

let calc_constants: [String: Double] = ["pi": .pi, "π": .pi, "tau": 2 * .pi, "e": M_E]
let calc_functions: [String: (Double) -> Double] = [
  "sqrt": sqrt, "cbrt": cbrt, "abs": abs, "exp": exp, "ln": log, "log": log10, "log2": log2, "sin": sin,
  "cos": cos, "tan": tan, "asin": asin, "acos": acos, "atan": atan, "floor": floor, "ceil": ceil,
  "round": { $0.rounded() },
]

struct CalcParser {
  let tokens: [CalcToken]
  var pos = 0
  var used_operator = false  // a binary operator or function call, not just a (signed) number

  mutating func eat(_ ops: Set<String>) -> String? {
    guard pos < tokens.count, case .op(let op) = tokens[pos], ops.contains(op) else { return nil }
    pos += 1
    return op
  }

  // nil for infinities and NaN (1/0, 0/0, sqrt(-1), 10^999) so no step continues from them
  func finite(_ value: Double) -> Double? { value.isFinite ? value : nil }

  mutating func expr() -> Double? {
    guard var value = term() else { return nil }
    while let op = eat(["+", "-"]) {
      guard let rhs = term(), let next = finite(op == "+" ? value + rhs : value - rhs) else { return nil }
      value = next
      used_operator = true
    }
    return value
  }

  mutating func term() -> Double? {
    guard var value = unary() else { return nil }
    while let op = eat(["*", "/", "%"]) {
      guard let rhs = unary(),
        let next = finite(op == "*" ? value * rhs : op == "/" ? value / rhs : fmod(value, rhs))
      else { return nil }
      value = next
      used_operator = true
    }
    return value
  }

  mutating func unary() -> Double? {
    if let op = eat(["-", "+"]) { return unary().map { op == "-" ? -$0 : $0 } }
    return power()
  }

  mutating func power() -> Double? {
    guard let base = primary() else { return nil }
    if eat(["^"]) == nil { return base }
    used_operator = true
    return unary().flatMap { finite(pow(base, $0)) }
  }

  mutating func primary() -> Double? {
    guard pos < tokens.count else { return nil }
    let token = tokens[pos]
    pos += 1
    switch token {
    case .number(let value): return value
    case .op("("):
      guard let value = expr(), eat([")"]) != nil else { return nil }
      return value
    case .name(let name):
      if let value = calc_constants[name] { return value }
      guard let function = calc_functions[name], eat(["("]) != nil, let arg = expr(), eat([")"]) != nil else {
        return nil
      }
      used_operator = true
      return finite(function(arg))
    case .op: return nil
    }
  }
}

func evaluate_expression(_ text: String, forced: Bool) -> Double? {
  guard let tokens = calc_tokens(text) else { return nil }
  var parser = CalcParser(tokens: tokens)
  guard let value = parser.expr(), parser.pos == tokens.count, forced || parser.used_operator else { return nil }
  return value + 0  // -0 becomes 0
}

// Unit names, matched exactly first (so Mb is megabits, B bytes) and then lowercased (mb, kb: bytes).
let unit_aliases: [String: Dimension] = {
  let units: [(Dimension, String)] = [
    (UnitLength.nanometers, "nm"), (UnitLength.micrometers, "um µm μm"), (UnitLength.millimeters, "mm"),
    (UnitLength.centimeters, "cm"), (UnitLength.meters, "m meter meters metre metres"),
    (UnitLength.kilometers, "km kilometer kilometers"), (UnitLength.inches, "in inch inches"),
    (UnitLength.feet, "ft foot feet"), (UnitLength.yards, "yd yard yards"), (UnitLength.miles, "mi mile miles"),
    (UnitLength.nauticalMiles, "nmi"), (UnitLength.lightyears, "ly"), (UnitMass.milligrams, "mg"),
    (UnitMass.grams, "g gram grams"), (UnitMass.kilograms, "kg kilo kilos"), (UnitMass.metricTons, "t tonne tonnes"),
    (UnitMass.ounces, "oz ounce ounces"), (UnitMass.pounds, "lb lbs pound pounds"), (UnitMass.stones, "st stone"),
    (UnitVolume.milliliters, "ml"), (UnitVolume.centiliters, "cl"), (UnitVolume.deciliters, "dl"),
    (UnitVolume.liters, "l liter liters litre litres"), (UnitVolume.cubicMeters, "m³"), (UnitVolume.teaspoons, "tsp"),
    (UnitVolume.tablespoons, "tbsp"), (UnitVolume.fluidOunces, "floz"), (UnitVolume.cups, "cup cups"),
    (UnitVolume.pints, "pt pint pints"), (UnitVolume.quarts, "qt quart quarts"),
    (UnitVolume.gallons, "gal gallon gallons"), (UnitArea.squareMeters, "m²"), (UnitArea.squareKilometers, "km²"),
    (UnitArea.squareFeet, "ft²"), (UnitArea.acres, "acre acres"), (UnitArea.hectares, "ha"),
    (UnitTemperature.celsius, "c °c celsius"), (UnitTemperature.fahrenheit, "f °f fahrenheit"),
    (UnitTemperature.kelvin, "k kelvin"), (UnitDuration.milliseconds, "ms"),
    (UnitDuration.seconds, "s sec secs second seconds"), (UnitDuration.minutes, "min mins minute minutes"),
    (UnitDuration.hours, "h hr hrs hour hours"), (UnitSpeed.kilometersPerHour, "kph kmh"),
    (UnitSpeed.milesPerHour, "mph"), (UnitSpeed.knots, "kn knot knots"), (UnitEnergy.joules, "j joule joules"),
    (UnitEnergy.kilojoules, "kj"), (UnitEnergy.calories, "cal"), (UnitEnergy.kilocalories, "kcal"),
    (UnitEnergy.kilowattHours, "kwh"), (UnitPressure.kilopascals, "kpa"), (UnitPressure.bars, "bar"),
    (UnitPressure.poundsForcePerSquareInch, "psi"), (UnitAngle.degrees, "deg °"), (UnitAngle.radians, "rad"),
    (UnitInformationStorage.bits, "bit bits"), (UnitInformationStorage.bytes, "b byte bytes"),
    (UnitInformationStorage.kilobytes, "kb"), (UnitInformationStorage.megabytes, "mb"),
    (UnitInformationStorage.gigabytes, "gb"), (UnitInformationStorage.terabytes, "tb"),
    (UnitInformationStorage.kibibytes, "kib"), (UnitInformationStorage.mebibytes, "mib"),
    (UnitInformationStorage.gibibytes, "gib"), (UnitInformationStorage.tebibytes, "tib"),
    (UnitInformationStorage.kilobits, "Kb"), (UnitInformationStorage.megabits, "Mb"),
    (UnitInformationStorage.gigabits, "Gb"), (UnitInformationStorage.terabits, "Tb"),
  ]
  return Dictionary(
    uniqueKeysWithValues: units.flatMap { unit, names in names.split(separator: " ").map { (String($0), unit) } })
}()

func lookup_unit(_ name: String) -> Dimension? { unit_aliases[name] ?? unit_aliases[name.lowercased()] }

// "5 ft in m" -> (1.524, "m"). Units of different kinds ("5 kg in m") don't convert.
func convert_units(_ text: String) -> (value: Double, unit: String)? {
  let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
  guard words.count >= 3, let target_name = words.last, let target = lookup_unit(target_name),
    ["in", "to", "as", "->", "→"].contains(words[words.count - 2].lowercased())
  else { return nil }
  let source_text = words.dropLast(2).joined(separator: " ")
  let source_name = String(source_text.reversed().prefix { $0.isLetter || "°²³".contains($0) }.reversed())
  guard let source = lookup_unit(source_name), type(of: source) == type(of: target),
    let amount = evaluate_expression(String(source_text.dropLast(source_name.count)), forced: true)
  else { return nil }
  let value = Measurement(value: amount, unit: source).converted(to: target).value
  return value.isFinite ? (value + 0, target.symbol) : nil
}

// Locale-independent ("." decimal point, no grouping) so the copied value pastes anywhere.
func format_calc(_ value: Double, significant: Int) -> String {
  if value == value.rounded() && abs(value) < 1e15 { return String(Int64(value)) }
  return String(format: "%.\(significant)g", value)
}

struct Calculation { let display: String; let copy: String }

func calculate(_ query: String) -> Calculation? {
  if query.count > 200 { return nil }  // the parser recurses per nesting level, on the main thread
  var text = query.trimmingCharacters(in: .whitespacesAndNewlines)
  let forced = text.hasPrefix("=")
  if forced { text.removeFirst() }
  if let (value, unit) = convert_units(text) {
    let number = format_calc(value, significant: 6)
    return Calculation(display: "\(number) \(unit)", copy: number)
  }
  guard let value = evaluate_expression(text, forced: forced) else { return nil }
  let number = format_calc(value, significant: 12)
  return Calculation(display: number, copy: number)
}

// === Contacts ===

struct Contact: Codable {
  let name: String
  let organization: String
  let detail: [String]  // emails, then phone numbers
  let id: String
}

func load_contact_photo(_ id: String) -> NSImage? {
  let keys = [CNContactThumbnailImageDataKey as NSString]
  let contact = try? CNContactStore().unifiedContact(withIdentifier: id, keysToFetch: keys)
  return contact?.thumbnailImageData.flatMap(NSImage.init(data:)).map { circle_image($0, size: 24) }
}

func fold_words(_ text: String) -> [String] {
  text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    .split { !($0.isLetter || $0.isNumber) }.map(String.init)
}

// Words are folded once, not on every keystroke.
typealias FoldedContact = (contact: Contact, words: [String])
func fold_contacts(_ contacts: [Contact]) -> [FoldedContact] {
  contacts.map { ($0, fold_words($0.name + " " + $0.organization)) }
}

// The folded words of a query that names something (3+ letters in all), or nil: queries with
// filters or a "/" are file searches.
func name_terms(_ query: String) -> [String]? {
  let terms = fold_words(query)
  guard terms.joined().count >= 3, !query.contains("/"), parse_query(query).filter.is_empty else { return nil }
  return terms
}

func match_contact(_ query: String, _ contacts: [FoldedContact]) -> Contact? {
  guard let terms = name_terms(query) else { return nil }
  return contacts.filter { _, words in terms.allSatisfy { term in words.contains { $0.hasPrefix(term) } } }
    .map(\.contact).min { $0.name.count < $1.name.count }
}

func load_contacts() throws -> [FoldedContact] {
  let keys: [CNKeyDescriptor] =
    [CNContactFormatter.descriptorForRequiredKeys(for: .fullName)]
    + [
      CNContactOrganizationNameKey, CNContactEmailAddressesKey, CNContactPhoneNumbersKey,
    ]
    .map { $0 as NSString }
  var contacts: [Contact] = []
  try CNContactStore().enumerateContacts(with: CNContactFetchRequest(keysToFetch: keys)) { contact, _ in
    let name = CNContactFormatter.string(from: contact, style: .fullName) ?? contact.organizationName
    if name.isEmpty { return }
    let detail = contact.emailAddresses.map { $0.value as String } + contact.phoneNumbers.map { $0.value.stringValue }
    contacts.append(
      Contact(
        name: name, organization: contact.organizationName, detail: detail, id: contact.identifier))
  }
  return fold_contacts(contacts)
}

// === System Settings ===

// A pane, or a topic inside one from its .searchTerms file (Keyboard > Text replacements). The URL opens
// the topic itself when System Settings knows its anchor.
struct SettingsTopic {
  let title: String
  let pane: String?  // nil for a pane row itself
  let url: URL
  let title_words: [String]
  let keywords: Set<String>  // folded words of the topic's search keywords
}

let settings_extensions_dir = "/System/Library/ExtensionKit/Extensions"

func load_settings_topics(dir: String = settings_extensions_dir) -> [SettingsTopic] {
  let names = (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
  return names.sorted().filter { $0.hasSuffix(".appex") }.flatMap { name -> [SettingsTopic] in
    guard let bundle = Bundle(path: "\(dir)/\(name)"), let id = bundle.bundleIdentifier,
      let attrs = bundle.object(forInfoDictionaryKey: "EXAppExtensionAttributes") as? [String: Any],
      attrs["EXExtensionPointIdentifier"] as? String == "com.apple.Settings.extension.ui",
      let pane = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String,
      let pane_url = URL(string: "x-apple.systempreferences:\(id)")
    else { return [] }
    var topics = [SettingsTopic(title: pane, pane: nil, url: pane_url, title_words: fold_words(pane), keywords: [])]
    let terms_file = (attrs["SettingsExtensionAttributes"] as? [String: Any])?["searchTermsFileName"] as? String
    guard let terms_path = terms_file.flatMap({ bundle.path(forResource: $0, ofType: "searchTerms") }),
      let groups = NSDictionary(contentsOfFile: terms_path) as? [String: [String: Any]]
    else { return topics }
    for (anchor, group) in groups.sorted(by: { $0.key < $1.key }) {
      // entries also hold flags like portableOnly: true, so values aren't all strings
      for entry in group["localizableStrings"] as? [[String: Any]] ?? [] {
        guard let title = entry["title"] as? String, let url = URL(string: "\(pane_url.absoluteString)?\(anchor)")
        else {
          continue
        }
        topics.append(
          SettingsTopic(
            title: title, pane: pane, url: url, title_words: fold_words(title),
            keywords: Set(fold_words(entry["index"] as? String ?? ""))))
      }
    }
    return topics
  }
}

// Tiers: the title starts with the query ("wifi" for Wi-Fi), every query word starts a title word, or (2+
// words only) each is a title word prefix or a whole keyword ("dark mode" for Appearance). Single-word
// keyword hits ("sign" for PPP, "mail" for iCloud) were mostly noise on file queries. `exact`: the query
// is the whole title (prefixes like "cont" for Controls are often file queries).
func match_setting(_ query: String, _ topics: [SettingsTopic]) -> (topic: SettingsTopic, exact: Bool)? {
  guard let terms = name_terms(query) else { return nil }
  let joined = terms.joined()
  func rank(_ topic: SettingsTopic) -> (Int, Int, Int)? {
    let starts_title_word = { (term: String) in topic.title_words.contains { $0.hasPrefix(term) } }
    let tier: Int
    if topic.title_words.joined().hasPrefix(joined) {
      tier = 0
    } else if terms.allSatisfy(starts_title_word) {
      tier = 1
    } else if terms.count > 1 && terms.allSatisfy({ topic.keywords.contains($0) || starts_title_word($0) }) {
      tier = 2
    } else {
      return nil
    }
    return (tier, topic.pane == nil ? 0 : 1, topic.title.count)
  }
  guard let best = topics.compactMap({ topic in rank(topic).map { (topic, $0) } }).min(by: { $0.1 < $1.1 })?.0
  else { return nil }
  return (best, best.title_words.joined() == joined)
}

// The row among the results that is no file: a calculation, contact, System Settings topic or SSH/OTP command.
struct Answer {
  let title: String
  let subtitle: String
  let copy: String
  let open: URL?
  let symbol: String
  var contact_id: String?  // whose photo replaces the symbol
  let outranks_files: Bool  // a calculation or a setting typed in full; others come below the best file
  var auth: AuthCommand?
}

func circle_image(_ image: NSImage, size: CGFloat) -> NSImage {
  NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
    NSBezierPath(ovalIn: rect).addClip()
    image.draw(in: rect)
    return true
  }
}

func make_answer(_ query: String, contacts: [FoldedContact], settings_topics: [SettingsTopic]) -> Answer? {
  if content_words(query) != nil { return nil }
  if let calculation = calculate(query) {
    return Answer(
      title: "= \(calculation.display)", subtitle: "↩ copy", copy: calculation.copy, open: nil,
      symbol: "plus.forwardslash.minus", outranks_files: true)
  }
  if let contact = match_contact(query, contacts) {
    return Answer(
      title: contact.name, subtitle: (contact.detail.prefix(2) + ["↩ open in Contacts"]).joined(separator: "  ·  "),
      copy: contact.detail.first ?? contact.name, open: URL(string: "addressbook://\(contact.id)"),
      symbol: "person.crop.circle", contact_id: contact.id, outranks_files: false)
  }
  guard let (topic, exact) = match_setting(query, settings_topics) else { return nil }
  return Answer(
    title: topic.title,
    subtitle: [topic.pane, "↩ open in System Settings"].compactMap { $0 }.joined(separator: "  ·  "),
    copy: topic.url.absoluteString, open: topic.url, symbol: "gearshape", outranks_files: exact)
}
