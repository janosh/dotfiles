// Seek: minimal fuzzy finder for every file and directory on this Mac, plus contacts, System
// Settings and a calculator.
// Cmd+Space (Cmd+, changes it) toggles a search panel; Cmd+/ in it lists every filter and key. Opened
// paths rank higher and an empty query lists recent ones. Paths come from index.sh (fd), re-run when
// FSEvents report created, removed or renamed paths.
// CLI for testing: Seek --calc <text> | --watch [--index <file>] [--exclude <pattern>]... path ... |
//   --ui-check | --contact <text> --contacts <file.json> | --query <text> [--index <paths.txt>] [--limit <n>]
//   [--queries [--fresh]] [--highlight] [--snippets] [--usage <usage.json>]
import AppKit
import Carbon.HIToolbox
import Contacts
import Quartz
import UniformTypeIdentifiers

let default_index_path = "\(NSHomeDirectory())/.cache/seek/paths.txt"
let max_results = 100
let preview_width: CGFloat = 420
let status_font = NSFont.systemFont(ofSize: 11)
let quick_look_animation_seconds = 0.4

// === Index ===

let flag_app: UInt8 = 1
let flag_hidden: UInt8 = 2
let flag_library: UInt8 = 4
let flag_installed: UInt8 = 8  // a .app directly in an Applications folder (or its Utilities)
let app_dirs: [[UInt8]] = ["/Applications", "/System/Applications", "\(NSHomeDirectory())/Applications"].flatMap {
  [Array($0.utf8), Array("\($0)/Utilities".utf8)]
}

// One bit per letter and digit, all other bytes share the remaining 28 bits. A path can only
// match a query if its mask contains the query's mask, which rejects most paths with one AND.
let char_bits: [UInt64] = (0..<256).map { byte in
  let lowered = byte >= 65 && byte <= 90 ? byte + 32 : byte
  if lowered >= 97 && lowered <= 122 { return 1 << UInt64(lowered - 97) }
  if lowered >= 48 && lowered <= 57 { return 1 << UInt64(26 + lowered - 48) }
  return 1 << UInt64(36 + lowered % 28)
}

struct Entry {
  let mask: UInt64
  let start: Int32
  let end: Int32  // exclusive, excludes the trailing "/" fd appends to directories
  let base: Int32  // start of the last path component
  let flags: UInt8  // flag_app | flag_hidden | flag_library | flag_installed
}

// Matching form of one grapheme cluster: lowercased and NFC, so "Ä", "ä" and NFD "a\u{308}" (how
// HFS+ and many apps store names on APFS, ~90% of non-ASCII paths in a real index) all match.
// Accents stay distinct (ä is its own letter, not a). Clusters whose folded form is longer (e.g.
// "İ" lowercases to "i\u{307}") stay as they are, since paths are folded in place.
func fold_cluster(_ cluster: Character) -> [UInt8] {
  let original = String(cluster)
  let folded = original.lowercased().precomposedStringWithCanonicalMapping
  return (folded.utf8.count <= original.utf8.count ? folded : original).utf8.map { $0 &- 65 < 26 ? $0 + 32 : $0 }
}

// Folds the non-ASCII clusters of src[lo..<hi] into dst, padding with 0 bytes where the folded form
// is shorter so byte offsets still line up with the original path. Invalid UTF-8 keeps the
// ASCII-only lowercasing, since decoding it would replace bytes and shift every offset after them.
// `cache` maps cluster bytes to their fold: a few distinct letters recur across thousands of paths.
func fold_path(
  _ src: UnsafeBufferPointer<UInt8>, _ dst: UnsafeMutableBufferPointer<UInt8>, lo: Int, hi: Int,
  cache: inout [[UInt8]: [UInt8]]
) {
  let original = UnsafeBufferPointer(rebasing: src[lo..<hi])
  let text = String(decoding: original, as: UTF8.self)
  guard text.utf8.elementsEqual(original) else { return }
  var pos = lo
  for cluster in text {
    let width = cluster.utf8.count
    if width > 1 {
      let key = Array(src[pos..<pos + width])
      let folded = cache[key] ?? fold_cluster(cluster)
      cache[key] = folded
      for (offset, byte) in folded.enumerated() { dst[pos + offset] = byte }
      for offset in folded.count..<width { dst[pos + offset] = 0 }
    }
    pos += width
  }
}

// All paths live in one byte buffer (plus a folded copy for matching, see fold_path) with one
// 24-byte entry and one hash per path, so 1M+ paths cost ~2x the file size and no per-path allocations.
final class PathIndex: @unchecked Sendable {
  let bytes: [UInt8]
  let lower: [UInt8]
  let entries: [Entry]
  let hashes: [UInt64]  // path_hash of each path, for finding usage and FSEvents paths in the index

  convenience init(path: String) throws {
    // mapped, so the 95 MB read buffer is file pages macOS can drop, not heap that it swaps
    let bytes = [UInt8](try Data(contentsOf: URL(fileURLWithPath: path), options: .alwaysMapped))
    self.init(bytes: bytes)
  }

  // Newline-separated paths, folders with a trailing "/" (as fd writes them).
  init(bytes source: [UInt8]) {
    var bytes = source
    if let last = bytes.last, last != 10 { bytes.append(10) }  // paths end at a newline
    let n_bytes = bytes.count
    var entries: [Entry] = []
    entries.reserveCapacity(n_bytes / 80)
    let library = Array("/Library/".utf8)
    self.lower = [UInt8](unsafeUninitializedCapacity: n_bytes) { dst, initialized in
      bytes.withUnsafeBufferPointer { src in
        char_bits.withUnsafeBufferPointer { bits in
          var line_start = 0, mask: UInt64 = 0, flags: UInt8 = 0, high_bits: UInt8 = 0
          var last_slash = -1, prev_slash = -1
          var fold_cache: [[UInt8]: [UInt8]] = [:]
          for idx in 0..<n_bytes {
            let byte = src[idx]
            dst[idx] = byte &- 65 < 26 ? byte + 32 : byte
            if byte != 10 {
              mask |= bits[Int(byte)]
              high_bits |= byte
              if byte == 47 {
                prev_slash = last_slash
                last_slash = idx
                if idx + 9 <= n_bytes && memcmp(src.baseAddress! + idx, library, 9) == 0 { flags |= flag_library }
              } else if byte == 46 && idx > line_start && src[idx - 1] == 47 {
                flags |= flag_hidden
              }
              continue
            }
            if high_bits >= 128 {  // non-ASCII: fold it, and mask what matching will compare against
              fold_path(src, dst, lo: line_start, hi: idx, cache: &fold_cache)
              mask = (line_start..<idx).reduce(0) { $0 | bits[Int(dst[$1])] }
            }
            var end = idx
            var base_slash = last_slash
            if end > line_start + 1 && src[end - 1] == 47 {
              end -= 1
              base_slash = prev_slash
            }
            if end > line_start {
              if end - line_start > 4 && dst[end - 4] == 46 && dst[end - 3] == 97 && dst[end - 2] == 112
                && dst[end - 1] == 112
              {
                flags |= flag_app  // .app
                let parent_length = base_slash - line_start
                if app_dirs.contains(where: {
                  $0.count == parent_length && memcmp(src.baseAddress! + line_start, $0, parent_length) == 0
                }) {
                  flags |= flag_installed
                }
              }
              entries.append(
                Entry(
                  mask: mask, start: Int32(line_start), end: Int32(end), base: Int32(max(base_slash + 1, line_start)),
                  flags: flags))
            }
            line_start = idx + 1
            mask = 0
            flags = 0
            high_bits = 0
            last_slash = -1
            prev_slash = -1
          }
        }
      }
      initialized = n_bytes
    }
    self.bytes = bytes
    self.entries = entries
    self.hashes = [UInt64](unsafeUninitializedCapacity: entries.count) { out, initialized in
      bytes.withUnsafeBufferPointer { src in
        let n_paths = entries.count, n_chunks = max(1, min(64, n_paths / 4096))
        DispatchQueue.concurrentPerform(iterations: n_chunks) { chunk in
          for idx in n_paths * chunk / n_chunks..<n_paths * (chunk + 1) / n_chunks {
            out[idx] = path_hash(UnsafeBufferPointer(rebasing: src[Int(entries[idx].start)..<Int(entries[idx].end)]))
          }
        }
      }
      initialized = entries.count
    }
  }

  var count: Int { entries.count }

  // The app wires its index into RAM: when memory runs short (swap in use), macOS otherwise pages out
  // the ~200 MB while Seek is hidden, and paging it back in stalls the next Cmd+Space and search.
  // Returns mlock's errno, or 0 on success.
  var wired = false
  func wire() -> Int32 {
    wired = true
    let failed = [bytes.withUnsafeBytes(lock), lower.withUnsafeBytes(lock), entries.withUnsafeBytes(lock)].contains(-1)
    return failed ? errno : 0
  }
  private func lock(_ buffer: UnsafeRawBufferPointer) -> Int32 { mlock(buffer.baseAddress, buffer.count) }

  // Discards the pages before malloc frees them: it keeps large freed blocks dirty, so under memory
  // pressure macOS swaps out the old index and swaps it back in when the next load reuses the block.
  deinit {
    let page = Int(vm_page_size)
    for buffer in [bytes.withUnsafeBytes { $0 }, lower.withUnsafeBytes { $0 }, entries.withUnsafeBytes { $0 }] {
      if wired { munlock(buffer.baseAddress, buffer.count) }
      let address = Int(bitPattern: buffer.baseAddress)
      let start = (address + page - 1) / page * page, end = (address + buffer.count) / page * page
      if end > start { madvise(UnsafeMutableRawPointer(bitPattern: start), end - start, MADV_FREE) }
    }
  }

  func path(_ idx: Int) -> String {
    let entry = entries[idx]
    return String(decoding: bytes[Int(entry.start)..<Int(entry.end)], as: UTF8.self)
  }

  func is_dir(_ idx: Int) -> Bool { bytes[Int(entries[idx].end)] == 47 }
}

// === Query filters ===

// Filter tokens are parsed out of the query, the remaining words are the fuzzy text. All
// filters fold case like the fuzzy terms:
//   .pdf .png       the name ends in one of these extensions (OR), folders too (.app, .config)
//   kind:image      one of a kind's extensions (kind_extensions); kind:im works while typing
//   dir: file:      only folders / only files; dir:foo is dir: plus the word foo
//   in:~/Documents  the parent folder path starts with this (~ expanded; in:~/Doc works too)
//   in:dotfiles     no leading ~ or /: the parent folder path contains it (in:dev/blog works)
//   mod:7d          modified within the last 7 days (h, d, w, mo, y)
//   >100mb <2k      files larger / smaller than this (b, k, m, g, decimal like Finder), never folders
//   -draft -.pdf    leave out paths containing the word, or matching .ext, kind: or in:
// Both in: forms match only what is inside a folder, never the folder itself. Several in: filters
// must all hold. A filter still being typed (in:, mod:, >, -) filters nothing. With age or size
// filters and no words, results come newest (mod:) or largest first rather than by name.
struct QueryFilter: Equatable {
  var extensions: [[UInt8]] = []  // with the leading dot
  var want_dir: Bool?  // nil: files and folders
  var prefixes: [[UInt8]] = []
  var parent_substrings: [[UInt8]] = []
  var path_substrings: [[UInt8]] = []  // anywhere in the path: only in `excluded` (-word)
  var excluded: [QueryFilter] = []  // path conditions (no stat or dir:) of - tokens
  var max_age: Double?  // seconds
  var min_size: Double?  // bytes
  var max_size: Double?
  var needs_stat: Bool { max_age != nil || min_size != nil || max_size != nil }
  var is_empty: Bool { self == QueryFilter() }

  // Whether every path this filter accepts, `wider` accepts too (so narrowing may reuse its
  // matches): each of its conditions holds here as well or more strictly, as when typing goes on
  // from "in:~/d" to "in:~/dev .pdf" or adds words after an expensive "mod:7d".
  func implies(_ wider: QueryFilter) -> Bool {
    (wider.want_dir == nil || wider.want_dir == want_dir)
      && (wider.extensions.isEmpty || !extensions.isEmpty && extensions.allSatisfy(wider.extensions.contains))
      && wider.prefixes.allSatisfy { old in prefixes.contains { $0.starts(with: old) } }
      && wider.parent_substrings.allSatisfy { old in parent_substrings.contains { $0.firstRange(of: old) != nil } }
      && wider.excluded.allSatisfy(excluded.contains)
      && max_age ?? .infinity <= wider.max_age ?? .infinity && max_size ?? .infinity <= wider.max_size ?? .infinity
      && min_size ?? 0 >= wider.min_size ?? 0
  }
}

// A unit is required, so "mod:1" and ">10" (on the way to "mod:12h" and ">100mb") filter nothing yet
// rather than starting a full stat sweep.
let age_units: [Substring: Double] = ["h": 3600, "d": 86400, "w": 604800, "mo": 2_592_000, "y": 31_536_000]
let size_units: [Substring: Double] = ["b": 1, "k": 1e3, "kb": 1e3, "m": 1e6, "mb": 1e6, "g": 1e9, "gb": 1e9]

// kind:<name> stands for these extensions (folded, with the leading dot).
let kind_extensions: [String: [[UInt8]]] = [
  "image": "jpg jpeg png gif heic heif webp avif tif tiff bmp svg ico psd dng raw cr2 cr3 nef arw",
  "video": "mp4 mov m4v mkv webm avi wmv flv mpg mpeg 3gp mts",
  "audio": "mp3 m4a aac wav aif aiff flac ogg opus wma calf",
  "doc": "pdf doc docx pages odt rtf txt md tex epub key ppt pptx numbers xls xlsx csv",
  "code":
    "swift py ipynb js ts jsx tsx svelte vue rs go c h cc cpp hpp m java kt rb php sh zsh lua r sql css scss html json yaml yml toml",
  "archive": "zip tar gz tgz bz2 xz zst 7z rar dmg iso",
].mapValues { $0.split(separator: " ").map { Array(".\($0)".utf8) } }

// "7d" -> 7 * 86400 with units ["d": 86400]; nil unless a number and a known unit
func parse_quantity(_ text: Substring, _ units: [Substring: Double]) -> Double? {
  let number = text.prefix { $0.isNumber || $0 == "." }
  guard let value = Double(number), let unit = units[text.dropFirst(number.count)] else { return nil }
  return value * unit
}

// Whitespace-separated tokens, where "\ " (as terminals escape pasted paths, and Tab writes in:
// folders) is a space inside one. query_text joins tokens back with those escapes.
func query_tokens(_ query: String) -> [String] {
  query.replacingOccurrences(of: "\\ ", with: "\u{0}").split(whereSeparator: \.isWhitespace).map {
    $0.replacingOccurrences(of: "\u{0}", with: " ")
  }
}
func query_text(_ tokens: [String]) -> String {
  tokens.map { $0.replacingOccurrences(of: " ", with: "\\ ") }.joined(separator: " ")
}

// The in: token for a folder, with ~ for the home folder.
func in_token(_ folder: String) -> String {
  let home = NSHomeDirectory()
  let shown = folder == home || folder.hasPrefix(home + "/") ? "~" + folder.dropFirst(home.count) : folder
  return "in:" + shown + (shown.hasSuffix("/") ? "" : "/")
}

// Tab on a folder result: search inside it, keeping the query's filters but not the words that
// found the folder. Shift+Tab: the last absolute in: steps up a folder (nil if there is none).
func drill_query(_ query: String, into folder: String) -> String {
  let kept = query_tokens(query).filter { parse_query($0).text.isEmpty && !$0.lowercased().hasPrefix("in:") }
  return query_text([in_token(folder)] + kept) + " "
}
func parent_query(_ query: String) -> String? {
  var tokens = query_tokens(query)
  guard let pos = tokens.lastIndex(where: { $0 == "in:~" || $0.hasPrefix("in:~/") || $0.hasPrefix("in:/") }) else {
    return nil
  }
  var folder = String(tokens[pos].dropFirst(3))
  if folder == "~" || folder.hasPrefix("~/") { folder = NSHomeDirectory() + folder.dropFirst() }
  while folder.count > 1 && folder.hasSuffix("/") { folder.removeLast() }
  tokens[pos] = in_token((folder as NSString).deletingLastPathComponent)
  return query_text(tokens) + " "
}

struct ParsedQuery {
  let text: String  // the fuzzy words, filters removed
  let filter: QueryFilter
}

func parse_query(_ query: String) -> ParsedQuery {
  var filter = QueryFilter()
  var words: [String] = []
  for token in query_tokens(query) {
    let lowered = token.lowercased()
    if token.first == "-" {  // a bare - (still being typed) excludes nothing
      if token == "-." { continue }  // nor -. on the way to -.pdf, which would exclude every dotted path
      let inner = parse_query(query_text([String(token.dropFirst())]))
      var excluded = QueryFilter(
        extensions: inner.filter.extensions, prefixes: inner.filter.prefixes,
        parent_substrings: inner.filter.parent_substrings)
      if !inner.text.isEmpty { excluded.path_substrings.append(Array(inner.text.flatMap(fold_cluster))) }
      if !excluded.is_empty { filter.excluded.append(excluded) }
    } else if lowered.hasPrefix("dir:") || lowered.hasPrefix("file:") {
      filter.want_dir = lowered.hasPrefix("dir:")
      let rest = token.drop { $0 != ":" }.dropFirst()
      if !rest.isEmpty { words.append(String(rest)) }
    } else if lowered.hasPrefix("in:") {
      var value = String(token.dropFirst(3))
      if value == "~" || value.hasPrefix("~/") {
        value = NSHomeDirectory() + "/" + value.dropFirst(min(2, value.count))
      }
      let folded = Array(value.flatMap(fold_cluster))
      if value.hasPrefix("/") {
        filter.prefixes.append(folded)
      } else if !value.isEmpty {
        filter.parent_substrings.append(folded)
      }  // a bare in: (still being typed) filters nothing
    } else if lowered.hasPrefix("kind:") {
      let name = lowered.dropFirst(5)
      let kinds = kind_extensions.filter { !name.isEmpty && $0.key.hasPrefix(name) }
      if kinds.count == 1, let kind = kinds.first { filter.extensions += kind.value }  // kind:a is ambiguous
    } else if lowered.hasPrefix("mod:") {
      filter.max_age = parse_quantity(lowered.dropFirst(4), age_units)
    } else if lowered.first == ">" || lowered.first == "<" {
      guard let size = parse_quantity(lowered.dropFirst(), size_units) else { continue }
      if lowered.first == ">" { filter.min_size = size } else { filter.max_size = size }
    } else if token.count > 1 && token.first == "." && !token.contains("/")
      && token.contains(where: { $0.isLetter || $0.isNumber })
    {
      filter.extensions.append(Array(token.flatMap(fold_cluster)))
    } else {
      words.append(token)
    }
  }
  // a folder's size isn't its contents', so size filters mean files, whether before or after dir:
  if filter.min_size != nil || filter.max_size != nil { filter.want_dir = false }
  return ParsedQuery(text: words.joined(separator: " "), filter: filter)
}

// End of needle matched at lower[pos...] before hi, skipping the 0 bytes fold_path pads NFD letters
// with (folded "u\u{308}" is "ü" plus a 0), or nil.
func padded_match(_ lower: UnsafePointer<UInt8>, _ pos: Int, _ hi: Int, _ needle: [UInt8]) -> Int? {
  var pos = pos
  for byte in needle {
    while pos < hi && lower[pos] == 0 { pos += 1 }
    if pos == hi || lower[pos] != byte { return nil }
    pos += 1
  }
  return pos
}

@inline(__always) func filter_accepts(_ filter: QueryFilter, lower: UnsafePointer<UInt8>, entry: Entry, is_dir: Bool)
  -> Bool
{
  if let want_dir = filter.want_dir, want_dir != is_dir { return false }
  let start = Int(entry.start), end = Int(entry.end), base = Int(entry.base)
  if !path_accepts(filter, lower, start, base, end) { return false }
  // indexed: contains copies each filter, and those retains contend across threads (~30x slower)
  for idx in filter.excluded.indices where path_accepts(filter.excluded[idx], lower, start, base, end) { return false }
  return true
}

// The filter's path conditions: extensions, in: and -word substrings.
@inline(__always) func path_accepts(
  _ filter: QueryFilter, _ lower: UnsafePointer<UInt8>, _ start: Int, _ base: Int, _ end: Int
) -> Bool {
  let accepted =
    (filter.extensions.isEmpty
      || filter.extensions.contains { $0.count <= end - base && memcmp(lower + end - $0.count, $0, $0.count) == 0 })
    && filter.prefixes.allSatisfy { $0.count <= base - start && memcmp(lower + start, $0, $0.count) == 0 }
    && filter.parent_substrings.allSatisfy { memmem(lower + start, base - start, $0, $0.count) != nil }
    && filter.path_substrings.allSatisfy { memmem(lower + start, end - start, $0, $0.count) != nil }
  return accepted
    || memchr(lower + start, 0, end - start) != nil && padded_path_accepts(filter, lower, start, base, end)
}

// path_accepts for the ~0.5% of paths with NFD padding, comparing through it with padded_match.
func padded_path_accepts(_ filter: QueryFilter, _ lower: UnsafePointer<UInt8>, _ start: Int, _ base: Int, _ end: Int)
  -> Bool
{
  let ends_with = { (ext: [UInt8]) in
    (base..<end).contains { pos in
      padded_match(lower, pos, end, ext).map { stop in (stop..<end).allSatisfy { lower[$0] == 0 } } ?? false
    }
  }
  return (filter.extensions.isEmpty || filter.extensions.contains(where: ends_with))
    && filter.prefixes.allSatisfy { padded_match(lower, start, base, $0) != nil }
    && filter.parent_substrings.allSatisfy { needle in
      (start..<base).contains { padded_match(lower, $0, base, needle) != nil }
    }
    && filter.path_substrings.allSatisfy { needle in
      (start..<end).contains { padded_match(lower, $0, end, needle) != nil }
    }
}

// Age and size filters stat the path, so they run only on paths that pass everything else. Nil if
// they reject it, else its rank for queries without words: newer (with mod:) or larger is higher.
func stat_rank(_ filter: QueryFilter, path: UnsafePointer<CChar>, now: Double) -> Int32? {
  var info = stat()
  if lstat(path, &info) != 0 { return nil }
  let size = Double(info.st_size), age = now - Double(info.st_mtimespec.tv_sec)
  if let max_age = filter.max_age, age > max_age { return nil }
  if size < filter.min_size ?? 0 || size > filter.max_size ?? .infinity { return nil }
  // within ±2e9 seconds (dates past 2033 or before 1906), leaving room for the bonuses added later
  return filter.max_age != nil ? Int32(max(-2e9, min(2e9, -age))) : Int32(log2(size + 1) * 1_000_000)
}

// === Matching ===

final class Generation: @unchecked Sendable {
  private let lock = NSLock()
  private var value = 0
  func next() -> Int { lock.lock(); defer { lock.unlock() }; value += 1; return value }
  func current() -> Int { lock.lock(); defer { lock.unlock() }; return value }
}

struct Hit { let idx: Int32; let score: Int32; let length: Int32 }

// Total order on hits (score, then shorter path, then index order) so results don't depend on
// how the paths were split into parallel chunks.
@inline(__always) func ranks_before(_ lhs: Hit, _ rhs: Hit) -> Bool {
  if lhs.score != rhs.score { return lhs.score > rhs.score }
  if lhs.length != rhs.length { return lhs.length < rhs.length }
  return lhs.idx < rhs.idx
}

// Binary heap with the worst-ranked hit at the root, for keeping the best `keep` hits per chunk.
@inline(__always) func heap_push(_ heap: inout [Hit], _ hit: Hit) {
  heap.append(hit)
  var child = heap.count - 1
  while child > 0 {
    let parent = (child - 1) / 2
    if !ranks_before(heap[parent], heap[child]) { break }
    heap.swapAt(parent, child)
    child = parent
  }
}

@inline(__always) func heap_replace_worst(_ heap: inout [Hit], _ hit: Hit) {
  heap[0] = hit
  var parent = 0
  while true {
    var worst = parent
    let left = 2 * parent + 1, right = left + 1
    if left < heap.count && ranks_before(heap[worst], heap[left]) { worst = left }
    if right < heap.count && ranks_before(heap[worst], heap[right]) { worst = right }
    if worst == parent { return }
    heap.swapAt(parent, worst)
    parent = worst
  }
}

func query_terms(_ query: String) -> [[UInt8]] {
  query.split(whereSeparator: \.isWhitespace).map { Array($0.flatMap(fold_cluster).prefix(64)) }
}

@inline(__always) func is_separator(_ byte: UInt8) -> Bool {
  byte == 47 || byte == 95 || byte == 45 || byte == 46 || byte == 32  // / _ - . space
}

// Score one query term against one path, or nil if the term is not a subsequence of it.
// Matching runs right to left so letters land in the file name rather than parent folders.
// Bonuses: word starts, consecutive letters, term inside the file name, term as a
// contiguous substring of the file name (more if at its start).
@inline(__always) func score_term(
  _ term: UnsafeBufferPointer<UInt8>, lower: UnsafePointer<UInt8>, orig: UnsafePointer<UInt8>,
  start: Int, end: Int, base: Int, positions: UnsafeMutablePointer<Int>
) -> Int32? {
  var term_idx = term.count - 1
  var pos = end - 1
  while pos >= start && term_idx >= 0 {
    if lower[pos] == term[term_idx] {
      positions[term_idx] = pos
      term_idx -= 1
    }
    pos -= 1
  }
  if term_idx >= 0 { return nil }
  // The backward scan takes each letter's rightmost copy, so "report" in report.txt would end on
  // the t of .txt. Keep its start (the rightmost possible one, inside the file name) and move each
  // later letter to its first copy after the previous one, which can only tighten the match.
  for term_pos in 1..<max(1, term.count) {
    var pos = positions[term_pos - 1] + 1
    while lower[pos] != term[term_pos] { pos += 1 }
    positions[term_pos] = pos
  }

  var score = 0
  var prev = -2
  for term_pos in 0..<term.count {
    let match_pos = positions[term_pos]
    score += 10
    if match_pos == start || is_separator(lower[match_pos - 1]) {
      score += 25
    } else if orig[match_pos] >= 65 && orig[match_pos] <= 90 && orig[match_pos - 1] >= 97
      && orig[match_pos - 1] <= 122
    {
      score += 20  // camelCase boundary
    }
    if prev >= 0 {
      var next = prev + 1
      while lower[next] == 0 { next += 1 }  // padding of a folded letter (stops at match_pos)
      if match_pos == next { score += 20 } else { score -= min(match_pos - next, 15) }
    }
    prev = match_pos
  }
  if positions[0] >= base { score += 40 }

  // contiguous substring of the file name, skipping the padding of folded letters
  var offset = base
  while offset + term.count <= end {
    var pos = offset, term_pos = 0
    while term_pos < term.count && pos < end {
      let byte = lower[pos]
      if byte == term[term_pos] { term_pos += 1 } else if byte != 0 || term_pos == 0 { break }
      pos += 1
    }
    if term_pos == term.count {
      while pos < end && lower[pos] == 0 { pos += 1 }
      score += offset == base ? 90 : 60
      if offset == base && pos == end { score += 50 }  // exact file name
      break
    }
    offset += 1
  }
  return Int32(score)
}

// Small boost for recently modified paths, read live with lstat. Hidden and Library paths get
// none: logs and app state change constantly without the user touching them.
func recency_bonus(_ index: PathIndex, _ idx: Int, now: TimeInterval) -> Int32 {
  if index.entries[idx].flags & (flag_hidden | flag_library) != 0 { return 0 }
  var info = stat()
  if lstat(index.path(idx), &info) != 0 { return 0 }
  let age = now - TimeInterval(info.st_mtimespec.tv_sec)
  if age < 0 { return 0 }  // future mtimes (bad clocks, archives) are not recent
  return age < 86400 ? 30 : age < 7 * 86400 ? 20 : age < 30 * 86400 ? 10 : 0
}

// Folders holding a git repository are projects: +35 lifts them above same-name folders even when
// those were modified more recently (recency adds at most 30). index.sh skips .git, so this checks
// live, like recency_bonus, and only for the re-ranked top candidates.
func project_bonus(_ index: PathIndex, _ idx: Int) -> Int32 {
  var info = stat()
  return index.is_dir(idx) && lstat(index.path(idx) + "/.git", &info) == 0 ? 35 : 0
}

struct SearchResult {
  let hits: [Hit]  // best `limit` matches, ranked
  let matches: [Int32]  // every matching path index, ascending
}

// Ranks paths matching all query terms and the filter, or returns nil if a newer search started
// meanwhile. `candidates` (ascending path indices) restricts the scan to an earlier query's matches
// that contain all of this one's (see NarrowingSearch).
func search(
  _ index: PathIndex, terms: [[UInt8]], filter: QueryFilter, limit: Int, candidates: [Int32]?, boosts: Boosts?,
  generation: Generation, gen: Int
) -> SearchResult? {
  if terms.isEmpty && filter.is_empty {
    return SearchResult(hits: Array((boosts?.recent ?? []).prefix(limit)), matches: [])
  }
  let has_filter = !filter.is_empty
  let by_stat = terms.isEmpty && filter.needs_stat  // newest or largest first, see stat_rank
  let query_mask = terms.joined().reduce(UInt64(0)) { $0 | char_bits[Int($1)] }
  let keep = limit * 3  // candidates for the recency and project re-rank, which can lift a hit by at most 65
  let use_candidates = candidates != nil
  let n_items = candidates?.count ?? index.count
  let n_chunks = max(1, min(256, n_items / 2048))
  var chunk_hits = [[Hit]](repeating: [], count: n_chunks)
  var chunk_matches = [[Int32]](repeating: [], count: n_chunks)
  let term_bufs = terms.map { term in
    let ptr = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: term.count)
    _ = ptr.initialize(from: term)
    return UnsafeBufferPointer(ptr)
  }
  defer { term_bufs.forEach { $0.deallocate() } }
  let bonus = boosts?.bonus ?? []
  let now = Date().timeIntervalSince1970

  index.lower.withUnsafeBufferPointer { lower_buf in
    index.bytes.withUnsafeBufferPointer { orig_buf in
      index.entries.withUnsafeBufferPointer { entries in
        (candidates ?? []).withUnsafeBufferPointer { cands in
          chunk_hits.withUnsafeMutableBufferPointer { out_hits in
            chunk_matches.withUnsafeMutableBufferPointer { out_matches in
              DispatchQueue.concurrentPerform(iterations: n_chunks) { chunk in
                let lo = n_items * chunk / n_chunks
                let hi = n_items * (chunk + 1) / n_chunks
                let positions = UnsafeMutablePointer<Int>.allocate(capacity: 64)
                let path_buf = UnsafeMutablePointer<CChar>.allocate(capacity: Int(PATH_MAX) + 1)
                defer {
                  positions.deallocate()
                  path_buf.deallocate()
                }
                var hits: [Hit] = []
                hits.reserveCapacity(keep)
                var matches: [Int32] = []
                for item in lo..<hi {
                  if item & 4095 == 0 && generation.current() != gen { return }
                  let path_idx = use_candidates ? Int(cands[item]) : item
                  let entry = entries[path_idx]
                  if entry.mask & query_mask != query_mask { continue }
                  if has_filter
                    && !filter_accepts(
                      filter, lower: lower_buf.baseAddress!, entry: entry, is_dir: orig_buf[Int(entry.end)] == 47)
                  {
                    continue
                  }
                  let start = Int(entry.start), end = Int(entry.end)
                  var total: Int32 = 0
                  var matched = true
                  for term in term_bufs {
                    guard
                      let term_score = score_term(
                        term, lower: lower_buf.baseAddress!, orig: orig_buf.baseAddress!, start: start, end: end,
                        base: Int(entry.base), positions: positions)
                    else {
                      matched = false
                      break
                    }
                    total += term_score
                  }
                  if !matched { continue }
                  if filter.needs_stat {
                    let length = min(end - start, Int(PATH_MAX))
                    memcpy(path_buf, orig_buf.baseAddress! + start, length)
                    path_buf[length] = 0
                    guard let rank = stat_rank(filter, path: path_buf, now: now) else { continue }
                    if by_stat { total = rank }
                  }
                  matches.append(Int32(path_idx))
                  // tens of points: next to a stat rank (seconds, or 1e6 per size doubling) these only break ties
                  total -= Int32((end - start) / 10)  // prefer shorter, shallower paths
                  if entry.flags & flag_app != 0 { total += 40 }
                  if entry.flags & flag_installed != 0 { total += 40 }
                  if entry.flags & flag_hidden != 0 { total -= 25 }
                  if entry.flags & flag_library != 0 { total -= 20 }
                  if !bonus.isEmpty { total += Int32(bonus[path_idx]) }
                  let hit = Hit(idx: Int32(path_idx), score: total, length: Int32(end - start))
                  if hits.count < keep {
                    heap_push(&hits, hit)
                  } else if ranks_before(hit, hits[0]) {
                    heap_replace_worst(&hits, hit)
                  }
                }
                out_hits[chunk] = hits
                out_matches[chunk] = matches
              }
            }
          }
        }
      }
    }
  }
  if generation.current() != gen { return nil }
  let ranked = chunk_hits.joined().sorted(by: ranks_before).prefix(keep).map { hit in
    let idx = Int(hit.idx)
    let bonus = recency_bonus(index, idx, now: now) + project_bonus(index, idx)
    return Hit(idx: hit.idx, score: hit.score + bonus, length: hit.length)
  }
  return SearchResult(
    hits: Array(ranked.sorted(by: ranks_before).prefix(limit)), matches: Array(chunk_matches.joined()))
}

// A pasted path (absolute, ~, or with a terminal's "\\ " escapes) that the index has goes first,
// matched like filters (case-insensitively, through NFD padding), so "/applications" pins
// /Applications. Paths not indexed yet just search as text: FSEvents reindexes within seconds.
func pin_pasted_path(_ query: String, _ index: PathIndex, _ hits: [Hit], limit: Int) -> [Hit] {
  var path = query.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "\\ ", with: " ")
  if path == "~" || path.hasPrefix("~/") { path = NSHomeDirectory() + path.dropFirst() }
  while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
  guard path.hasPrefix("/") else { return hits }
  let target = Array(path.flatMap(fold_cluster))
  let found = index.lower.withUnsafeBufferPointer { lower in
    index.entries.firstIndex { entry in
      let start = Int(entry.start), end = Int(entry.end)
      return end - start >= target.count && lower[start + 1] == target[min(1, target.count - 1)]
        && padded_match(lower.baseAddress!, start, end, target).map { stop in
          (stop..<end).allSatisfy { lower[$0] == 0 }
        } == true
    }
  }
  guard let found else { return hits }
  return [Hit(idx: Int32(found), score: 0, length: 0)] + hits.filter { $0.idx != found }.prefix(limit - 1)
}

// Byte offsets (into index.bytes) of the letters the query terms matched in one path.
func match_offsets(_ index: PathIndex, idx: Int, query: String) -> Set<Int> {
  let entry = index.entries[idx]
  var offsets = Set<Int>()
  let positions = UnsafeMutablePointer<Int>.allocate(capacity: 64)
  defer { positions.deallocate() }
  index.lower.withUnsafeBufferPointer { lower_buf in
    index.bytes.withUnsafeBufferPointer { orig_buf in
      for term in query_terms(query) {
        term.withUnsafeBufferPointer { term_buf in
          if score_term(
            term_buf, lower: lower_buf.baseAddress!, orig: orig_buf.baseAddress!, start: Int(entry.start),
            end: Int(entry.end), base: Int(entry.base), positions: positions) != nil
          {
            offsets.formUnion((0..<term.count).map { positions[$0] })
          }
        }
      }
    }
  }
  return offsets
}

// Matches of earlier queries that narrow to the current one: if the current filter implies an
// earlier query's and each of its terms prefixes the term at the same position now, every current
// match is among its matches, so a keystroke only rescans those. Used on the UI's search_queue and the CLI.
struct NarrowingSearch {
  var index: PathIndex?
  var stack: [(filter: QueryFilter, terms: [[UInt8]], matches: [Int32])] = []

  mutating func run(
    _ index: PathIndex, query: String, limit: Int, boosts: Boosts?, generation: Generation, gen: Int
  ) -> SearchResult? {
    let parsed = parse_query(query)
    let terms = query_terms(parsed.text), filter = parsed.filter
    if self.index !== index {
      stack = []
      self.index = index
    }
    while let last = stack.last,
      !(filter.implies(last.filter) && last.terms.count <= terms.count
        && zip(last.terms, terms).allSatisfy { $1.starts(with: $0) })
    {
      stack.removeLast()
    }
    guard
      let result = search(
        index, terms: terms, filter: filter, limit: limit, candidates: stack.last?.matches, boosts: boosts,
        generation: generation, gen: gen)
    else { return nil }
    if !(terms.isEmpty && filter.is_empty) && (stack.last?.terms != terms || stack.last?.filter != filter) {
      stack.append((filter, terms, result.matches))
    }
    return result
  }
}

// === Frecency and app boosts ===

// Scores in search() are ~10-30 per matched letter plus 25 word start, 40 term in the file name,
// 60-90 contiguous substring of the file name, 50 exact file name. Boosts are added to the score
// inside the scan (not only in the top-K re-rank), so a boosted path can't be cut before it.
let default_usage_path = "\(NSHomeDirectory())/.cache/seek/usage.json"
let max_usage_entries = 1000
let max_recent = 10
// 20 per doubling of frecency, capped at 60: one fresh open = 20, three = 40, seven = 60. Enough
// to beat a word-start (25), name-start vs mid-name (30) or exact-name (50) edge, never a
// contiguous file-name match over a scattered subsequence (~110: "rpt" in rpt.txt vs report.txt).
let frecency_scale = 20.0
let frecency_max_bonus = 60.0
let frecency_half_life_days = 14.0

struct Usage: Codable {
  var count: Int
  var last: TimeInterval  // seconds since 1970 of the latest open
}

// Opens per path, weighted by recency: each open counts half as much 14 days later.
func frecency(_ usage: Usage, now: TimeInterval) -> Double {
  Double(usage.count) * pow(0.5, max(0, now - usage.last) / 86400 / frecency_half_life_days)
}

func frecency_bonus(_ usage: Usage, now: TimeInterval) -> Int16 {
  Int16(min(frecency_max_bonus, (frecency_scale * log2(1 + frecency(usage, now: now))).rounded()))
}

// Usage store, without paths that no longer exist. A missing file is an empty store.
func load_usage(_ path: String) throws -> [String: Usage] {
  if !FileManager.default.fileExists(atPath: path) { return [:] }
  let usage = try JSONDecoder().decode([String: Usage].self, from: Data(contentsOf: URL(fileURLWithPath: path)))
  return usage.filter { path, _ in
    var info = stat()
    return lstat(path, &info) == 0
  }
}

func save_usage(_ usage: [String: Usage], to path: String) throws {
  try FileManager.default.createDirectory(
    atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
  let encoder = JSONEncoder()
  encoder.outputFormatting = .sortedKeys
  try encoder.encode(usage).write(to: URL(fileURLWithPath: path), options: .atomic)
}

// Counts one open of path, dropping the least frecent entries beyond max_usage_entries.
func record_usage(_ usage: inout [String: Usage], path: String, now: TimeInterval) {
  usage[path, default: Usage(count: 0, last: now)].count += 1
  usage[path]?.last = now
  if usage.count <= max_usage_entries { return }
  let ranked = usage.sorted { frecency($0.value, now: now) > frecency($1.value, now: now) }
  usage = Dictionary(uniqueKeysWithValues: ranked.prefix(max_usage_entries).map { ($0.key, $0.value) })
}

// FNV-1a of a path's bytes: finds usage paths in the index and indexed paths for the live watcher.
@inline(__always) func path_hash(_ bytes: UnsafeBufferPointer<UInt8>) -> UInt64 {
  var hash: UInt64 = 0xcbf2_9ce4_8422_2325  // FNV-1a
  for byte in bytes { hash = (hash ^ UInt64(byte)) &* 0x100_0000_01b3 }
  return hash
}

struct Boosts {
  let bonus: [Int16]  // frecency bonus per path index
  let recent: [Hit]  // what an empty query shows: indexed paths that still exist, most recently opened first
}

// One pass over the index's hashes, then bytes on a hash match, so no per-path strings are built. Nil without usage. Opened paths missing from the index (newer than the last reindex) get
// no boost and are not listed as recent until the next reindex.
func make_boosts(_ index: PathIndex, usage: [String: Usage], now: TimeInterval) -> Boosts? {
  if usage.isEmpty { return nil }
  var by_hash: [UInt64: [(bytes: [UInt8], usage: Usage)]] = [:]
  var maybe_used = [Bool](repeating: false, count: 1 << 16)  // by low hash bits: skips ~all dictionary lookups
  for (path, entry) in usage {
    let path_bytes = Array(path.utf8)
    let hash = path_bytes.withUnsafeBufferPointer(path_hash)
    by_hash[hash, default: []].append((path_bytes, entry))
    maybe_used[Int(hash & 0xffff)] = true
  }
  var bonus = [Int16](repeating: 0, count: index.count)
  var opened: [(idx: Int32, last: TimeInterval)] = []
  for (idx, hash) in index.hashes.enumerated() {
    guard maybe_used[Int(hash & 0xffff)], let bucket = by_hash[hash] else { continue }
    let entry = index.entries[idx]
    for (candidate, usage) in bucket where candidate.elementsEqual(index.bytes[Int(entry.start)..<Int(entry.end)]) {
      bonus[idx] += frecency_bonus(usage, now: now)
      opened.append((Int32(idx), usage.last))
    }
  }
  let recent = opened.sorted { $0.last > $1.last }.lazy.map(\.idx).filter { idx in
    var info = stat()
    return lstat(index.path(Int(idx)), &info) == 0
  }.prefix(max_recent).map { idx in
    let entry = index.entries[Int(idx)]
    return Hit(idx: idx, score: 0, length: entry.end - entry.start)
  }
  return Boosts(bonus: bonus, recent: Array(recent))
}

// === Calculator ===

// Answers arithmetic and unit conversions typed into the search field, shown above the files.
// Recursive descent; ^ (or **) is right-associative and binds tighter than unary minus (-2^2 = -4):
//   expr    := term (("+" | "-") term)*
//   term    := unary (("*" | "×" | "/" | "÷" | "%") unary)*
//   unary   := ("-" | "+") unary | power
//   power   := primary (("^" | "**") unary)?
//   primary := number | pi | e | tau | func "(" expr ")" | "(" expr ")"
//   convert := expr unit ("in" | "to" | "as" | "->") unit
// Only a query using an operator or function counts, so bare numbers and file names ("2026 - Acme")
// stay file searches; a leading "=" forces it ("=pi"). Numbers with leading zeros ("2026-01-15")
// are dates or file names, not numbers. Division by zero, overflow and NaN give no answer.

enum CalcToken { case number(Double), name(String), op(String) }

let calc_ops: [Character: String] = [
  "+": "+", "-": "-", "−": "-", "*": "*", "×": "*", "/": "/", "÷": "/", "%": "%", "^": "^", "(": "(", ")": ")",
]

func calc_tokens(_ text: String) -> [CalcToken]? {
  let chars = Array(text)
  let is_digit = { (char: Character) in char.isASCII && char.isNumber }
  var tokens: [CalcToken] = []
  var pos = 0
  while pos < chars.count {
    let char = chars[pos]
    if char.isWhitespace {
      pos += 1
    } else if is_digit(char) || char == "." {
      if char == "0" && pos + 1 < chars.count && is_digit(chars[pos + 1]) { return nil }
      var end = pos
      while end < chars.count && (is_digit(chars[end]) || chars[end] == ".") { end += 1 }
      if end < chars.count && (chars[end] == "e" || chars[end] == "E") {  // exponent, only if digits follow
        var exp_end = end + 1
        if exp_end < chars.count && (chars[exp_end] == "+" || chars[exp_end] == "-") { exp_end += 1 }
        if exp_end < chars.count && is_digit(chars[exp_end]) {
          while exp_end < chars.count && is_digit(chars[exp_end]) { exp_end += 1 }
          end = exp_end
        }
      }
      guard let value = Double(String(chars[pos..<end])) else { return nil }  // "1.2.3"
      tokens.append(.number(value))
      pos = end
    } else if char.isLetter {
      var end = pos
      while end < chars.count && chars[end].isLetter { end += 1 }
      tokens.append(.name(String(chars[pos..<end]).lowercased()))
      pos = end
    } else if char == "*" && pos + 1 < chars.count && chars[pos + 1] == "*" {
      tokens.append(.op("^"))
      pos += 2
    } else if let op = calc_ops[char] {
      tokens.append(.op(op))
      pos += 1
    } else {
      return nil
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
  var table: [String: Dimension] = [:]
  func add(_ unit: Dimension, _ names: String...) { for name in names { table[name] = unit } }
  add(UnitLength.nanometers, "nm")
  add(UnitLength.micrometers, "um", "µm", "μm")
  add(UnitLength.millimeters, "mm")
  add(UnitLength.centimeters, "cm")
  add(UnitLength.meters, "m", "meter", "meters", "metre", "metres")
  add(UnitLength.kilometers, "km", "kilometer", "kilometers")
  add(UnitLength.inches, "in", "inch", "inches")
  add(UnitLength.feet, "ft", "foot", "feet")
  add(UnitLength.yards, "yd", "yard", "yards")
  add(UnitLength.miles, "mi", "mile", "miles")
  add(UnitLength.nauticalMiles, "nmi")
  add(UnitLength.lightyears, "ly")
  add(UnitMass.milligrams, "mg")
  add(UnitMass.grams, "g", "gram", "grams")
  add(UnitMass.kilograms, "kg", "kilo", "kilos")
  add(UnitMass.metricTons, "t", "tonne", "tonnes")
  add(UnitMass.ounces, "oz", "ounce", "ounces")
  add(UnitMass.pounds, "lb", "lbs", "pound", "pounds")
  add(UnitMass.stones, "st", "stone")
  add(UnitVolume.milliliters, "ml")
  add(UnitVolume.centiliters, "cl")
  add(UnitVolume.deciliters, "dl")
  add(UnitVolume.liters, "l", "liter", "liters", "litre", "litres")
  add(UnitVolume.cubicMeters, "m³")
  add(UnitVolume.teaspoons, "tsp")
  add(UnitVolume.tablespoons, "tbsp")
  add(UnitVolume.fluidOunces, "floz")
  add(UnitVolume.cups, "cup", "cups")
  add(UnitVolume.pints, "pt", "pint", "pints")
  add(UnitVolume.quarts, "qt", "quart", "quarts")
  add(UnitVolume.gallons, "gal", "gallon", "gallons")
  add(UnitArea.squareMeters, "m²")
  add(UnitArea.squareKilometers, "km²")
  add(UnitArea.squareFeet, "ft²")
  add(UnitArea.acres, "acre", "acres")
  add(UnitArea.hectares, "ha")
  add(UnitTemperature.celsius, "c", "°c", "celsius")
  add(UnitTemperature.fahrenheit, "f", "°f", "fahrenheit")
  add(UnitTemperature.kelvin, "k", "kelvin")
  add(UnitDuration.milliseconds, "ms")
  add(UnitDuration.seconds, "s", "sec", "secs", "second", "seconds")
  add(UnitDuration.minutes, "min", "mins", "minute", "minutes")
  add(UnitDuration.hours, "h", "hr", "hrs", "hour", "hours")
  add(UnitSpeed.kilometersPerHour, "kph", "kmh")
  add(UnitSpeed.milesPerHour, "mph")
  add(UnitSpeed.knots, "kn", "knot", "knots")
  add(UnitEnergy.joules, "j", "joule", "joules")
  add(UnitEnergy.kilojoules, "kj")
  add(UnitEnergy.calories, "cal")
  add(UnitEnergy.kilocalories, "kcal")
  add(UnitEnergy.kilowattHours, "kwh")
  add(UnitPressure.kilopascals, "kpa")
  add(UnitPressure.bars, "bar")
  add(UnitPressure.poundsForcePerSquareInch, "psi")
  add(UnitAngle.degrees, "deg", "°")
  add(UnitAngle.radians, "rad")
  add(UnitInformationStorage.bits, "bit", "bits")
  add(UnitInformationStorage.bytes, "b", "byte", "bytes")
  add(UnitInformationStorage.kilobytes, "kb")
  add(UnitInformationStorage.megabytes, "mb")
  add(UnitInformationStorage.gigabytes, "gb")
  add(UnitInformationStorage.terabytes, "tb")
  add(UnitInformationStorage.kibibytes, "kib")
  add(UnitInformationStorage.mebibytes, "mib")
  add(UnitInformationStorage.gibibytes, "gib")
  add(UnitInformationStorage.tebibytes, "tib")
  add(UnitInformationStorage.kilobits, "Kb")
  add(UnitInformationStorage.megabits, "Mb")
  add(UnitInformationStorage.gigabits, "Gb")
  add(UnitInformationStorage.terabits, "Tb")
  return table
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

// Seek --calc <text>: prints the answer, or exits 1 if the text is not a calculation.
func run_calc_cli(_ text: String) -> Never {
  guard let calculation = calculate(text) else { exit(1) }
  print(calculation.display)
  exit(0)
}

// === Contacts ===

struct Contact: Codable {
  let name: String
  let organization: String
  let detail: [String]  // emails, then phone numbers
  let id: String
  var photo: Data? = nil  // the Contacts thumbnail, if any
}

func fold_words(_ text: String) -> [String] {
  text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    .split { !($0.isLetter || $0.isNumber) }.map(String.init)
}

// Contacts with their name and organization words folded once, not on every keystroke.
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

// The contact whose name or organization has a word starting with each query word, shortest name first.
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
      CNContactThumbnailImageDataKey,
    ]
    .map { $0 as NSString }
  var contacts: [Contact] = []
  try CNContactStore().enumerateContacts(with: CNContactFetchRequest(keysToFetch: keys)) { contact, _ in
    let name = CNContactFormatter.string(from: contact, style: .fullName) ?? contact.organizationName
    if name.isEmpty { return }
    let detail = contact.emailAddresses.map { $0.value as String } + contact.phoneNumbers.map { $0.value.stringValue }
    contacts.append(
      Contact(
        name: name, organization: contact.organizationName, detail: detail, id: contact.identifier,
        photo: contact.thumbnailImageData))
  }
  return fold_contacts(contacts)
}

// Prints "Seek: <message>" to stderr and exits.
func fail(_ message: String, status: Int32 = 1) -> Never {
  FileHandle.standardError.write(Data("Seek: \(message)\n".utf8))
  exit(status)
}

// The argument after `flag`, if any.
func flag_value(_ args: [String], _ flag: String) -> String? {
  guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else { return nil }
  return args[idx + 1]
}

// Seek --contact <query> --contacts <file.json>: prints the matching contact's name and details,
// tab-separated, or exits 1.
func run_contact_cli(_ args: [String]) -> Never {
  guard let query = flag_value(args, "--contact"), let path = flag_value(args, "--contacts") else { exit(2) }
  do {
    let contacts = try JSONDecoder().decode([Contact].self, from: Data(contentsOf: URL(fileURLWithPath: path)))
    guard let contact = match_contact(query, fold_contacts(contacts)) else { exit(1) }
    print(([contact.name] + contact.detail).joined(separator: "\t"))
    exit(0)
  } catch {
    fail("cannot read contacts: \(error)")
  }
}

// === System Settings ===

// A System Settings pane, or a topic inside one from the pane's .searchTerms file (Keyboard > Text
// replacements). The URL opens the pane, at the topic when System Settings knows its anchor.
struct SettingsTopic {
  let title: String
  let pane: String?  // nil for a pane row itself
  let url: URL
  let title_words: [String]
  let keywords: Set<String>  // folded words of the topic's search keywords
}

let settings_extensions_dir = "/System/Library/ExtensionKit/Extensions"

// Panes and their topics, localized, from the Settings extensions in `dir`.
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

// The best topic for a query, ranked by tier: its title starts with the query ("wifi" for Wi-Fi),
// every query word starts a title word, or (2+ words only) each is a title word prefix or a whole
// keyword ("dark mode" for Appearance). Single-word keyword hits ("sign" for PPP, "mail" for iCloud)
// were mostly noise on file queries. Within a tier panes come before topics (Displays over
// Accessibility > Display), then shorter titles. `exact`: the query is the whole title, so the row
// is selected (title prefixes like "cont" for Controls are often file queries).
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

// Seek --setting <query> [--settings-dir <dir>]: prints the matching topic's title, pane, URL and
// whether the query is its exact title, tab-separated, or exits 1.
func run_setting_cli(_ args: [String]) -> Never {
  guard let query = flag_value(args, "--setting") else { exit(2) }
  let topics = load_settings_topics(dir: flag_value(args, "--settings-dir") ?? settings_extensions_dir)
  guard let (topic, exact) = match_setting(query, topics) else { exit(1) }
  print([topic.title, topic.pane ?? "", topic.url.absoluteString, String(exact)].joined(separator: "\t"))
  exit(0)
}

// What the row above the results shows: a calculation (Enter copies it), a contact (Enter opens it
// in Contacts, Cmd+C copies its first email or phone number) or a System Settings pane or topic.
struct Answer {
  let title: String
  let subtitle: String
  let copy: String
  let open: URL?
  let symbol: String
  var image: NSImage? = nil  // shown instead of the symbol: a contact's photo
  let selected_by_default: Bool  // a calculation or a setting typed in full; others only via Up
}

// The image clipped to a circle of `size` points, as Contacts shows photos.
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
      symbol: "plus.forwardslash.minus", selected_by_default: true)
  }
  if let contact = match_contact(query, contacts) {
    return Answer(
      title: contact.name, subtitle: (contact.detail.prefix(2) + ["↩ open in Contacts"]).joined(separator: "  ·  "),
      copy: contact.detail.first ?? contact.name, open: URL(string: "addressbook://\(contact.id)"),
      symbol: "person.crop.circle",
      image: contact.photo.flatMap(NSImage.init(data:)).map { circle_image($0, size: 24) },
      selected_by_default: false)
  }
  guard let (topic, exact) = match_setting(query, settings_topics) else { return nil }
  return Answer(
    title: topic.title,
    subtitle: [topic.pane, "↩ open in System Settings"].compactMap { $0 }.joined(separator: "  ·  "),
    copy: topic.url.absoluteString, open: topic.url, symbol: "gearshape", selected_by_default: exact)
}

// === Content search ===

// A query starting with "?" searches file contents through Spotlight instead of the path index:
// "?invoice 2026" finds files whose text has a word starting with "invoice" and one starting with
// "2026" (case and diacritic insensitive). Words split at anything but letters and digits, as
// Spotlight tokenizes text (punctuation inside a word also makes its query take 30+ s), so they
// need no escaping. Returns the words, or nil for path queries.
func content_words(_ query: String) -> [Substring]? {
  let trimmed = query.drop(while: \.isWhitespace)
  guard trimmed.first == "?" else { return nil }
  return trimmed.dropFirst().split { !($0.isLetter || $0.isNumber) }
}

func content_expression(_ words: [Substring]) -> String {
  words.map { "kMDItemTextContent == \"\($0)*\"cdw" }.joined(separator: " && ")
}

// Starts mdfind (looked up on PATH) for the words. Terminating the returned process (a newer
// query did) ends collect_content_paths early.
func launch_content_search(_ words: [Substring]) throws -> Process {
  let process = Process()
  process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
  process.arguments = ["mdfind", "-0", content_expression(words)]
  process.standardOutput = Pipe()
  process.standardError = Pipe()
  try process.run()
  return process
}

struct ContentSearchError: Error, CustomStringConvertible { let description: String }

// mdfind prints matches in no useful order, so this reads up to 10x `limit` of them (then stops
// mdfind) and keeps the `limit` newest, hidden and Library paths last as in recency_bonus. Returns
// them as a PathIndex so they render like index hits.
func collect_content_paths(_ process: Process, limit: Int) throws -> PathIndex {
  let stdout = (process.standardOutput as! Pipe).fileHandleForReading
  var buffer: [UInt8] = []
  var found: [(path: String, sunk: Bool, mtime: Int)] = []
  while found.count < limit * 10 {
    let chunk = stdout.availableData
    if chunk.isEmpty { break }
    buffer += chunk
    var cursor = 0
    defer { buffer.removeSubrange(..<cursor) }  // once per chunk, not per path
    while found.count < limit * 10, let nul = buffer[cursor...].firstIndex(of: 0) {
      let path = String(decoding: buffer[cursor..<nul], as: UTF8.self)
      cursor = nul + 1
      if path.contains("\n") { continue }  // the index format is one path per line
      var info = stat()
      let exists = lstat(path, &info) == 0
      let is_dir = exists && info.st_mode & S_IFMT == S_IFDIR
      let sunk = path.contains("/.") || path.contains("/Library/")
      found.append((is_dir ? path + "/" : path, sunk, exists ? Int(info.st_mtimespec.tv_sec) : 0))
    }
  }
  if process.isRunning { process.terminate() }  // enough paths
  process.waitUntilExit()
  if process.terminationReason == .exit && process.terminationStatus != 0 {
    let stderr = (process.standardError as! Pipe).fileHandleForReading.readDataToEndOfFile()
    let message = String(decoding: stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    throw ContentSearchError(description: "mdfind failed (\(process.terminationStatus)): \(message)")
  }
  let ranked = found.sorted { lhs, rhs in
    if lhs.sunk != rhs.sunk { return !lhs.sunk }
    if lhs.mtime != rhs.mtime { return lhs.mtime > rhs.mtime }
    return lhs.path < rhs.path
  }
  return PathIndex(bytes: Array(ranked.prefix(limit).map { $0.path + "\n" }.joined().utf8))
}

// The first line of a content hit holding a query word (as a word prefix, ignoring case and
// accents), cut to about `width` characters around it. PDFs are read with PDFKit (first 50 pages),
// other files as text if their first 2 MB have no NUL bytes; anything else gives nil.
func content_snippet(_ path: String, words: [Substring], width: Int = 120) -> String? {
  let url = URL(fileURLWithPath: path)
  let text: String
  if url.pathExtension.lowercased() == "pdf" {
    guard let pdf = PDFDocument(url: url) else { return nil }
    text = (0..<min(pdf.pageCount, 50)).compactMap { pdf.page(at: $0)?.string }.joined(separator: "\n")
  } else {
    guard let handle = try? FileHandle(forReadingFrom: url), let data = try? handle.read(upToCount: 2_000_000),
      !data.contains(0)
    else { return nil }
    text = String(decoding: data, as: UTF8.self)
  }
  for line in text.split(whereSeparator: \.isNewline) {
    for word in words {
      var rest = line.startIndex..<line.endIndex
      while let found = line.range(of: word, options: [.caseInsensitive, .diacriticInsensitive], range: rest) {
        let before = line[..<found.lowerBound]
        if before.last.map({ !($0.isLetter || $0.isNumber) }) ?? true {
          let skip = max(0, before.count - 30)
          return (skip > 0 ? "…" : "") + line.dropFirst(skip).prefix(width).trimmingCharacters(in: .whitespaces)
        }
        rest = found.upperBound..<line.endIndex
      }
    }
  }
  return nil
}

// === CLI ===

func run_cli(_ args: [String]) -> Never {
  let value = { flag_value(args, $0) }
  guard let query = value("--query") else {
    fail(
      "usage: --query <text> [--index <file>] [--limit <n>] [--queries] [--highlight] [--snippets] [--usage <file>]",
      status: 2)
  }
  let index_path = value("--index") ?? default_index_path
  guard let limit = Int(value("--limit") ?? "20"), limit > 0 else {
    fail("--limit must be a positive integer", status: 2)
  }
  if let words = content_words(query) {
    if words.isEmpty { exit(0) }  // a bare "?" lists nothing yet, as in the panel
    do {
      let found = try collect_content_paths(try launch_content_search(words), limit: limit)
      let snippets = args.contains("--snippets")
      for idx in 0..<found.count {
        let snippet = snippets ? "\t" + (content_snippet(found.path(idx), words: words) ?? "") : ""
        print(found.path(idx) + (found.is_dir(idx) ? "/" : "") + snippet)
      }
    } catch {
      fail("content search failed: \(error)")
    }
    exit(0)
  }
  let index: PathIndex
  do {
    index = try PathIndex(path: index_path)
  } catch {
    fail("cannot read index \(index_path): \(error)")
  }
  var usage: [String: Usage] = [:]  // the CLI only reads a usage store when given one
  if let usage_path = value("--usage") {
    do {
      guard FileManager.default.fileExists(atPath: usage_path) else { throw CocoaError(.fileNoSuchFile) }
      usage = try load_usage(usage_path)
    } catch {
      fail("cannot read usage \(usage_path): \(error)")
    }
  }
  let boosts = make_boosts(index, usage: usage, now: Date().timeIntervalSince1970)
  let generation = Generation()
  // --queries runs newline-separated queries in turn through the UI's narrowing (or, with --fresh,
  // each from scratch) and prints each one's results after a "# <query>" line.
  let list_each = args.contains("--queries"), fresh = args.contains("--fresh"), highlight = args.contains("--highlight")
  var narrowing = NarrowingSearch()
  for text in list_each ? query.components(separatedBy: "\n") : [query] {
    if fresh { narrowing = NarrowingSearch() }
    let result = narrowing.run(index, query: text, limit: limit, boosts: boosts, generation: generation, gen: 0)!
    let hits = pin_pasted_path(text, index, result.hits, limit: limit)
    if list_each { print("# \(text)") }
    for hit in hits {
      let idx = Int(hit.idx)
      let shown = highlight ? bracket_matches(index, idx, query: parse_query(text).text) : index.path(idx)
      print(shown + (index.is_dir(idx) ? "/" : ""))
    }
  }
  exit(0)
}

// --highlight: the path with the letters the UI highlights wrapped in [ ].
func bracket_matches(_ index: PathIndex, _ idx: Int, query: String) -> String {
  let entry = index.entries[idx]
  let marked = highlighted(
    index.bytes, Int(entry.start), Int(entry.end), offsets: match_offsets(index, idx: idx, query: query), normal: [:],
    highlight: [.underlineStyle: 1])
  var out = ""
  marked.enumerateAttribute(.underlineStyle, in: NSRange(location: 0, length: marked.length)) { value, range, _ in
    let text = (marked.string as NSString).substring(with: range)
    out += value == nil ? text : "[\(text)]"
  }
  return out
}

// === Row details ===

let byte_formatter = ByteCountFormatter()
let relative_formatter: RelativeDateTimeFormatter = {
  let formatter = RelativeDateTimeFormatter()
  formatter.unitsStyle = .short
  return formatter
}()

// Size (files) or item count (folders, once known) and modification time, read live so they're
// current even if the index isn't. `countable` says the folder's item count is worth loading.
func row_detail(_ path: String, item_count: String?) -> (text: String, missing: Bool, countable: Bool) {
  var info = stat()
  if lstat(path, &info) != 0 { return ("deleted since indexing", true, false) }
  let modified = Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec))
  let age = Date().timeIntervalSince(modified)
  let date_text =
    if age < 60 {
      "just now"
    } else if age < 7 * 86400 {
      relative_formatter.localizedString(for: modified, relativeTo: Date())
    } else if Calendar.current.isDate(modified, equalTo: Date(), toGranularity: .year) {
      modified.formatted(.dateTime.day().month(.abbreviated))
    } else {
      modified.formatted(.dateTime.day().month(.abbreviated).year())
    }
  let file_type = info.st_mode & S_IFMT
  if file_type == S_IFDIR {
    if path.hasSuffix(".app") { return (date_text, false, false) }
    return (item_count.map { "\($0)  ·  \(date_text)" } ?? date_text, false, item_count == nil)
  }
  if file_type == S_IFLNK { return ("symlink  ·  \(date_text)", false, false) }
  return ("\(byte_formatter.string(fromByteCount: Int64(info.st_size)))  ·  \(date_text)", false, false)
}

// Visible (non-hidden) entries of a folder, as Finder counts them, capped since folders can hold
// 100k+ files (~60-360 ms to list).
let max_item_count = 10_000
func item_count(_ path: String) -> String {
  guard let dir = opendir(path) else { return "no access" }
  defer { closedir(dir) }
  var count = 0
  while let entry = readdir(dir), count < max_item_count {
    if entry.pointee.d_name.0 != 46 { count += 1 }  // skips ., .. and dotfiles
  }
  if count == max_item_count { return "\(count.formatted())+ items" }
  return count == 1 ? "1 item" : "\(count.formatted()) items"
}

// Renders bytes[lo..<hi] with matched letters (byte offsets in `offsets`) in the highlight style,
// whole grapheme clusters at a time (a folded NFD letter matches only its first bytes).
func highlighted(
  _ bytes: [UInt8], _ lo: Int, _ hi: Int, offsets: Set<Int>, prefix: String = "",
  normal: [NSAttributedString.Key: Any], highlight: [NSAttributedString.Key: Any]
) -> NSAttributedString {
  let out = NSMutableAttributedString(string: prefix, attributes: normal)
  var run = "", run_highlighted = false, offset = lo
  for cluster in String(decoding: bytes[lo..<hi], as: UTF8.self) {
    let width = cluster.utf8.count
    let is_match = (offset..<offset + width).contains { offsets.contains($0) }
    if is_match != run_highlighted && !run.isEmpty {
      out.append(NSAttributedString(string: run, attributes: run_highlighted ? highlight : normal))
      run = ""
    }
    run_highlighted = is_match
    run.append(cluster)
    offset += width
  }
  out.append(NSAttributedString(string: run, attributes: run_highlighted ? highlight : normal))
  return out
}

// === UI ===

// Cmd+Shift+Backspace, by key code: menu key equivalents for Backspace ignore Shift, so a menu item
// would also take Cmd+Backspace (line delete, or trash in the panel).
func clears_recents(_ event: NSEvent) -> Bool {
  event.keyCode == UInt16(kVK_Delete)
    && event.modifierFlags.intersection([.command, .shift, .option, .control]) == [.command, .shift]
}

final class Panel: NSPanel {
  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { true }
  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    if !clears_recents(event) { return super.performKeyEquivalent(with: event) }
    controller?.clear_recents()
    return true
  }
  // Esc while focus is outside the search field (e.g. after clicking the Quick Look pane)
  var controller: Controller? { delegate as? Controller }
  override func cancelOperation(_ sender: Any?) { controller?.escape() }
  // The system Quick Look panel asks the responder chain who feeds it previews.
  override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }
  override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
    controller?.quick_look_visible = true
    panel.dataSource = controller
    panel.delegate = controller
  }
  override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
    controller?.quick_look_visible = false
    controller?.quick_look_wanted = false  // closed by Quick Look's own button
    panel.dataSource = nil
    panel.delegate = nil
    // Closing Quick Look leaves no key window: hand focus back, or clicking elsewhere would never
    // resign key and hide the panel.
    if isVisible { makeKeyAndOrderFront(nil) }
  }
}

final class ResultCell: NSTableCellView {
  let icon = NSImageView()
  let title = NSTextField(labelWithString: "")
  let subtitle = NSTextField(labelWithString: "")
  let detail = NSTextField(labelWithString: "")
  // Forgets a recent result; space is kept for it on the recents list, where it shows while the row
  // is hovered or selected (ResultRow).
  let remove = NSButton()
  lazy var remove_width = remove.widthAnchor.constraint(equalToConstant: 0)
  var removable = false {
    didSet { remove_width.constant = removable ? 16 : 0 }
  }
  var path = ""

  func show_remove(_ shown: Bool) { remove.isHidden = !(removable && shown) }

  // Icon left, size/date pinned right, name over folder filling the space between. Both text lines
  // stay single-line and truncate (the line break mode lives in the attributed styles below).
  init() {
    super.init(frame: .zero)
    remove.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Remove from recents")
    remove.isBordered = false
    remove.contentTintColor = .tertiaryLabelColor
    remove.refusesFirstResponder = true  // typing stays in the search field
    remove.toolTip = "Remove from recents (⌥⌫)"
    remove.isHidden = true
    detail.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
    detail.alignment = .right
    for label in [title, subtitle] {
      label.maximumNumberOfLines = 1
      label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }
    detail.setContentCompressionResistancePriority(.required, for: .horizontal)
    for view in [icon, title, subtitle, detail, remove] {
      view.translatesAutoresizingMaskIntoConstraints = false
      addSubview(view)
    }
    NSLayoutConstraint.activate([
      icon.widthAnchor.constraint(equalToConstant: 24), icon.heightAnchor.constraint(equalToConstant: 24),
      icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
      icon.centerYAnchor.constraint(equalTo: centerYAnchor),
      remove_width, remove.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
      remove.centerYAnchor.constraint(equalTo: centerYAnchor),
      detail.trailingAnchor.constraint(equalTo: remove.leadingAnchor, constant: -2),
      detail.centerYAnchor.constraint(equalTo: centerYAnchor),
      title.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 10),
      title.trailingAnchor.constraint(equalTo: detail.leadingAnchor, constant: -12),
      title.bottomAnchor.constraint(equalTo: centerYAnchor, constant: 1),
      subtitle.leadingAnchor.constraint(equalTo: title.leadingAnchor),
      subtitle.trailingAnchor.constraint(equalTo: title.trailingAnchor),
      subtitle.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 1),
    ])
  }

  required init?(coder: NSCoder) { fatalError("not used") }
}

// An attributed string's paragraph style overrides the label's own lineBreakMode, so it goes here.
func line_style(_ mode: NSLineBreakMode) -> NSParagraphStyle {
  let style = NSMutableParagraphStyle()
  style.lineBreakMode = mode
  return style
}
let title_style: [NSAttributedString.Key: Any] = [
  .font: NSFont.systemFont(ofSize: 14, weight: .medium), .foregroundColor: NSColor.labelColor,
  .paragraphStyle: line_style(.byTruncatingMiddle),
]
// The accent color itself is too light on the gray panel (~2.9:1 contrast for systemBlue), so
// matched letters use it darkened in light mode (~5.7:1) and lightened in dark mode (~5:1).
let match_color = NSColor(name: nil) { appearance in
  appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    ? NSColor.controlAccentColor.blended(withFraction: 0.25, of: .white) ?? .controlAccentColor
    : NSColor.controlAccentColor.blended(withFraction: 0.35, of: .black) ?? .controlAccentColor
}
let title_match_style = title_style.merging([
  .font: NSFont.systemFont(ofSize: 14, weight: .bold), .foregroundColor: match_color,
]) { $1 }
let subtitle_font = NSFont.systemFont(ofSize: 11)
let subtitle_style: [NSAttributedString.Key: Any] = [
  .font: subtitle_font, .foregroundColor: NSColor.secondaryLabelColor,
  .paragraphStyle: line_style(.byTruncatingHead),
]
let subtitle_match_style = subtitle_style.merging([
  .font: NSFont.systemFont(ofSize: 11, weight: .semibold), .foregroundColor: NSColor.labelColor,
]) { $1 }

// The system font has no "↩", and its fallback glyph (Lucida Grande) sits above the text's middle:
// this baseline offset moves the glyph's middle to half the cap height, level with the words beside it.
let return_arrow_offset: CGFloat = {
  let arrow = NSAttributedString(string: "↩", attributes: [.font: subtitle_font])
  return subtitle_font.capHeight / 2 - CTLineGetImageBounds(CTLineCreateWithAttributedString(arrow), nil).midY
}()

// A subtitle in subtitle_style with each "↩" centered on the text.
func arrow_subtitle(_ text: String) -> NSAttributedString {
  let result = NSMutableAttributedString(string: text, attributes: subtitle_style)
  for range in text.ranges(of: "↩") {
    result.addAttribute(.baselineOffset, value: return_arrow_offset, range: NSRange(range, in: text))
  }
  return result
}

// === Help (Cmd+/) ===

let help_sections: [(title: String, rows: [(syntax: String, meaning: String)])] = [
  (
    "Search",
    [
      ("blog banner", "fuzzy match on names and folders"),
      (".pdf .png", "name ends in one of these"),
      ("kind:image  kind:code", "also video, audio, doc, archive"),
      ("-draft  -.pdf  -in:tmp", "leave out what matches"),
      ("dir:  file:", "only folders / only files"),
      ("in:~/Documents  in:dev/blog", "inside a folder (full or partial path)"),
      ("mod:7d  mod:12h", "modified within (h, d, w, mo, y), newest first"),
      (">100mb  <2k", "file size (b, k, m, g), largest first"),
      ("?invoice 2026", "search file contents"),
      ("2*3  5 ft in m", "calculate, convert units"),
      ("~/dev/notes.md", "jump to a pasted path"),
      ("ada", "matching contact"),
      ("text repl", "System Settings pane or topic"),
    ]
  ),
  (
    "Keys",
    [
      ("↩\u{FE0E}  ⌘↩\u{FE0E}", "open / reveal in Finder"),
      ("⌘E", "open in your editor"),
      ("⌘C  ⌘⇧C", "copy path / copy file"),
      ("⌘⌫  ⌘Z", "move to Trash / put back"),
      ("⌥⌫  ⌘⇧⌫", "remove from / clear recents and history"),
      ("⌘Y  ⌘P", "Quick Look / preview pane"),
      ("⇧↑  ⇧↓", "select several results"),
      ("⌘1–9", "open the nth visible result"),
      ("⇥  ⇧⇥", "search inside a folder / its parent"),
      ("↑", "earlier searches (in an empty field)"),
      ("⌘/  Esc", "this help / close"),
      ("⌘,", "settings"),
    ]
  ),
]

// Search and Keys side by side as four columns (syntax, meaning, syntax, meaning) whose cells wrap,
// so the whole list fits the panel without scrolling (\u{FE0E} keeps ↩ a text glyph, not an emoji)
func help_text() -> NSAttributedString {
  let widths: [CGFloat] = [25, 31, 10, 34]  // percent of the panel per column
  let table = NSTextTable()
  table.numberOfColumns = widths.count
  let syntax_font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
  let meaning_font = NSFont.systemFont(ofSize: 12)
  let out = NSMutableAttributedString()
  func cell(_ text: String, row: Int, column: Int, span: Int = 1, font: NSFont, color: NSColor) {
    let block = NSTextTableBlock(
      table: table, startingRow: row, rowSpan: 1, startingColumn: column, columnSpan: span)
    block.setValue(widths[column..<column + span].reduce(0, +), type: .percentageValueType, for: .width)
    block.setWidth(row == 0 ? 4 : 2, type: .absoluteValueType, for: .padding, edge: .minY)
    block.setWidth(2, type: .absoluteValueType, for: .padding, edge: .maxY)
    block.setWidth(10, type: .absoluteValueType, for: .padding, edge: .maxX)
    let style = NSMutableParagraphStyle()
    style.textBlocks = [block]
    out.append(
      NSAttributedString(
        string: text + "\n", attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style]))
  }
  let title_font = NSFont.systemFont(ofSize: 13, weight: .semibold)
  for (idx, section) in help_sections.enumerated() {
    cell(section.title, row: 0, column: 2 * idx, span: 2, font: title_font, color: .labelColor)
  }
  for row in 0..<(help_sections.map(\.rows.count).max() ?? 0) {
    for (idx, section) in help_sections.enumerated() {
      let (syntax, meaning) = row < section.rows.count ? section.rows[row] : ("", "")
      cell(syntax, row: row + 1, column: 2 * idx, font: syntax_font, color: match_color)
      cell(meaning, row: row + 1, column: 2 * idx + 1, font: meaning_font, color: .labelColor)
    }
  }
  return out
}

// The search field keeps focus, so the table never draws its (active) selection: draw it here.
final class ResultRow: NSTableRowView {
  var hovered = false {
    didSet { update_remove() }
  }
  override var isSelected: Bool {
    didSet { update_remove() }
  }
  // the cell is a subview, not view(atColumn:), which throws for the answer row outside the table
  func update_remove() { subviews.lazy.compactMap { $0 as? ResultCell }.first?.show_remove(isSelected || hovered) }

  // tracked while Seek is inactive too: its panel never activates the app
  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if !trackingAreas.isEmpty { return }  // .inVisibleRect follows the row, so one area lasts
    addTrackingArea(
      NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
  }
  override func mouseEntered(with event: NSEvent) { hovered = true }
  override func mouseExited(with event: NSEvent) { hovered = false }

  override func drawSelection(in dirtyRect: NSRect) {
    NSColor.controlAccentColor.withAlphaComponent(0.18).setFill()
    NSBezierPath(roundedRect: bounds.insetBy(dx: 4, dy: 1), xRadius: 7, yRadius: 7).fill()
  }
}
let home_bytes = Array(NSHomeDirectory().utf8)

// === Settings ===

// Cmd+, in the panel edits these (SettingsWindow). --ui-check uses a throwaway domain.
let settings_domain = "dev.janosh.seek.ui-check"
let settings = CommandLine.arguments.contains("--ui-check") ? UserDefaults(suiteName: settings_domain)! : .standard

struct Hotkey: Codable {
  let code: UInt32
  let modifiers: UInt32  // Carbon masks (cmdKey, ...)
  let label: String  // stored with the code: naming a key code needs the layout it was typed on
}

var stored_hotkey: Hotkey {
  get {
    settings.data(forKey: "hotkey").map { try! JSONDecoder().decode(Hotkey.self, from: $0) }
      ?? Hotkey(code: UInt32(kVK_Space), modifiers: UInt32(cmdKey), label: "⌘Space")
  }
  set { settings.set(try! JSONEncoder().encode(newValue), forKey: "hotkey") }
}

var editor_id: String {  // bundle identifier of the app Cmd+E opens results in
  get { settings.string(forKey: "editor") ?? "com.microsoft.VSCode" }
  set { settings.set(newValue, forKey: "editor") }
}

// Extra index.sh excludes as typed, one per line: a folder (~ for home) or a name at any depth.
var exclude_lines: [String] {
  get { settings.stringArray(forKey: "index_excludes") ?? [] }
  set { settings.set(newValue, forKey: "index_excludes") }
}

// Exclude lines as index.sh and the live watcher take them: ~ expanded, no trailing /.
func exclude_patterns(_ lines: [String]) -> [String] { lines.map { ($0 as NSString).expandingTildeInPath } }

// keys whose character is blank, a control code or private use
let key_names: [Int: String] = [
  kVK_Space: "Space", kVK_Return: "↩", kVK_Tab: "⇥", kVK_Delete: "⌫", kVK_LeftArrow: "←", kVK_RightArrow: "→",
  kVK_DownArrow: "↓", kVK_UpArrow: "↑", kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5",
  kVK_F6: "F6", kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12",
]
let hotkey_modifier_keys: [(flag: NSEvent.ModifierFlags, carbon: Int, symbol: String)] = [
  (.control, controlKey, "⌃"), (.option, optionKey, "⌥"), (.shift, shiftKey, "⇧"), (.command, cmdKey, "⌘"),
]

// The hotkey a key press stands for. Nil without ⌘, ⌃ or ⌥: it would take that key from typing in
// every app.
func recorded_hotkey(_ event: NSEvent) -> Hotkey? {
  let code = Int(event.keyCode)
  let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
  if flags.isDisjoint(with: [.command, .control, .option]) { return nil }
  let held = hotkey_modifier_keys.filter { flags.contains($0.flag) }
  let key = key_names[code] ?? (event.characters(byApplyingModifiers: []) ?? "").uppercased()
  return Hotkey(
    code: UInt32(code), modifiers: UInt32(held.reduce(0) { $0 | $1.carbon }), label: held.map(\.symbol).joined() + key)
}

// === Draggable results table ===

// Rows drag out as files (copy into other apps). The panel floats above all windows and would
// cover drop targets, so it hides once a drag leaves it, as Spotlight does; the drag session
// outlives the hidden window.
final class ResultTable: NSTableView {
  override func draggingSession(
    _ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext
  ) -> NSDragOperation { context == .outsideApplication ? .copy : [] }

  // NSTableView doesn't implement this optional method, so there is no super to call.
  override func draggingSession(_ session: NSDraggingSession, movedTo screen_point: NSPoint) {
    guard let window, window.isVisible, !NSMouseInRect(screen_point, window.frame, false) else { return }
    (window.delegate as? Controller)?.hide()
  }
}

final class Controller: NSObject, NSApplicationDelegate, NSTextFieldDelegate, NSTableViewDataSource,
  NSTableViewDelegate, NSWindowDelegate, QLPreviewPanelDataSource, QLPreviewPanelDelegate
{
  var panel: Panel!
  let field = NSTextField()
  let table = ResultTable()
  let status = NSTextField(labelWithString: "")
  let preview: QLPreviewView = QLPreviewView(frame: .zero, style: .compact)
  var scroll_trailing: NSLayoutConstraint!
  let scroll = NSScrollView()
  let help = NSTextView.scrollableTextView()
  var index: PathIndex?
  // What the table shows. results_index is the index `results` points into, swapped together with
  // them: `index` may already be a newer reload whose path indices mean different files.
  var results: [Hit] = []
  var results_index: PathIndex?
  var results_query = ""
  var match_count = 0
  let generation = Generation()
  let search_queue = DispatchQueue(label: "seek.search", qos: .userInteractive)
  var narrowing = NarrowingSearch()  // only touched on search_queue
  // Usage store (main thread) and the boosts built from it, rebuilt on search_queue when the index
  // or usage_stamp changes.
  var usage: [String: Usage] = [:]
  var usage_error: String?
  var usage_stamp = 0
  var boosts: Boosts?
  var boosts_key: (index: PathIndex, stamp: Int)?
  let icon_cache = NSCache<NSString, NSImage>()
  var item_counts: [String: String] = [:]  // folder path -> "12 items", cleared on every show
  var snippets: [String: String] = [:]  // content hit -> its matching line ("" while loading or none)
  var counting: Set<String> = []  // folders whose item count is loading
  var type_icons: [String: NSImage] = [:]
  var hotkey_ref: EventHotKeyRef?
  lazy var settings_window = SettingsWindow(controller: self)
  var indexing = false
  var index_error: String?
  // Calculator, contact or setting answer for the current query, shown in a row above the table
  // rather than as a table row, so every path-based action and row index stays untouched. It counts
  // as selected while shown and no table row is.
  var answer: Answer?
  var contacts: [FoldedContact] = []
  var settings_topics: [SettingsTopic] = []
  let answer_row = ResultRow()
  let answer_cell = ResultCell()
  var answer_height: NSLayoutConstraint!
  var content_process: Process?  // running mdfind of a "?" query, main thread only
  var content_error: String?
  var live_index: LiveIndex?
  var anchor_row = 0  // Shift+arrow selection runs from anchor_row to cursor_row
  var cursor_row = 0
  // Whether the user picked the selection since the query last changed: Cmd+Backspace trashes only
  // then, never the row a search selected on its own.
  var navigated = false
  var recall_pos: Int?  // position in query_history of the query Up recalled, until the user types
  let snippet_queue = OperationQueue()

  func applicationDidFinishLaunching(_ notification: Notification) {
    // the hidden accessory app's main thread would idle at default priority (31), level with every
    // busy process; Cmd+Space and typing must preempt them as a foreground app's main thread (47) does
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0)
    build_panel()
    // Order the panel in once, invisibly, so the first Cmd+Space finds its views, layers and backing
    // store built: that brought the first open after launch from ~230 ms to ~70 (later ones ~20-60).
    panel.alphaValue = 0
    panel.orderFrontRegardless()
    panel.displayIfNeeded()
    CATransaction.flush()
    panel.orderOut(nil)
    panel.alphaValue = 1
    build_menu()
    install_hotkey_handler()
    if !register_hotkey(stored_hotkey) {
      open_settings()
      settings_window.stop_recording()  // retries and explains
    }
    load_usage_store()
    refresh_contacts()
    DispatchQueue.global(qos: .utility).async {
      let topics = load_settings_topics()
      DispatchQueue.main.async { self.settings_topics = topics }
    }
    NotificationCenter.default.addObserver(
      forName: .CNContactStoreDidChange, object: nil, queue: .main
    ) { [unowned self] _ in refresh_contacts() }
    snippet_queue.maxConcurrentOperationCount = 2
    icon_cache.countLimit = 2000
    if FileManager.default.fileExists(atPath: default_index_path) {
      load_index()
    }
    reindex()
    start_live_index()
  }

  func build_panel() {
    panel = Panel(
      contentRect: NSRect(x: 0, y: 0, width: 760, height: 460),
      styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    panel.isFloatingPanel = true
    panel.level = .modalPanel
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = true
    panel.delegate = self

    let background = NSVisualEffectView()
    background.material = .popover
    background.state = .active
    // A mask image, not a clipped layer: the material and the window shadow then follow the rounded
    // shape, where a layer corner radius left the square's corners lighter. The cap insets keep the
    // corners as the image stretches.
    let radius: CGFloat = 14
    let mask = NSImage(size: NSSize(width: 2 * radius + 1, height: 2 * radius + 1), flipped: false) { rect in
      NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
      return true
    }
    mask.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
    background.maskImage = mask
    panel.contentView = background

    field.placeholderString =
      "Find files  ·  .pdf in:~/x mod:7d >10mb filter  ·  ?text searches contents  ·  ⌘/ help"
    field.font = .systemFont(ofSize: 22)
    field.isBordered = false
    field.drawsBackground = false
    field.focusRingType = .none
    field.delegate = self
    field.cell?.usesSingleLineMode = true  // pasted newlines become spaces

    let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("path"))
    table.addTableColumn(column)
    table.headerView = nil
    table.rowHeight = 40
    table.style = .plain
    table.backgroundColor = .clear
    table.dataSource = self
    table.delegate = self
    table.refusesFirstResponder = true  // keep typing, arrows and Esc in the search field
    table.allowsMultipleSelection = true
    table.target = self
    table.action = #selector(row_clicked)
    scroll.documentView = table
    scroll.drawsBackground = false
    scroll.hasVerticalScroller = true

    status.font = status_font
    status.textColor = .tertiaryLabelColor

    preview.isHidden = true

    answer_cell.translatesAutoresizingMaskIntoConstraints = false
    answer_row.addSubview(answer_cell)
    answer_cell.icon.contentTintColor = .secondaryLabelColor
    answer_cell.icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 18, weight: .regular)
    answer_row.isHidden = true
    answer_row.gestureRecognizers = [NSClickGestureRecognizer(target: self, action: #selector(open_answer))]
    answer_height = answer_row.heightAnchor.constraint(equalToConstant: 0)

    if let help_view = help.documentView as? NSTextView {
      help_view.isEditable = false
      help_view.isSelectable = false  // keep clicks from taking focus out of the search field
      help_view.drawsBackground = false
      help_view.textContainerInset = NSSize(width: 12, height: 10)
      help_view.textStorage?.setAttributedString(help_text())
    }
    help.drawsBackground = false
    help.isHidden = true

    let divider = NSBox()
    divider.boxType = .separator
    for view in [field, divider, answer_row, scroll, help, preview, status] as [NSView] {
      view.translatesAutoresizingMaskIntoConstraints = false
      background.addSubview(view)
    }
    scroll_trailing = scroll.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -6)
    NSLayoutConstraint.activate([
      field.topAnchor.constraint(equalTo: background.topAnchor, constant: 16),
      field.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 18),
      field.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -18),
      divider.topAnchor.constraint(equalTo: field.bottomAnchor, constant: 12),
      divider.leadingAnchor.constraint(equalTo: background.leadingAnchor),
      divider.trailingAnchor.constraint(equalTo: background.trailingAnchor),
      answer_row.topAnchor.constraint(equalTo: divider.bottomAnchor, constant: 4),
      answer_row.leadingAnchor.constraint(equalTo: scroll.leadingAnchor),
      answer_row.trailingAnchor.constraint(equalTo: scroll.trailingAnchor),
      answer_height,
      answer_cell.topAnchor.constraint(equalTo: answer_row.topAnchor),
      answer_cell.bottomAnchor.constraint(equalTo: answer_row.bottomAnchor),
      answer_cell.leadingAnchor.constraint(equalTo: answer_row.leadingAnchor),
      answer_cell.trailingAnchor.constraint(equalTo: answer_row.trailingAnchor),
      scroll.topAnchor.constraint(equalTo: answer_row.bottomAnchor),
      scroll.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 6),
      scroll_trailing,
      scroll.bottomAnchor.constraint(equalTo: status.topAnchor, constant: -6),
      help.topAnchor.constraint(equalTo: scroll.topAnchor),
      help.bottomAnchor.constraint(equalTo: scroll.bottomAnchor),
      help.leadingAnchor.constraint(equalTo: scroll.leadingAnchor),
      help.trailingAnchor.constraint(equalTo: scroll.trailingAnchor),
      preview.topAnchor.constraint(equalTo: scroll.topAnchor),
      preview.bottomAnchor.constraint(equalTo: scroll.bottomAnchor),
      preview.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -6),
      preview.widthAnchor.constraint(equalToConstant: preview_width),
      status.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 18),
      status.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -18),
      status.bottomAnchor.constraint(equalTo: background.bottomAnchor, constant: -8),
    ])
  }

  // Accessory apps get no menu bar, but key equivalents still go through NSApp.mainMenu: without
  // these items Cmd+V/X/A/Z have no handler in the search field and just beep.
  func build_menu() {
    let edit = NSMenu(title: "Edit")
    let items: [(String, Selector, String)] = [
      ("Undo", Selector(("undo:")), "z"), ("Redo", Selector(("redo:")), "Z"), ("Cut", #selector(NSText.cut(_:)), "x"),
      ("Copy", #selector(copy_selected), "c"), ("Paste", #selector(NSText.paste(_:)), "v"),
      ("Select All", #selector(NSText.selectAll(_:)), "a"), ("Quick Look", #selector(toggle_quick_look), "y"),
      ("Preview Pane", #selector(toggle_preview), "p"), ("Help", #selector(toggle_help), "/"),
      ("Reveal in Finder", #selector(reveal_selected), "\r"), ("Settings…", #selector(open_settings), ","),
      ("Close Window", #selector(NSWindow.performClose(_:)), "w"),
    ]
    for (title, action, key) in items { edit.addItem(withTitle: title, action: action, keyEquivalent: key) }
    add_action_items(edit)
    let edit_item = NSMenuItem()
    edit_item.submenu = edit
    NSApp.mainMenu = NSMenu()
    NSApp.mainMenu?.addItem(edit_item)
  }

  func install_hotkey_handler() {
    var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
    InstallEventHandler(
      GetApplicationEventTarget(),
      { _, _, user_data in
        let controller = Unmanaged<Controller>.fromOpaque(user_data!).takeUnretainedValue()
        DispatchQueue.main.async { controller.toggle() }
        return noErr
      }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), nil)
  }

  // Replaces the registered hotkey; false, with none registered, if another app holds this one.
  func register_hotkey(_ hotkey: Hotkey) -> Bool {
    unregister_hotkey()
    let hotkey_id = EventHotKeyID(signature: OSType(0x7365_656B), id: 1)  // "seek"
    return RegisterEventHotKey(hotkey.code, hotkey.modifiers, hotkey_id, GetApplicationEventTarget(), 0, &hotkey_ref)
      == noErr
  }

  func unregister_hotkey() {
    if let hotkey_ref { UnregisterEventHotKey(hotkey_ref) }
    hotkey_ref = nil
  }

  // Opening Seek.app again shows Settings: without a working hotkey it is the only way in.
  // The panel's menu items (Cmd+E opens, Cmd+Shift+Backspace clears recents, ...) act only while it or
  // Quick Look is in front, never on its hidden results from Settings. Cmd+C stays on and copies there.
  var panel_in_front: Bool { panel.isKeyWindow || quick_look_visible }
  @objc func validateMenuItem(_ item: NSMenuItem) -> Bool { panel_in_front || item.action == #selector(copy_selected) }

  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
    open_settings()
    return false
  }

  @objc func open_settings() {
    hide()
    settings_window.load()
    settings_window.window.center()
    NSApp.activate(ignoringOtherApps: true)
    settings_window.window.makeKeyAndOrderFront(nil)
  }

  // === Showing and hiding ===

  func toggle() {
    if panel.isVisible { hide() } else { show() }
  }

  func show() {
    let mouse = NSEvent.mouseLocation
    let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main!
    let frame = screen.visibleFrame
    panel.setFrameOrigin(
      NSPoint(x: frame.midX - panel.frame.width / 2, y: frame.minY + frame.height * 0.62 - panel.frame.height / 2))
    // The non-activating panel takes key without activating Seek: activating would switch away from
    // a full-screen app's Space to the desktop.
    panel.makeKeyAndOrderFront(nil)
    panel.makeFirstResponder(field)
    field.currentEditor()?.selectAll(nil)
    CATransaction.flush()  // on screen now with its last contents, before the refresh below
    item_counts = [:]
    reload_rows()  // refresh sizes, counts and dates
    update_preview()
    update_status()
    if field.stringValue.isEmpty { run_search() }  // recents may have changed
    navigated = false
  }

  // Cmd+/ swaps the results for the cheat sheet; typing or Esc swaps them back.
  @objc func toggle_help() { set_help(help.isHidden) }

  func set_help(_ shown: Bool) {
    help.isHidden = !shown
    scroll.isHidden = shown
  }

  func hide() {
    set_help(false)
    stop_content_search()
    quick_look_pending?.cancel()
    quick_look_pending = nil
    quick_look_wanted = false
    if quick_look_visible {
      quick_look_visible = false
      QLPreviewPanel.shared().orderOut(nil)
    }
    panel.orderOut(nil)
    preview.previewItem = nil  // stop playing media
    // rows outlive reloads, and a hidden panel may never get the mouse-exited event
    table.enumerateAvailableRowViews { row_view, _ in (row_view as? ResultRow)?.hovered = false }
  }

  // Quick Look pane right of the results; the panel widens so the list keeps its width.
  @objc func toggle_preview() {
    preview.isHidden.toggle()
    scroll_trailing.constant = preview.isHidden ? -6 : -(preview_width + 12)
    let delta = (preview.isHidden ? -1 : 1) * (preview_width + 6)
    var frame = panel.frame
    frame.origin.x -= delta / 2
    frame.size.width += delta
    panel.setFrame(frame, display: true)
    update_preview()
  }

  func update_preview() {
    preview.previewItem = preview.isHidden ? nil : selected_path.map { URL(fileURLWithPath: $0) as NSURL }
  }

  func tableViewSelectionDidChange(_ notification: Notification) {
    if table.selectedRowIndexes.count <= 1 {
      (anchor_row, cursor_row) = (max(0, table.selectedRow), max(0, table.selectedRow))
    }
    update_answer_row()
    update_preview()
    if quick_look_visible { QLPreviewPanel.shared().reloadData() }
  }

  // Quick Look's own panel taking key is not the user leaving Seek.
  func windowDidResignKey(_ notification: Notification) { if !quick_look_visible { hide() } }

  // === System Quick Look panel (Cmd+Y, as in Finder) ===

  // Whether Quick Look is ordered in, tracked here rather than read from the panel's isVisible, which
  // lags its animations. Set before ordering the panel so windowDidResignKey already sees it, and
  // kept in sync by begin/endPreviewPanelControl.
  var quick_look_visible = false
  // What Cmd+Y and Esc asked for. Ordering Quick Look in or out while it still animates leaves key
  // focus in flux (Quick Look takes key late and Seek hides, or swallows an Esc), so changes during
  // the animation are applied once it settles: one pending apply, of the latest wish.
  var quick_look_wanted = false
  var quick_look_settles_at = Date.distantPast
  var quick_look_pending: DispatchWorkItem?

  @objc func toggle_quick_look() { set_quick_look(!quick_look_wanted) }

  // Esc closes Quick Look if it's open or opening, else Seek, whichever window has key.
  func escape() {
    if !help.isHidden { return set_help(false) }
    if quick_look_wanted { set_quick_look(false) } else { hide() }
  }

  func set_quick_look(_ wanted: Bool) {
    quick_look_wanted = wanted && selected_path != nil
    quick_look_pending?.cancel()
    quick_look_pending = nil
    let wait = quick_look_settles_at.timeIntervalSinceNow
    if wait > 0 {
      let work = DispatchWorkItem { [self] in set_quick_look(quick_look_wanted) }
      quick_look_pending = work
      DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: work)
      return
    }
    if quick_look_wanted == quick_look_visible { return }
    quick_look_settles_at = Date(timeIntervalSinceNow: quick_look_animation_seconds)
    quick_look_visible = quick_look_wanted
    if quick_look_wanted {
      // Seek's panel works without activating the app, Quick Look's doesn't: it opened but took no keys
      NSApp.activate(ignoringOtherApps: true)
      QLPreviewPanel.shared().makeKeyAndOrderFront(nil)
    } else {
      QLPreviewPanel.shared().orderOut(nil)
    }
  }

  func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { selected_paths.count }

  func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! {
    let paths = selected_paths
    return index < paths.count ? URL(fileURLWithPath: paths[index]) as NSURL : nil
  }

  // Up/Down while Quick Look has focus step through results, as in Finder.
  func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
    guard event.type == .keyDown else { return false }
    if event.keyCode == 125 {  // down arrow
      move_selection(1)
    } else if event.keyCode == 126 {  // up arrow
      move_selection(-1)
    } else if event.keyCode == 53 {  // Esc, also while Quick Look still animates
      escape()
    } else {
      return false
    }
    return true
  }

  // === Indexing ===

  func reindex() {
    if indexing {
      live_index?.schedule()  // it started before the latest change
      return
    }
    guard let script = Bundle.main.path(forResource: "index", ofType: "sh") else {
      index_error = "index.sh missing from Seek.app, reinstall with install.sh"
      update_status()
      return
    }
    indexing = true
    live_index?.last_reindex = Date()
    update_status()
    DispatchQueue.global(qos: .utility).async {
      let process = Process()
      process.executableURL = URL(fileURLWithPath: "/bin/zsh")
      process.arguments = [script, default_index_path] + exclude_patterns(exclude_lines)
      // a child doesn't inherit the queue's QoS: without this fd's ~5 CPU-s crawl competes with Seek
      process.qualityOfService = .utility
      let stderr = Pipe()
      process.standardError = stderr
      var error_text: String?
      do {
        try process.run()
        let stderr_data = stderr.fileHandleForReading.readDataToEndOfFile()  // before waiting, or a full pipe deadlocks
        process.waitUntilExit()
        if process.terminationStatus != 0 {
          let output = String(decoding: stderr_data, as: UTF8.self)
          error_text = "indexing failed: \(output.trimmingCharacters(in: .whitespacesAndNewlines))"
        }
      } catch {
        error_text = "cannot run index.sh: \(error.localizedDescription)"
      }
      DispatchQueue.main.async {
        self.indexing = false
        self.index_error = error_text
        if error_text == nil { self.load_index() } else { self.update_status() }
      }
    }
  }

  // Parses the index off the main thread (~0.1 s for 1.3M paths) so typing never stalls.
  func load_index() {
    DispatchQueue.global(qos: .userInitiated).async {
      var loaded: PathIndex?
      var error_text: String?
      do {
        loaded = try PathIndex(path: default_index_path)
        if let code = loaded?.wire(), code != 0 {
          error_text = "cannot keep the index in RAM: \(String(cString: strerror(code)))"
        }
      } catch {
        error_text = "cannot read \(default_index_path): \(error.localizedDescription)"
      }
      DispatchQueue.main.async {
        if let loaded {
          self.index = loaded
          self.live_index?.indexed(loaded)
        }
        self.index_error = error_text
        self.update_status()
        self.run_search()
      }
    }
  }

  func update_status() {
    var parts: [String] = []
    if !showing_recents {
      parts.append(match_count == 1 ? "1 match" : "\(match_count.formatted()) matches")
    }
    if let index {
      parts.append("\(index.count.formatted()) paths")
    }
    if indexing { parts.append("re-indexing…") }
    if let index_error { parts.append(index_error) }
    if let usage_error { parts.append(usage_error) }
    if showing_recents && !results.isEmpty {
      parts.append("recently opened")
    }
    if let content_error { parts.append(content_error) }
    parts.append("⌘/ help")
    status.stringValue = parts.joined(separator: "  ·  ")
  }

  // === Searching ===

  func controlTextDidChange(_ notification: Notification) {
    set_help(false)
    navigated = false
    recall_pos = nil
    run_search()
  }

  func run_search() {
    stop_content_search()
    let query = field.stringValue
    let gen = generation.next()  // also drops results still in flight for the previous query
    if let words = content_words(query) { return run_content_search(query, words: words, gen: gen) }
    guard let index else {  // still loading: no files yet, but the calculator works
      return show_results([], in: PathIndex(bytes: []), query: query, match_count: 0)
    }
    let usage = self.usage, usage_stamp = self.usage_stamp
    search_queue.async {
      self.update_boosts(index, usage: usage, stamp: usage_stamp)
      guard
        let result = self.narrowing.run(
          index, query: query, limit: max_results, boosts: self.boosts, generation: self.generation, gen: gen)
      else { return }
      let hits = pin_pasted_path(query, index, result.hits, limit: max_results)
      DispatchQueue.main.async {
        guard self.generation.current() == gen else { return }
        self.show_results(hits, in: index, query: query, match_count: result.matches.count)
      }
    }
  }

  // search_queue only.
  func update_boosts(_ index: PathIndex, usage: [String: Usage], stamp: Int) {
    if boosts_key?.index === index && boosts_key?.stamp == stamp { return }
    boosts = make_boosts(index, usage: usage, now: Date().timeIntervalSince1970)
    boosts_key = (index, stamp)
  }

  func show_results(_ hits: [Hit], in index: PathIndex, query: String, match_count: Int) {
    // a live reload re-runs the same query: keep the selected row selected, not the first one
    let kept_path = results_query == query ? selected_path : nil
    let kept_row = kept_path.flatMap { path in hits.firstIndex { index.path(Int($0.idx)) == path } }
    let kept_answer = results_query == query && answer_selected  // e.g. a setting picked with Up
    if query != results_query {
      snippets = [:]
      snippet_queue.cancelAllOperations()
    }
    results = hits
    results_index = index
    results_query = query
    self.match_count = match_count
    answer = make_answer(query, contacts: contacts, settings_topics: settings_topics)
    reload_rows()
    if let row = kept_row ?? (kept_answer || answer?.selected_by_default == true || hits.isEmpty ? nil : 0) {
      table.selectRowIndexes([row], byExtendingSelection: false)
      table.scrollRowToVisible(row)
    } else {
      table.deselectAll(nil)  // the calculator row, when shown, is selected
      table.scrollRowToVisible(0)
    }
    update_answer_row()
    update_status()
  }

  // === Keyboard and actions ===

  func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
    if !help.isHidden {
      set_help(false)  // arrows, Enter and Esc first close help rather than act on hidden results
      return true
    }
    if selector == #selector(NSResponder.moveDown(_:)) {
      move_selection(1)
    } else if selector == #selector(NSResponder.moveUp(_:)) {
      if !recall_query() { move_selection(-1) }
    } else if selector == #selector(NSResponder.moveDownAndModifySelection(_:)) {
      extend_selection(1)
    } else if selector == #selector(NSResponder.moveUpAndModifySelection(_:)) {
      extend_selection(-1)
    } else if selector == #selector(NSResponder.deleteToBeginningOfLine(_:)) {
      trash_selected()  // Cmd+Backspace, here rather than a menu key so it stays line delete in Settings
    } else if selector == #selector(NSResponder.deleteWordBackward(_:)) {
      forget_selected()
    } else if selector == #selector(NSResponder.insertTab(_:)) {
      drill_in()
    } else if selector == #selector(NSResponder.insertBacktab(_:)) {
      drill_up()
    } else if selector == #selector(NSResponder.insertNewline(_:)) {
      open_selected()  // Cmd+Enter is the Reveal in Finder menu item
    } else if selector == #selector(NSResponder.cancelOperation(_:)) {
      escape()
    } else {
      return false
    }
    return true
  }

  func move_selection(_ delta: Int) {
    if results.isEmpty { return }
    // collapse show()'s select-all so Cmd+C then copies the result's path, not the query
    field.currentEditor()?.selectedRange = NSRange(location: field.stringValue.utf16.count, length: 0)
    navigated = true
    let row = max(answer == nil ? 0 : -1, min(results.count - 1, (table.selectedRow < 0 ? -1 : cursor_row) + delta))
    if row < 0 { return table.deselectAll(nil) }  // up from the first file onto the calculator row
    table.selectRowIndexes([row], byExtendingSelection: false)
    table.scrollRowToVisible(row)
  }

  // Shift+Up/Down select the rows from anchor_row (the last singly selected one) to cursor_row.
  func extend_selection(_ delta: Int) {
    if results.isEmpty { return }
    navigated = true
    anchor_row = min(anchor_row, results.count - 1)
    cursor_row = max(0, min(results.count - 1, cursor_row + delta))
    let rows = IndexSet(integersIn: min(anchor_row, cursor_row)...max(anchor_row, cursor_row))
    table.selectRowIndexes(rows, byExtendingSelection: false)
    table.scrollRowToVisible(cursor_row)
  }

  var answer_selected: Bool { answer != nil && table.selectedRow < 0 }
  var showing_recents: Bool { results_query.trimmingCharacters(in: .whitespaces).isEmpty }

  // A click opens the result, as Enter does. Cmd- and Shift-clicks only change the selection (to
  // open, copy or trash several), and a drag out of the table sends no click.
  @objc func row_clicked() {
    navigated = true
    let extending = NSApp.currentEvent?.modifierFlags.intersection([.command, .shift]).isEmpty == false
    if table.clickedRow >= 0 && !extending { open_selected() }
  }

  // Queries that led to opening a result, newest first.
  var query_history: [String] { settings.stringArray(forKey: "query_history") ?? [] }

  func remember_query(_ query: String) {
    let query = query.trimmingCharacters(in: .whitespaces)
    if query.isEmpty { return }
    let history = [query] + query_history.filter { $0 != query }
    settings.set(Array(history.prefix(30)), forKey: "query_history")
  }

  // Up in an empty field recalls the latest query; Up again at the top row, before typing, the one before.
  func recall_query() -> Bool {
    let history = query_history, pos = recall_pos.map { $0 + 1 } ?? 0
    guard table.selectedRow <= 0, field.stringValue.isEmpty || recall_pos != nil, pos < history.count else {
      return false
    }
    set_query(history[pos])
    recall_pos = pos
    return true
  }

  func drill_in() {
    guard let path = selected_path, let index = results_index, index.is_dir(Int(results[cursor_row].idx)) else {
      return
    }
    set_query(drill_query(field.stringValue, into: path))
  }

  func drill_up() { if let query = parent_query(field.stringValue) { set_query(query) } }

  // Replaces the query as if typed, with the cursor at its end.
  func set_query(_ query: String) {
    field.stringValue = query
    field.currentEditor()?.selectedRange = NSRange(location: query.utf16.count, length: 0)
    navigated = false
    recall_pos = nil
    run_search()
  }

  func update_answer_row() {
    answer_row.isHidden = answer == nil
    answer_height.constant = answer == nil ? 0 : table.rowHeight + 2
    answer_row.isSelected = answer_selected
    if let answer {
      answer_cell.title.attributedStringValue = NSAttributedString(string: answer.title, attributes: title_style)
      answer_cell.subtitle.attributedStringValue = arrow_subtitle(answer.subtitle)
      answer_cell.icon.image = answer.image ?? NSImage(systemSymbolName: answer.symbol, accessibilityDescription: nil)
    }
  }

  @objc func copy_answer() {
    guard let answer else { return }
    copy_to_pasteboard([answer.copy as NSString], shown: answer.copy)
  }

  @objc func open_answer() {
    guard let url = answer?.open else { return copy_answer() }
    hide()
    NSWorkspace.shared.open(url)
  }

  // Asks for Contacts access once (macOS remembers the answer) and loads them in the background, on
  // launch and whenever the contacts change.
  func refresh_contacts() {
    CNContactStore().requestAccess(for: .contacts) { granted, _ in
      guard granted else { return }  // denied: no contact rows (System Settings > Privacy > Contacts)
      let outcome = Result { try load_contacts() }
      DispatchQueue.main.async {
        do {
          self.contacts = try outcome.get()
        } catch {
          self.status.stringValue = "cannot read contacts: \(error.localizedDescription)"
        }
      }
    }
  }

  func copy_to_pasteboard(_ objects: [NSPasteboardWriting], shown: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.writeObjects(objects)
    status.stringValue = "Copied \(shown)"
  }

  // The cursor row's path (preview pane, Quick Look's start), and every selected path (actions).
  var selected_path: String? { table.selectedRowIndexes.isEmpty ? nil : results_path(cursor_row) }
  var selected_paths: [String] { table.selectedRowIndexes.compactMap(results_path) }
  func results_path(_ row: Int) -> String? {
    guard let index = results_index, row >= 0, row < results.count else { return nil }
    return index.path(Int(results[row].idx))
  }

  // Records the selected paths as opened, hides Seek and returns them as URLs.
  func take_selected() -> [URL] {
    let paths = selected_paths
    if paths.isEmpty { return [] }
    remember_query(field.stringValue)
    paths.forEach(record_open)
    hide()
    return paths.map { URL(fileURLWithPath: $0) }
  }

  @objc func open_selected() {
    if answer_selected { return open_answer() }
    take_selected().forEach { NSWorkspace.shared.open($0) }
  }

  // Opens the containing folder in Finder with the item selected. Seek is never the active app
  // (its panel doesn't activate it), and macOS won't let an inactive app bring Finder forward via
  // activateFileViewerSelecting alone. Opening the folder through LaunchServices does, like Enter.
  @objc func reveal_selected() {
    let urls = take_selected()
    guard let first = urls.first else { return }
    NSWorkspace.shared.open(first.deletingLastPathComponent(), configuration: NSWorkspace.OpenConfiguration()) { _, _ in
      DispatchQueue.main.async { NSWorkspace.shared.activateFileViewerSelecting(urls) }
    }
  }

  // Cmd+C copies selected query text if there is any, else the selected results' paths, one per line.
  @objc func copy_selected() {
    if !panel_in_front { return _ = NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: nil) }  // Settings
    if let editor = field.currentEditor(), editor.selectedRange.length > 0 { return editor.copy(nil) }
    if answer_selected { return copy_answer() }
    let paths = selected_paths
    if paths.isEmpty { return }
    copy_to_pasteboard(
      [paths.joined(separator: "\n") as NSString], shown: paths.count == 1 ? paths[0] : "\(paths.count) paths")
  }

  // === Open with, copy as file, open nth ===

  func add_action_items(_ menu: NSMenu) {
    menu.addItem(withTitle: "Open in Editor", action: #selector(open_in_editor), keyEquivalent: "e")
    menu.addItem(withTitle: "Copy File", action: #selector(copy_file), keyEquivalent: "C")
    for number in 1...9 {
      let item = menu.addItem(
        withTitle: "Open Result \(number)", action: #selector(open_nth), keyEquivalent: "\(number)")
      item.tag = number
    }
  }

  // In the editor from Settings (folders open as a workspace window in VS Code and the like). Going
  // through LaunchServices brings it forward although Seek is not the active app.
  @objc func open_in_editor() {
    guard let editor = NSWorkspace.shared.urlForApplication(withBundleIdentifier: editor_id) else {
      status.stringValue = "\(editor_id) is not installed, pick an editor in Settings (⌘,)"
      return
    }
    let urls = take_selected()
    if urls.isEmpty { return }
    NSWorkspace.shared.open(urls, withApplicationAt: editor, configuration: NSWorkspace.OpenConfiguration()) {
      _, error in
      if let error { DispatchQueue.main.async { NSAlert(error: error).runModal() } }
    }
  }

  // Puts the file itself on the pasteboard, so it pastes as a file into Finder, Mail or Slack.
  @objc func copy_file() {
    let paths = selected_paths
    if paths.isEmpty { return }
    let shown = paths.count == 1 ? "file \((paths[0] as NSString).lastPathComponent)" : "\(paths.count) files"
    copy_to_pasteboard(paths.map { URL(fileURLWithPath: $0) as NSURL }, shown: shown)
  }

  // Cmd+Backspace trashes the selected results once the user picked them (else it deletes the query
  // up to the cursor, as in any text field); Cmd+Z (the panel's undo stack, shared with the field's
  // typing) puts them back.
  @objc func trash_selected() {
    if !navigated { return field.currentEditor()?.deleteToBeginningOfLine(nil) ?? () }
    if table.selectedRowIndexes.isEmpty { return }
    var moved: [(row: Int, from: URL, to: URL?)] = []
    var failure: String?
    for row in table.selectedRowIndexes {
      guard let path = results_path(row) else { continue }
      let url = URL(fileURLWithPath: path)
      var trashed: NSURL?
      do {
        try FileManager.default.trashItem(at: url, resultingItemURL: &trashed)
      } catch {
        failure = "Cannot trash \(url.lastPathComponent): \(error.localizedDescription)"
        break
      }
      moved.append((row, url, trashed as URL?))
    }
    let rows = IndexSet(moved.map(\.row))
    if let first = rows.first {
      results = results.enumerated().filter { !rows.contains($0.offset) }.map(\.element)
      table.removeRows(at: rows)
      if !results.isEmpty { table.selectRowIndexes([min(first, results.count - 1)], byExtendingSelection: false) }
      panel.undoManager?.registerUndo(withTarget: self) { controller in
        for case let (_, original, trashed?) in moved {
          do {
            try FileManager.default.moveItem(at: trashed, to: original)
          } catch {
            controller.status.stringValue =
              "Cannot restore \(original.lastPathComponent): \(error.localizedDescription)"
          }
        }
        controller.run_search()
      }
    }
    let shown = moved.count == 1 ? moved[0].from.lastPathComponent : "\(moved.count) items"
    status.stringValue = [moved.isEmpty ? nil : "Moved \(shown) to Trash  ·  ⌘Z puts it back", failure]
      .compactMap { $0 }.joined(separator: "  ·  ")
  }

  // Cmd+1-9 open the nth row currently scrolled into view (a row less than half visible at the
  // top doesn't count). Selecting it first routes through open_selected like Enter.
  @objc func open_nth(_ sender: NSMenuItem) {
    let visible = table.visibleRect
    let first = table.row(at: NSPoint(x: visible.minX, y: visible.minY + table.rowHeight / 2))
    if first < 0 { return }
    let row = first + sender.tag - 1
    if row >= results.count { return }
    table.selectRowIndexes([row], byExtendingSelection: false)
    open_selected()
  }

  // === Dragging results out ===

  func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
    results_path(row).map { URL(fileURLWithPath: $0) as NSURL }
  }

  // === Table ===

  func numberOfRows(in tableView: NSTableView) -> Int { results.count }

  // Refills the rows on screen in place. A full reloadData() never recycles row or cell views, so
  // each keystroke built every visible row anew (most of the ~70 ms of main thread it took);
  // reloading by index keeps them.
  func reload_rows() {
    table.noteNumberOfRowsChanged()
    table.reloadData(forRowIndexes: IndexSet(integersIn: 0..<results.count), columnIndexes: [0])
  }

  func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { ResultRow() }

  func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
    guard let index = results_index else { return nil }
    let identifier = NSUserInterfaceItemIdentifier("cell")
    let cell =
      tableView.makeView(withIdentifier: identifier, owner: nil) as? ResultCell
      ?? {
        let cell = ResultCell()
        cell.identifier = identifier
        cell.remove.target = self
        cell.remove.action = #selector(remove_clicked)
        return cell
      }()
    let idx = Int(results[row].idx)
    let entry = index.entries[idx]
    let start = Int(entry.start), end = Int(entry.end), base = Int(entry.base)
    let path = index.path(idx)
    let words = content_words(results_query)
    let offsets = words == nil ? match_offsets(index, idx: idx, query: parse_query(results_query).text) : []
    cell.path = path
    cell.toolTip = path
    cell.removable = showing_recents
    cell.show_remove(
      table.selectedRowIndexes.contains(row)
        || (table.rowView(atRow: row, makeIfNecessary: false) as? ResultRow)?.hovered == true)
    cell.title.attributedStringValue = highlighted(
      index.bytes, base, end, offsets: offsets, normal: title_style, highlight: title_match_style)
    // parent folder, with the home directory shortened to ~
    let parent_end = max(start + 1, base - 1)
    let parent_bytes = index.bytes[start..<parent_end]
    let in_home =
      parent_bytes.starts(with: home_bytes)
      && (parent_bytes.count == home_bytes.count || index.bytes[start + home_bytes.count] == 47)
    cell.subtitle.attributedStringValue = highlighted(
      index.bytes, in_home ? start + home_bytes.count : start, parent_end, offsets: offsets,
      prefix: in_home ? "~" : "", normal: subtitle_style, highlight: subtitle_match_style)
    if let words { set_snippet(cell, path: path, words: words) }
    set_detail(cell, path: path)
    set_icon(cell, path: path, is_dir: index.is_dir(idx))
    return cell
  }

  // Content hits show the line that matched in place of their folder, read in the background.
  func set_snippet(_ cell: ResultCell, path: String, words: [Substring]) {
    if let snippet = snippets[path] {
      if !snippet.isEmpty {
        cell.subtitle.attributedStringValue = NSAttributedString(string: snippet, attributes: subtitle_style)
      }
      return
    }
    snippets[path] = ""
    let query = results_query
    snippet_queue.addOperation {
      let snippet = content_snippet(path, words: words) ?? ""
      DispatchQueue.main.async {
        guard self.results_query == query else { return }
        self.snippets[path] = snippet
        if cell.path == path { self.set_snippet(cell, path: path, words: words) }
      }
    }
  }

  // Folder item counts load in the background like icons: listing a huge folder can take 0.3 s.
  func set_detail(_ cell: ResultCell, path: String) {
    let (text, missing, countable) = row_detail(path, item_count: item_counts[path])
    cell.detail.stringValue = text
    cell.detail.textColor = missing ? .systemRed : .secondaryLabelColor
    if !countable || !counting.insert(path).inserted { return }
    DispatchQueue.global(qos: .userInitiated).async {
      let count = item_count(path)
      DispatchQueue.main.async {
        self.counting.remove(path)
        self.item_counts[path] = count
        if cell.path == path { self.set_detail(cell, path: path) }
      }
    }
  }

  // Shows a cached per-type icon at once and loads the file's own icon (app icons, custom folder
  // icons) in the background: NSWorkspace can take 10-70 ms per file, too slow for every keystroke.
  func set_icon(_ cell: ResultCell, path: String, is_dir: Bool) {
    if let cached = icon_cache.object(forKey: path as NSString) {
      cell.icon.image = cached
      return
    }
    let type_key = is_dir ? "/" : (path as NSString).pathExtension.lowercased()
    if let type_icon = type_icons[type_key] {
      cell.icon.image = type_icon
    } else {
      let type_icon =
        is_dir
        ? NSWorkspace.shared.icon(for: .folder)
        : NSWorkspace.shared.icon(for: UTType(filenameExtension: type_key) ?? .data)
      type_icons[type_key] = type_icon
      cell.icon.image = type_icon
    }
    DispatchQueue.global(qos: .userInitiated).async {
      let image = NSWorkspace.shared.icon(forFile: path)
      _ = image.cgImage(forProposedRect: nil, context: nil, hints: nil)  // decode off the main thread
      DispatchQueue.main.async {
        self.icon_cache.setObject(image, forKey: path as NSString)
        if cell.path == path { cell.icon.image = image }
      }
    }
  }
}

// === Usage tracking ===

extension Controller {
  func load_usage_store() {
    do {
      usage = try load_usage(default_usage_path)
    } catch {
      usage_error = "cannot read \(default_usage_path): \(error.localizedDescription)"
    }
  }

  // Every way of opening a result calls this, so it ranks higher and shows as recent.
  func record_open(_ path: String) {
    var updated = usage
    record_usage(&updated, path: path, now: Date().timeIntervalSince1970)
    store_usage(updated)
  }

  // Option+Backspace forgets the selected opened results (their recents entry and ranking boost) once
  // the user picked them or the field is empty, as on the recents list; else it deletes a word.
  func forget_selected() {
    let paths = selected_paths.filter { usage[$0] != nil }
    if paths.isEmpty || !(navigated || field.stringValue.isEmpty) {
      field.currentEditor()?.deleteWordBackward(nil)
      return
    }
    forget(paths)
  }

  // The ✕ on a hovered or selected recent.
  @objc func remove_clicked(_ sender: NSButton) {
    if let cell = sender.superview as? ResultCell { forget([cell.path]) }
  }

  func forget(_ paths: [String]) {
    replace_usage(
      usage.filter { !paths.contains($0.key) },
      done: "Removed \(paths.count == 1 ? "1 item" : "\(paths.count) items") from recents")
  }

  // Cmd+Shift+Backspace forgets every opened path (the recents list and all ranking boosts) and the
  // searches Up recalls. One Cmd+Z restores both: the undo manager groups a key event's undos.
  func clear_recents() {
    if usage_error != nil { return update_status() }  // keep the history too while usage can't be saved
    let history = query_history
    settings.removeObject(forKey: "query_history")
    recall_pos = nil
    panel.undoManager?.registerUndo(withTarget: self) { _ in
      settings.set(history, forKey: "query_history")
    }
    replace_usage([:], done: "Cleared recents and search history")
  }

  // Stores `updated` with Cmd+Z restoring the current usage, and shows `done`.
  func replace_usage(_ updated: [String: Usage], done: String) {
    if usage_error != nil { return update_status() }
    let previous = usage
    store_usage(updated)
    panel.undoManager?.registerUndo(withTarget: self) { controller in
      controller.store_usage(previous)
      controller.run_search()
    }
    // the recents list drops the forgotten rows; ranked results keep them until the next keystroke
    if showing_recents, let index = results_index {
      results = results.filter { updated[index.path(Int($0.idx))] != nil }
      reload_rows()
      if !results.isEmpty { table.selectRowIndexes([0], byExtendingSelection: false) }
    }
    status.stringValue = "\(done)  ·  ⌘Z puts it back"
  }

  // Makes `updated` the usage store: rebuilds the boosts and saves it in the background.
  func store_usage(_ updated: [String: Usage]) {
    if usage_error != nil { return }  // never overwrite a store that failed to load
    usage = updated
    usage_stamp += 1
    let snapshot = usage, stamp = usage_stamp, index = index
    search_queue.async {
      if let index { self.update_boosts(index, usage: snapshot, stamp: stamp) }  // ~0.1 s, before the next show
      do {
        try save_usage(snapshot, to: default_usage_path)
      } catch {
        DispatchQueue.main.async {
          self.usage_error = "cannot write \(default_usage_path): \(error.localizedDescription)"
          self.update_status()
        }
      }
    }
  }
}

// === Content search UI ===

extension Controller {
  // mdfind runs off the main thread. A newer query terminates it (run_search) and bumps the
  // generation, so stale results are dropped.
  func run_content_search(_ query: String, words: [Substring], gen: Int) {
    let nothing = PathIndex(bytes: [])
    if words.isEmpty { return show_content_results(nothing, query: query) }
    let process: Process
    do {
      process = try launch_content_search(words)
    } catch {
      content_error = "cannot run mdfind: \(error.localizedDescription)"
      return show_content_results(nothing, query: query)
    }
    content_process = process
    DispatchQueue.global(qos: .userInitiated).async {
      let outcome = Result { try collect_content_paths(process, limit: max_results) }
      DispatchQueue.main.async {
        guard self.generation.current() == gen else { return }
        self.content_process = nil
        do {
          self.show_content_results(try outcome.get(), query: query)
        } catch {
          self.content_error = "\(error)"
          self.show_content_results(nothing, query: query)
        }
      }
    }
  }

  // Content hits are rows 0..<n of their own small PathIndex, so selected_path and the cells work
  // unchanged.
  func show_content_results(_ found: PathIndex, query: String) {
    let hits = (0..<found.count).map { Hit(idx: Int32($0), score: 0, length: 0) }
    show_results(hits, in: found, query: query, match_count: found.count)
  }

  func stop_content_search() {
    content_process?.terminate()
    content_process = nil
    content_error = nil
  }
}

// === Settings window ===

// Cmd+, : the hotkey, the editor Cmd+E opens results in, and what index.sh skips besides its own
// excludes. Shortcuts and editors apply at once, excludes when the window loses focus.
final class SettingsWindow: NSObject, NSWindowDelegate {
  unowned let controller: Controller
  let window = NSWindow(
    contentRect: NSRect(x: 0, y: 0, width: 520, height: 300), styleMask: [.titled, .closable], backing: .buffered,
    defer: true)
  lazy var shortcut = NSButton(title: "", target: self, action: #selector(record_shortcut))
  lazy var editor = NSButton(title: "", target: self, action: #selector(choose_editor))
  lazy var add_button = NSButton(title: "Add Folders…", target: self, action: #selector(choose_folders))
  let excludes_scroll = NSTextView.scrollableTextView()
  let message = NSTextField(wrappingLabelWithString: "")
  var monitor: Any?  // the key monitor while recording a shortcut
  var excludes: NSTextView { excludes_scroll.documentView as! NSTextView }

  init(controller: Controller) {
    self.controller = controller
    super.init()
    window.title = "Seek Settings"
    window.isReleasedWhenClosed = false
    window.delegate = self
    shortcut.toolTip = "Click, then press the new shortcut (Esc cancels)"
    excludes_scroll.borderType = .bezelBorder
    excludes.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
    excludes.isRichText = false
    excludes.isAutomaticSpellingCorrectionEnabled = false  // it would "fix" folder names
    let note = NSTextField(
      wrappingLabelWithString:
        "One per line: a folder (~/Movies) or a name skipped at any depth (*.photoslibrary). Seek re-indexes when you leave this window."
    )
    note.font = .systemFont(ofSize: 11)
    note.textColor = .secondaryLabelColor
    message.textColor = .systemRed
    let label = { (text: String) in NSTextField(labelWithString: text) }
    let grid = NSGridView(views: [
      [label("Shortcut:"), shortcut], [label("Open with ⌘E:"), editor], [label("Don't index:"), excludes_scroll],
      [NSGridCell.emptyContentView, add_button],
      [NSGridCell.emptyContentView, note],
      [NSGridCell.emptyContentView, message],
    ])
    grid.column(at: 0).xPlacement = .trailing
    grid.rowAlignment = .firstBaseline
    grid.row(at: 2).yPlacement = .top
    grid.rowSpacing = 10
    grid.translatesAutoresizingMaskIntoConstraints = false
    guard let content = window.contentView else { return }
    content.addSubview(grid)
    NSLayoutConstraint.activate([
      grid.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
      grid.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
      grid.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
      grid.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
      excludes_scroll.widthAnchor.constraint(equalToConstant: 380),
      excludes_scroll.heightAnchor.constraint(equalToConstant: 110),
      note.widthAnchor.constraint(equalToConstant: 380), message.widthAnchor.constraint(equalToConstant: 380),
    ])
  }

  // Shows the stored settings.
  func load() {
    shortcut.title = stored_hotkey.label
    message.stringValue = ""
    excludes.string = exclude_lines.joined(separator: "\n")
    editor.title =
      NSWorkspace.shared.urlForApplication(withBundleIdentifier: editor_id)?.deletingPathExtension().lastPathComponent
      ?? "\(editor_id) (not installed)"
  }

  // Unregisters the hotkey while recording, so pressing the current one records it instead of firing.
  @objc func record_shortcut() {
    controller.unregister_hotkey()
    shortcut.title = "Type a shortcut…"
    message.stringValue = ""
    monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown]) { [unowned self] event in
      if event.type == .leftMouseDown {
        stop_recording()
        return event
      }
      record(event)
      return nil
    }
  }

  // A key press while recording: Esc cancels, one without ⌘, ⌃ or ⌥ is refused.
  func record(_ event: NSEvent) {
    if event.keyCode == UInt16(kVK_Escape) { return stop_recording() }
    guard let hotkey = recorded_hotkey(event) else {
      message.stringValue = "A shortcut needs ⌘, ⌃ or ⌥."
      return
    }
    if controller.register_hotkey(hotkey) {
      stored_hotkey = hotkey
      message.stringValue = ""
    } else {
      message.stringValue = "Another app uses \(hotkey.label)."
    }
    stop_recording()
  }

  // Ends recording with the stored hotkey registered: the new one, or the old one again.
  func stop_recording() {
    if let monitor { NSEvent.removeMonitor(monitor) }
    monitor = nil
    if !controller.register_hotkey(stored_hotkey) {
      message.stringValue =
        "Another app uses \(stored_hotkey.label) (Spotlight? install.sh turns its shortcut off): record another."
    }
    shortcut.title = stored_hotkey.label
  }

  @objc func choose_editor() {
    let picker = NSOpenPanel()
    picker.directoryURL = URL(fileURLWithPath: "/Applications")
    picker.allowedContentTypes = [.applicationBundle]
    picker.prompt = "Choose"
    picker.beginSheetModal(for: window) { [self] response in
      guard response == .OK, let id = picker.url.flatMap(Bundle.init(url:))?.bundleIdentifier else { return }
      editor_id = id
      load()
    }
  }

  @objc func choose_folders() {
    let picker = NSOpenPanel()
    picker.canChooseFiles = false
    picker.canChooseDirectories = true
    picker.allowsMultipleSelection = true
    picker.prompt = "Don't Index"
    picker.beginSheetModal(for: window) { [self] response in
      if response == .OK { add(folders: picker.urls) }
    }
  }

  // Appends folders to the excludes (~ for the home folder), keeping what was typed, and applies them.
  func add(folders: [URL]) {
    excludes.string += folders.map { "\n" + ($0.path as NSString).abbreviatingWithTildeInPath }.joined()
    apply_excludes()
  }

  func windowDidResignKey(_ notification: Notification) {
    if monitor != nil { stop_recording() }
    apply_excludes()
  }

  // Stores the edited excludes and reindexes if they changed. The watcher reads them per event batch.
  func apply_excludes() {
    let lines = excludes.string.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
      .filter { !$0.isEmpty }
    if lines == exclude_lines { return }
    exclude_lines = lines
    controller.reindex()
  }
}

// === Live index ===

// A reindex (index.sh, ~1.3 s wall but ~10 CPU-s of fd's parallel stats, plus ~0.3 s loading)
// follows created, removed and renamed paths. FSEvents batches them for live_latency, the first
// relevant one arms a timer for live_settle so bursts (unzip, git checkout) cost one reindex, and
// reindexes start at least live_min_interval apart so steady churn (a running build or benchmark
// writing new files) costs <= 1/3 of a core. Changes under Library folders, which macOS makes
// several times a second, don't trigger one: the next reindex picks them up. iCloud Drive
// (~/Library/Mobile Documents) does trigger.
let live_latency: CFTimeInterval = 1
let live_settle: TimeInterval = 1
let live_min_interval: TimeInterval = 30

// Mirror index.sh's excludes (tests/test_seek.py checks they stay in sync). Events under them,
// including ~/.cache/seek where the index itself is written, never trigger a reindex.
let live_root_excludes = ["/System", "/Volumes", "/private", "/dev", "/cores", "/Library/Developer", "/opt/homebrew"]
let live_name_excludes: Set<Substring> = [
  "node_modules", ".git", "Caches", ".cache", ".Trash", "__pycache__", ".venv", "target", "DerivedData",
  ".npm", ".pnpm-store", ".rustup", ".cargo", ".vite-plus", ".svelte-kit",
]
// The excludes above plus the user's from Settings: absolute folders, or names (fnmatch globs) at any
// depth. Patterns fd anchors differently (a/b, **/x) only make the watcher over-trigger.
struct Excludes {
  var roots = live_root_excludes
  var name_globs: [String] = []

  init(_ lines: [String]) {
    for pattern in exclude_patterns(lines) {
      if pattern.hasPrefix("/") { roots.append(pattern) } else { name_globs.append(pattern) }
    }
  }
}

let live_change_flags = FSEventStreamEventFlags(
  kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemRenamed
    | kFSEventStreamEventFlagItemCloned)
// FSEvents lost events or coalesced a subtree: anything may have changed
let live_rescan_flags = FSEventStreamEventFlags(
  kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped
    | kFSEventStreamEventFlagKernelDropped)

// Whether an FSEvents file event should trigger a live reindex. Content writes and metadata
// changes can't change the index.
// Flags alone over-report: atomic saves create and rename away temp files, and a file created
// minutes ago still reports ItemCreated on every write. So with `indexed` (hashes of the loaded
// index's paths) an event only counts if the path's existence disagrees with the index.
func is_index_change(
  _ path: String, flags: FSEventStreamEventFlags, excludes: Excludes, indexed: Set<UInt64>? = nil
) -> Bool {
  if flags & live_rescan_flags != 0 { return true }
  if flags & live_change_flags == 0 { return false }
  if excludes.roots.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) { return false }
  var parent: Substring = ""
  for name in path.split(separator: "/") {
    if live_name_excludes.contains(name) || excludes.name_globs.contains(where: { fnmatch($0, String(name), 0) == 0 })
      || name.hasSuffix(".framework") || parent.hasSuffix(".bundle")
      || (name == "Contents" && parent.hasSuffix(".app")) || (parent == "Library" && name != "Mobile Documents")
    {
      return false
    }
    parent = name
  }
  guard let indexed else { return true }
  var info = stat()
  let exists = lstat(path, &info) == 0
  var utf8 = path
  return exists != utf8.withUTF8 { indexed.contains(path_hash($0)) }
}

// Watches / for path changes and calls `reindex` (on main) once they settle. If one is already
// running, `reindex` schedules a retry.
final class LiveIndex {
  let reindex: () -> Void
  var stream: FSEventStreamRef?
  let queue = DispatchQueue(label: "seek.live", qos: .utility)
  var indexed: Set<UInt64>?  // only touched on queue
  var timer: DispatchWorkItem?
  var last_reindex = Date()  // set by Controller.reindex(), starts as the launch reindex

  init(reindex: @escaping () -> Void) { self.reindex = reindex }

  func start() {
    var context = FSEventStreamContext(
      version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
    let callback: FSEventStreamCallback = { _, info, n_events, paths, flags, _ in
      let live = Unmanaged<LiveIndex>.fromOpaque(info!).takeUnretainedValue()
      let paths = unsafeBitCast(paths, to: NSArray.self)
      // filter off main: a build can deliver thousands of (mostly excluded) events per batch
      let excludes = Excludes(exclude_lines)
      let changed = (0..<n_events).contains { idx in
        (paths[idx] as? String).map {
          is_index_change($0, flags: flags[idx], excludes: excludes, indexed: live.indexed)
        }
          ?? false
      }
      if changed { DispatchQueue.main.async { live.schedule() } }
    }
    stream = FSEventStreamCreate(
      nil, callback, &context, ["/"] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), live_latency,
      FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents))
    guard let stream else { fatalError("Seek: FSEventStreamCreate failed") }
    FSEventStreamSetDispatchQueue(stream, queue)
    if !FSEventStreamStart(stream) { fatalError("Seek: FSEventStreamStart failed") }
  }

  // Hashes a freshly loaded index on the event queue, so `indexed` needs no lock.
  func indexed(_ index: PathIndex) {
    queue.async { self.indexed = Set(index.hashes) }
  }

  // Main thread only. Changes during a reindex re-arm the timer, so fd's pass can't miss them.
  func schedule() {
    if timer != nil { return }
    let delay = max(live_settle, live_min_interval - Date().timeIntervalSince(last_reindex))
    let work = DispatchWorkItem { [self] in
      timer = nil
      reindex()
    }
    timer = work
    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
  }
}

// Seek --watch [--index <file>] [--exclude <pattern>]... path ...: prints the paths whose ItemCreated
// event would count as an index change. --index compares against that index's paths, as the app
// does after a load; --exclude adds an exclude as Settings does.
func run_watch_cli(_ args: [String]) -> Never {
  var paths = args
  var user_excludes: [String] = []
  while let idx = paths.firstIndex(of: "--exclude") {
    guard idx + 1 < paths.count else { fail("--exclude needs a pattern", status: 2) }
    user_excludes.append(paths[idx + 1])
    paths.removeSubrange(idx...idx + 1)
  }
  let excludes = Excludes(user_excludes)
  var indexed: Set<UInt64>?
  if let idx = paths.firstIndex(of: "--index") {
    guard idx + 1 < paths.count, let index = try? PathIndex(path: paths[idx + 1]) else {
      fail("--index needs a readable index file", status: 2)
    }
    indexed = Set(index.hashes)
    paths.removeSubrange(idx...idx + 1)
  }
  let created = FSEventStreamEventFlags(kFSEventStreamEventFlagItemCreated)
  for path in paths where is_index_change(path, flags: created, excludes: excludes, indexed: indexed) { print(path) }
  exit(0)
}

extension Controller {
  func start_live_index() {
    live_index = LiveIndex(reindex: { [unowned self] in reindex() })
    live_index?.start()
  }
}

// === Main ===

if let text = flag_value(CommandLine.arguments, "--calc") { run_calc_cli(text) }
if let idx = CommandLine.arguments.firstIndex(of: "--watch") {
  run_watch_cli(Array(CommandLine.arguments[(idx + 1)...]))
}
if CommandLine.arguments.contains("--contact") { run_contact_cli(CommandLine.arguments) }
if CommandLine.arguments.contains("--setting") { run_setting_cli(CommandLine.arguments) }
if CommandLine.arguments.contains("--query") { run_cli(CommandLine.arguments) }
let app = NSApplication.shared
let controller = Controller()
// Seek --ui-check: builds the panel, prints whether the help fits unscrolled, shows a calculator
// answer above two rows (as recents, so their remove buttons are live), selecting each in turn, then
// presses Tab on the folder row and Shift+Tab 4 times, printing the query after each. For Cmd+(Shift+)
// Backspace it prints whether the menu takes it (it must not, or Settings text could not delete a
// line) and whether it clears recents, then whether panel actions are enabled while the panel is
// hidden (they must not be). Then it records a plain K (refused, still recording) and ⌃⌥⇧⌘K in Settings, printing the message and
// shortcut, types excludes and adds two folders as the picker would, printing what is stored. No
// index, usage or Contacts; settings go to a throwaway domain. Tests run it so a crash in panel or
// Settings code, which the other CLI modes never reach, fails.
if CommandLine.arguments.contains("--ui-check") {
  settings.removePersistentDomain(forName: settings_domain)
  controller.build_panel()
  controller.panel.layoutIfNeeded()
  if let help_view = controller.help.documentView as? NSTextView, let layout = help_view.layoutManager,
    let container = help_view.textContainer
  {
    layout.ensureLayout(for: container)
    let height = layout.usedRect(for: container).height + 2 * help_view.textContainerInset.height
    print(height <= controller.help.contentSize.height ? "help fits" : "help scrolls: \(height)")
  }
  let index = PathIndex(bytes: Array("/a/x.txt\n\(NSHomeDirectory())/b c/\n".utf8))
  for query in ["", "2+3"] {
    controller.show_results(
      [Hit(idx: 0, score: 0, length: 8), Hit(idx: 1, score: 0, length: 4)], in: index, query: query, match_count: 2)
    for row in 0..<2 { _ = controller.table.rowView(atRow: row, makeIfNecessary: true) }
    for delta in [1, 1, -1, -1, -1] { controller.move_selection(delta) }
    controller.extend_selection(1)
  }
  controller.table.selectRowIndexes([1], byExtendingSelection: false)
  controller.field.stringValue = ".pdf b -old"
  controller.drill_in()
  print(controller.field.stringValue)
  for _ in 0..<4 {
    controller.drill_up()
    print(controller.field.stringValue)
  }
  controller.build_menu()
  for flags: NSEvent.ModifierFlags in [.command, [.command, .shift]] {
    if let delete = NSEvent.keyEvent(
      with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
      characters: "\u{8}", charactersIgnoringModifiers: "\u{8}", isARepeat: false, keyCode: UInt16(kVK_Delete))
    {
      print(
        "menu takes it:", NSApp.mainMenu?.performKeyEquivalent(with: delete) == true, "clears:", clears_recents(delete))
    }
  }
  print(
    "panel actions while hidden:",
    controller.validateMenuItem(NSMenuItem(title: "", action: #selector(Controller.open_in_editor), keyEquivalent: "")))
  let window = controller.settings_window
  window.load()
  window.record_shortcut()
  for flags: NSEvent.ModifierFlags in [[], [.control, .shift]] {
    if let event = NSEvent.keyEvent(
      with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
      characters: "k", charactersIgnoringModifiers: "k", isARepeat: false, keyCode: UInt16(kVK_ANSI_K))
    {
      window.record(event)
    }
    print(window.message.stringValue, window.shortcut.title, stored_hotkey.label, stored_hotkey.modifiers)
  }
  window.excludes.string = " ~/Movies/ \n\n*.photoslibrary"
  window.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification))
  print(exclude_patterns(exclude_lines).joined(separator: "|"))
  window.add(folders: [URL(fileURLWithPath: NSHomeDirectory() + "/Pictures"), URL(fileURLWithPath: "/data")])
  print(exclude_lines.joined(separator: "|"))
  settings.removePersistentDomain(forName: settings_domain)
  exit(0)
}
app.delegate = controller
app.setActivationPolicy(.accessory)
app.run()
