import Foundation

// === Query filters ===

// Filter tokens (help_sections lists them) are parsed out of the query, the remaining words are the
// fuzzy text. in: matches only what is inside a folder, never the folder itself, and several in: must
// all hold. Size filters never match folders. A filter still being typed (in:, mod:, >, -) filters
// nothing. With age or size filters and no words, results come newest (mod:) or largest first.
struct QueryFilter: Equatable {
  var extensions: [[UInt8]] = []  // with the leading dot
  var want_dir: Bool?  // nil: files and folders
  var prefixes: [[UInt8]] = []
  var parent_substrings: [[UInt8]] = []
  var path_substrings: [[UInt8]] = []  // anywhere in the path: "quoted" text, -word in `excluded`
  var excluded: [QueryFilter] = []  // path conditions (no stat or dir:) of - tokens
  var max_age: Double?  // seconds
  var min_size: Double?  // bytes
  var max_size: Double?
  var needs_stat: Bool { max_age != nil || min_size != nil || max_size != nil }
  var is_empty: Bool { self == QueryFilter() }

  // Whether `wider` accepts every path that this filter accepts, so that narrowing may reuse its matches,
  // as when typing goes on from "in:~/d" to "in:~/dev .pdf".
  func implies(_ wider: QueryFilter) -> Bool {
    (wider.want_dir == nil || wider.want_dir == want_dir)
      && (wider.extensions.isEmpty || !extensions.isEmpty && extensions.allSatisfy(wider.extensions.contains))
      && wider.prefixes.allSatisfy { old in prefixes.contains { $0.starts(with: old) } }
      && wider.parent_substrings.allSatisfy { old in parent_substrings.contains { $0.firstRange(of: old) != nil } }
      && wider.path_substrings.allSatisfy { old in path_substrings.contains { $0.firstRange(of: old) != nil } }
      && wider.excluded.allSatisfy(excluded.contains)
      && max_age ?? .infinity <= wider.max_age ?? .infinity && max_size ?? .infinity <= wider.max_size ?? .infinity
      && min_size ?? 0 >= wider.min_size ?? 0
  }
}

// A unit is required, so "mod:1" and ">10" (on the way to "mod:12h" and ">100mb") filter nothing yet
// rather than starting a full stat sweep.
let age_units: [Substring: Double] = ["h": 3600, "d": 86400, "w": 604800, "mo": 2_592_000, "y": 31_536_000]
let size_units: [Substring: Double] = ["b": 1, "k": 1e3, "kb": 1e3, "m": 1e6, "mb": 1e6, "g": 1e9, "gb": 1e9]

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

// Whitespace-separated, but for "\ " (in pasted paths and Tab's in: folders) and "quoted text". A quote
// opens only at a token's start (or after -), so a 5" in a name stays a plain letter.
func query_tokens(_ query: String) -> [String] {
  var tokens: [String] = [], token = "", quoted = false
  for char in query.replacingOccurrences(of: "\\ ", with: "\u{0}") {
    if char == "\"" && (quoted || token.isEmpty || token == "-") {
      token.append(char)
      if quoted {
        tokens.append(token)
        token = ""
      }
      quoted.toggle()
    } else if char.isWhitespace && !quoted {
      if !token.isEmpty { tokens.append(token) }
      token = ""
    } else {
      token.append(char == "\u{0}" ? " " : char)
    }
  }
  if !token.isEmpty { tokens.append(token) }
  return tokens
}
func query_text(_ tokens: [String]) -> String {
  tokens.map { token in
    let opener = token.hasPrefix("\"") ? 1 : token.hasPrefix("-\"") ? 2 : 0
    if opener == 0 { return token.replacingOccurrences(of: " ", with: "\\ ") }
    return token.count > opener && token.last == "\"" ? token : token + "\""  // close a quote still being typed
  }.joined(separator: " ")
}

func in_token(_ folder: String) -> String {
  let home = NSHomeDirectory()
  let shown = folder == home || folder.hasPrefix(home + "/") ? "~" + folder.dropFirst(home.count) : folder
  return "in:" + shown + (shown.hasSuffix("/") ? "" : "/")
}

// Tab searches inside a folder, keeping the query's filters but not the words that found the folder.
// Shift+Tab steps the last absolute in: up a folder (nil if there is none).
func drill_query(_ query: String, into folder: String) -> String {
  let kept = query_tokens(query).filter { parse_query($0).text.isEmpty && !$0.lowercased().hasPrefix("in:") }
  return query_text([in_token(folder)] + kept) + " "
}
func parent_query(_ query: String) -> String? {
  var tokens = query_tokens(query)
  guard let pos = tokens.lastIndex(where: { in_folder($0) != nil }), let folder = in_folder(tokens[pos]) else {
    return nil
  }
  tokens[pos] = in_token((folder as NSString).deletingLastPathComponent)
  return query_text(tokens) + " "
}

// The folder of an absolute in: token (in:/x, in:~, in:~/x), ~ expanded, slashes collapsed, none trailing.
func in_folder(_ token: String) -> String? {
  guard token.lowercased().hasPrefix("in:") else { return nil }
  var folder = String(token.dropFirst(3))
  if folder == "~" || folder.hasPrefix("~/") { folder = NSHomeDirectory() + folder.dropFirst() }
  guard folder.hasPrefix("/") else { return nil }
  folder = folder.replacingOccurrences(of: "/+", with: "/", options: .regularExpression)
  if folder.count > 1 && folder.hasSuffix("/") { folder.removeLast() }
  return folder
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
    } else if token.first == "\"" {  // "" and a lone " (still being typed) filter nothing
      let text = token.dropFirst().dropLast(token.count > 1 && token.last == "\"" ? 1 : 0)
      if !text.isEmpty {
        filter.path_substrings.append(Array(text.flatMap(fold_cluster)))
        words.append(String(text))
      }
    } else if lowered.hasPrefix("dir:") || lowered.hasPrefix("file:") {
      filter.want_dir = lowered.hasPrefix("dir:")
      let rest = token.drop { $0 != ":" }.dropFirst()
      if !rest.isEmpty { words.append(String(rest)) }
    } else if lowered.hasPrefix("in:") {
      var value = String(token.dropFirst(3))
      if value == "~" || value.hasPrefix("~/") {
        value = NSHomeDirectory() + "/" + value.dropFirst(min(2, value.count))
      }
      value = value.replacingOccurrences(of: "/+", with: "/", options: .regularExpression)  // as paths have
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

@inline(__always) func filter_accepts(
  _ filter: QueryFilter, lower: UnsafePointer<UInt8>, start: Int, base: Int, end: Int, is_dir: Bool
) -> Bool {
  if let want_dir = filter.want_dir, want_dir != is_dir { return false }
  if !path_accepts(filter, lower, start, base, end) { return false }
  // indexed: contains copies each filter, and those retains contend across threads (~30x slower)
  for idx in filter.excluded.indices where path_accepts(filter.excluded[idx], lower, start, base, end) { return false }
  return true
}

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

// A total order, so results don't depend on how the paths were split into parallel chunks.
@inline(__always) func ranks_before(_ lhs: Hit, _ rhs: Hit) -> Bool {
  if lhs.score != rhs.score { return lhs.score > rhs.score }
  if lhs.length != rhs.length { return lhs.length < rhs.length }
  return lhs.idx < rhs.idx
}

// The worst-ranked hit stays at the root.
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

@inline(__always) func heap_keep(_ heap: inout [Hit], _ hit: Hit, best keep: Int) {
  if heap.count < keep {
    heap_push(&heap, hit)
  } else if ranks_before(hit, heap[0]) {
    heap_replace_worst(&heap, hit)
  }
}

func query_terms(_ query: String) -> [[UInt8]] {
  query.split(whereSeparator: \.isWhitespace).map { Array($0.flatMap(fold_cluster).prefix(64)) }
}

@inline(__always) func is_separator(_ byte: UInt8) -> Bool {
  byte == 47 || byte == 95 || byte == 45 || byte == 46 || byte == 32  // / _ - . space
}

// Nil if the term is not a subsequence of the path. Matching runs right to left so letters land in the
// file name rather than parent folders.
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
    } else if orig[match_pos] &- 65 < 26 && orig[match_pos - 1] &- 97 < 26 {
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

// Hidden and Library paths get none: logs and app state change constantly without the user touching
// them.
func recency_bonus(_ index: PathIndex, _ idx: Int, now: TimeInterval) -> Int32 {
  if index.entries[idx].flags & (flag_hidden | flag_library) != 0 { return 0 }
  var info = stat()
  if lstat(index.path(idx), &info) != 0 { return 0 }
  let age = now - TimeInterval(info.st_mtimespec.tv_sec)
  if age < 0 { return 0 }  // future mtimes (bad clocks, archives) are not recent
  return age < 86400 ? 30 : age < 7 * 86400 ? 20 : age < 30 * 86400 ? 10 : 0
}

// Lifts git repositories above same-name folders, even ones modified more recently (recency adds at most
// 30). index.sh skips .git, so this checks live.
func project_bonus(_ index: PathIndex, _ idx: Int) -> Int32 {
  var info = stat()
  return index.is_dir(idx) && lstat(index.path(idx) + "/.git", &info) == 0 ? 35 : 0
}

struct SearchResult {
  let hits: [Hit]  // best `limit` matches, ranked
  let matches: Matches
}

// Every path a query matches, one bit per index entry.
struct Matches {
  let bits: [UInt64], count: Int
  init(_ bits: [UInt64]) { (self.bits, count) = (bits, bits.reduce(0) { $0 + $1.nonzeroBitCount }) }
}

// Nil if a newer search started meanwhile. `candidates` are an earlier query's matches that contain all
// of this one's (see NarrowingSearch).
func search(
  _ index: PathIndex, terms: [[UInt8]], filter: QueryFilter, limit: Int, candidates: Matches?, boosts: Boosts?,
  generation: Generation, gen: Int
) -> SearchResult? {
  if terms.isEmpty && filter.is_empty {
    return SearchResult(hits: Array((boosts?.recent ?? []).prefix(limit)), matches: Matches([]))
  }
  let has_filter = !filter.is_empty
  let by_stat = terms.isEmpty && filter.needs_stat  // newest or largest first, see stat_rank
  let query_mask = terms.joined().reduce(live_bit) { $0 | char_bits[Int($1)] }
  // candidates for the recency and project re-rank: broad searches (.pdf, kind:image) tie thousands
  let keep = max(limit, 10000)
  let n_words = (index.count + 63) / 64  // of 64 entries each, as in Matches
  // lstat contends in the kernel: more than 10 at once take twice the CPU time and are no faster
  let n_chunks = max(1, min(filter.needs_stat ? 10 : 256, (candidates?.count ?? index.count) / 2048))
  var chunk_hits = [[Hit]](repeating: [], count: n_chunks)
  var matches = [UInt64](repeating: 0, count: n_words)
  let term_bufs = terms.map { term in
    let ptr = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: term.count)
    _ = ptr.initialize(from: term)
    return UnsafeBufferPointer(ptr)
  }
  defer { term_bufs.forEach { $0.deallocate() } }
  let bonus = boosts?.bonus ?? []
  let now = Date().timeIntervalSince1970

  let entries = index.entries
  // the last word's bits past the last entry stay out
  let all = candidates?.bits ?? (0..<n_words).map { ~0 >> UInt64(max(0, ($0 + 1) * 64 - index.count)) }
  all.withUnsafeBufferPointer { all in
    chunk_hits.withUnsafeMutableBufferPointer { out_hits in
      matches.withUnsafeMutableBufferPointer { out_matches in
        DispatchQueue.concurrentPerform(iterations: n_chunks) { chunk in
          let positions = UnsafeMutablePointer<Int>.allocate(capacity: 64)
          defer { positions.deallocate() }
          let scratch = Scratch(index)
          var hits: [Hit] = []
          for word in n_words * chunk / n_chunks..<n_words * (chunk + 1) / n_chunks {
            if word & 63 == 0 && generation.current() != gen { return }
            var left = all[word]
            next_path: while left != 0 {
              let bit = left.trailingZeroBitCount, path_idx = word * 64 + bit
              left &= left - 1
              let entry = entries[path_idx]
              if entry.mask & query_mask != query_mask { continue }
              let end = index.load(entry, into: scratch), base = scratch.base
              if has_filter
                && !filter_accepts(filter, lower: scratch.lower, start: 0, base: base, end: end, is_dir: entry.is_dir)
              {
                continue
              }
              var total: Int32 = 0
              for term in term_bufs {
                guard
                  let term_score = score_term(
                    term, lower: scratch.lower, orig: scratch.orig, start: 0, end: end, base: base,
                    positions: positions)
                else { continue next_path }
                total += term_score
              }
              if filter.needs_stat {
                scratch.orig[end] = 0
                let c_path = UnsafeRawPointer(scratch.orig).assumingMemoryBound(to: CChar.self)
                guard let rank = stat_rank(filter, path: c_path, now: now) else { continue }
                if by_stat { total = rank }
              }
              out_matches[word] |= 1 << UInt64(bit)
              // tens of points: next to a stat rank (seconds, or 1e6 per size doubling) these only break ties
              total -= Int32(end / 10)  // prefer shorter, shallower paths
              if entry.flags & flag_app != 0 { total += 40 }
              if entry.flags & flag_installed != 0 { total += 40 }
              if entry.flags & flag_hidden != 0 { total -= 25 }
              if entry.flags & flag_library != 0 { total -= 20 }
              if !bonus.isEmpty { total += Int32(bonus[path_idx]) }
              heap_keep(&hits, Hit(idx: Int32(path_idx), score: total, length: Int32(end)), best: keep)
            }
          }
          out_hits[chunk] = hits
        }
      }
    }
  }
  if generation.current() != gen { return nil }
  var best: [Hit] = []
  for hit in chunk_hits.joined() { heap_keep(&best, hit, best: keep) }
  best.sort(by: ranks_before)
  // recency adds at most 30 and a project 35, so only hits that close to the last row can reach it
  let last_score = best.prefix(limit).last?.score ?? 0
  best.removeAll { $0.score + (entries[Int($0.idx)].is_dir ? 65 : 30) < last_score }
  best.withUnsafeMutableBufferPointer { best in
    let n_parts = min(10, best.count)  // lstat gains nothing from more threads
    DispatchQueue.concurrentPerform(iterations: n_parts) { part in
      for pos in stride(from: part, to: best.count, by: n_parts) {
        let hit = best[pos], idx = Int(hit.idx)
        let bonus = recency_bonus(index, idx, now: now) + project_bonus(index, idx)
        best[pos] = Hit(idx: hit.idx, score: hit.score + bonus, length: hit.length)
      }
    }
  }
  return SearchResult(
    hits: Array(best.sorted(by: ranks_before).prefix(limit)),
    matches: Matches(matches))
}

// Pasted paths match like filters (ignoring case and NFD padding), so "/applications" pins
// /Applications.
func pin_pasted_path(_ query: String, _ index: PathIndex, _ hits: [Hit], limit: Int) -> [Hit] {
  var path = query.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "\\ ", with: " ")
  if path == "~" || path.hasPrefix("~/") { path = NSHomeDirectory() + path.dropFirst() }
  while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
  guard path.hasPrefix("/") else { return hits }
  let target = Array(path.flatMap(fold_cluster))
  let scratch = Scratch(index), lower = scratch.lower
  let mask = target.reduce(live_bit) { $0 | char_bits[Int($1)] }
  let found = index.entries.firstIndex { entry in
    if entry.mask & mask != mask { return false }
    let end = index.load(entry, into: scratch)
    return end >= target.count && lower[1] == target[min(1, target.count - 1)]
      && padded_match(lower, 0, end, target).map { stop in (stop..<end).allSatisfy { lower[$0] == 0 } } == true
  }
  guard let found else { return hits }
  return [Hit(idx: Int32(found), score: 0, length: 0)] + hits.filter { $0.idx != found }.prefix(limit - 1)
}

// Byte offsets (from the path's start) of the letters the query terms matched in one path.
func match_offsets(_ index: PathIndex, idx: Int, query: String) -> Set<Int> {
  let scratch = Scratch(index)
  let end = index.load(index.entries[idx], into: scratch)
  var offsets = Set<Int>()
  let positions = UnsafeMutablePointer<Int>.allocate(capacity: 64)
  defer { positions.deallocate() }
  for term in query_terms(query) {
    term.withUnsafeBufferPointer { term_buf in
      if score_term(
        term_buf, lower: scratch.lower, orig: scratch.orig, start: 0, end: end, base: scratch.base,
        positions: positions) != nil
      {
        offsets.formUnion((0..<term.count).map { positions[$0] })
      }
    }
  }
  return offsets
}

// An earlier query's matches hold all of the current one's if the current filter implies its filter and
// each of its terms prefixes the term at the same position, so a keystroke only rescans those.
struct NarrowingSearch {
  var index: PathIndex?
  var stack: [(filter: QueryFilter, terms: [[UInt8]], matches: Matches)] = []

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

func frecency(_ usage: Usage, now: TimeInterval) -> Double {
  Double(usage.count) * pow(0.5, max(0, now - usage.last) / 86400 / frecency_half_life_days)
}

func frecency_bonus(_ usage: Usage, now: TimeInterval) -> Int16 {
  Int16(min(frecency_max_bonus, (frecency_scale * log2(1 + frecency(usage, now: now))).rounded()))
}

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

func record_usage(_ usage: inout [String: Usage], path: String, now: TimeInterval) {
  usage[path, default: Usage(count: 0, last: now)].count += 1
  usage[path]?.last = now
  if usage.count <= max_usage_entries { return }
  let ranked = usage.sorted { frecency($0.value, now: now) > frecency($1.value, now: now) }
  usage = Dictionary(uniqueKeysWithValues: ranked.prefix(max_usage_entries).map { ($0.key, $0.value) })
}

// FNV-1a of a path's bytes: finds usage paths in the index and indexed paths for the live watcher.
let fnv_offset: UInt64 = 0xcbf2_9ce4_8422_2325
@inline(__always) func fnv_step(_ hash: UInt64, _ byte: UInt8) -> UInt64 { (hash ^ UInt64(byte)) &* 0x100_0000_01b3 }
@inline(__always) func path_hash(_ bytes: UnsafeBufferPointer<UInt8>) -> UInt64 {
  bytes.reduce(fnv_offset, fnv_step)
}

struct Boosts {
  let bonus: [Int16]  // frecency bonus per path index
  let recent: [Hit]  // what an empty query shows: indexed paths that still exist, most recently opened first
}

// Nil without usage. Opened paths that the index leaves out get no boost and are not listed as recent.
func make_boosts(_ index: PathIndex, usage: [String: Usage], now: TimeInterval) -> Boosts? {
  if usage.isEmpty { return nil }
  var bonus = [Int16](repeating: 0, count: index.count)
  var opened: [(idx: Int32, last: TimeInterval)] = []
  for (path, usage) in usage {
    guard let idx = index.find(path) else { continue }
    bonus[idx] = frecency_bonus(usage, now: now)
    opened.append((Int32(idx), usage.last))
  }
  let recent = opened.sorted { $0.last > $1.last }.lazy.map(\.idx).filter { idx in
    var info = stat()
    return lstat(index.path(Int(idx)), &info) == 0
  }.prefix(max_recent).map { Hit(idx: $0, score: 0, length: 0) }
  return Boosts(bonus: bonus, recent: Array(recent))
}
