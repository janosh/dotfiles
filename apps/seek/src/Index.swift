import Foundation

let default_index_path = "\(NSHomeDirectory())/.cache/seek/paths.txt"  // the index is built from it, beside it

// === Index ===

let flag_app: UInt8 = 1
let flag_hidden: UInt8 = 2
let flag_library: UInt8 = 4
let flag_installed: UInt8 = 8  // a .app directly in an Applications folder (or its Utilities)
let flag_dir: UInt8 = 16  // a folder (fd lists it with a trailing "/")
let flag_folded: UInt8 = 32  // a non-ASCII name: its matching form follows it in PathStore.names
let app_dirs: [[UInt8]] = ["/Applications", "/System/Applications", "\(NSHomeDirectory())/Applications"].flatMap {
  [Array($0.utf8), Array("\($0)/Utilities".utf8)]
}

// One bit per letter and digit, all other bytes share 27 bits. A path can only match a query if its
// mask contains the query's mask, which rejects most paths with one AND. The last bit, which every
// query asks for too, marks paths that no patch removed.
let live_bit: UInt64 = 1 << 63
let char_bits: [UInt64] = (0..<256).map { byte in
  let lowered = byte >= 65 && byte <= 90 ? byte + 32 : byte
  if lowered >= 97 && lowered <= 122 { return 1 << UInt64(lowered - 97) }
  if lowered >= 48 && lowered <= 57 { return 1 << UInt64(26 + lowered - 48) }
  return 1 << UInt64(36 + lowered % 27)
}
@inline(__always) func char_mask(_ bytes: some Sequence<UInt8>) -> UInt64 {
  bytes.reduce(live_bit) { $0 | char_bits[Int($1)] }
}

// Lowercased and NFC, so "Ä", "ä" and NFD "a\u{308}" (~90% of non-ASCII names in a real index) match,
// while a stays distinct. Clusters that fold longer ("İ") stay as they are, since paths fold in place.
func fold_cluster(_ cluster: Character) -> [UInt8] {
  let original = String(cluster)
  let folded = original.lowercased().precomposedStringWithCanonicalMapping
  return (folded.utf8.count <= original.utf8.count ? folded : original).utf8.map { $0 &- 65 < 26 ? $0 + 32 : $0 }
}

func fold(_ text: some StringProtocol) -> [UInt8] { text.flatMap(fold_cluster) }

// Pads shorter forms with 0 bytes, so that byte offsets still line up with the original path. Invalid
// UTF-8 only gets ASCII lowercasing, as decoding it would shift every offset after it.
func fold_path(
  _ src: UnsafeBufferPointer<UInt8>, _ dst: UnsafeMutableBufferPointer<UInt8>, cache: inout [[UInt8]: [UInt8]]
) {
  let text = String(decoding: src, as: UTF8.self)
  guard text.utf8.elementsEqual(src) else { return }
  var pos = 0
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

@inline(__always) func newline(_ src: UnsafeBufferPointer<UInt8>, from: Int) -> Int {
  guard let hit = memchr(src.baseAddress! + from, 10, src.count - from) else { return src.count }
  return UnsafeRawPointer(src.baseAddress!).distance(to: UnsafeRawPointer(hit))
}

// A folder with more direct children (a large dataset) is one row in the index, plus
// any opened paths inside: in: and Tab scan it on demand (FolderScan).
let collapse_over = 2000

@inline(__always) func is_within(_ text: UnsafePointer<UInt8>, _ length: Int, _ folder: [UInt8]) -> Bool {
  length >= folder.count && memcmp(text, folder, folder.count) == 0
    && (length == folder.count || text[folder.count] == 47)
}

func outermost(_ folders: [[UInt8]]) -> [[UInt8]] {
  let all = Set(folders)
  return folders.filter { folder in
    !folder.indices.dropFirst().contains { folder[$0] == 47 && all.contains(Array(folder[..<$0])) }
  }
}

func each_line(_ src: UnsafeBufferPointer<UInt8>, _ body: (Int, Int) -> Void) {
  var start = 0
  while start < src.count {
    let end = newline(src, from: start)
    if end > start { body(start, end) }
    start = end + 1
  }
}

// Length of the folder part of the path in src[start..<end], ignoring a folder's trailing "/".
@inline(__always) func parent_length(_ src: UnsafeBufferPointer<UInt8>, _ start: Int, _ end: Int) -> Int {
  var slash = end - (end > start + 1 && src[end - 1] == 47 ? 2 : 1)
  while slash > start && src[slash] != 47 { slash -= 1 }
  return slash - start
}

// Children of / never collapse.
func huge_folders(_ src: UnsafeBufferPointer<UInt8>) -> [[UInt8]] {
  var counts: [UInt64: Int] = [:], huge: [[UInt8]] = []
  // fd lists siblings mostly in runs, so count a run of lines with the same parent with one lookup
  var run = (start: 0, length: 0, count: 0)
  func flush() {
    if run.length == 0 { return }
    let parent = UnsafeBufferPointer(rebasing: src[run.start..<run.start + run.length])
    let before = counts[path_hash(parent), default: 0]
    counts[path_hash(parent)] = before + run.count
    if before <= collapse_over && before + run.count > collapse_over { huge.append(Array(parent)) }
  }
  each_line(src) { start, end in
    let length = parent_length(src, start, end)
    if length != run.length || memcmp(src.baseAddress! + start, src.baseAddress! + run.start, length) != 0 {
      flush()
      run = (start, length, 0)
    }
    run.count += 1
  }
  flush()
  return outermost(huge)
}

// === Index storage ===

// Sections of an index file start at multiples of this, the largest page size of any Mac.
let page_bytes = 16384
typealias IndexSection = (base: UnsafeRawPointer?, count: Int, bytes: Int)
func page_aligned(_ bytes: Int) -> Int { (bytes + page_bytes - 1) / page_bytes * page_bytes }

// Append-only storage, shared by an index and the patched ones made from it: each reads only what it
// knows about, so a patch appends without copying or disturbing searches on the old one. Its pages
// are zeroed and take no memory until written, so it can be sized for the worst case.
final class Arena<Element> {
  let base: UnsafeMutablePointer<Element>
  let capacity: Int
  private(set) var count: Int
  private let size: Int
  var bytes: Int { count * MemoryLayout<Element>.stride }
  var section: IndexSection { (UnsafeRawPointer(base), count, bytes) }

  init(capacity: Int, count: Int = 0) {
    self.capacity = capacity
    self.count = count
    size = page_aligned(max(1, capacity * MemoryLayout<Element>.stride))
    let address = mmap(nil, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0)
    guard let address, address != MAP_FAILED else { fatalError("Seek: cannot map \(size) bytes") }
    base = address.bindMemory(to: Element.self, capacity: capacity)
  }

  // Starts with `count` elements of a file. Pages stay the file's, which macOS can drop and reread
  // and doesn't count as Seek's memory, until a patch writes to one (the file never changes).
  convenience init(file: Int32, offset: Int, count: Int, slack: Int) throws {
    self.init(capacity: count + slack, count: count)
    let flags = MAP_PRIVATE | MAP_FIXED
    if count > 0, mmap(base, page_aligned(bytes), PROT_READ | PROT_WRITE, flags, file, off_t(offset)) == MAP_FAILED {
      throw CocoaError(.fileReadUnknown)
    }
  }

  deinit { munmap(base, size) }

  // Offset of the appended items, nil when full. Offsets are Int32 in Entry and Dir.
  func append(_ items: UnsafeBufferPointer<Element>) -> Int? {
    guard count + items.count <= min(capacity, Int(Int32.max)) else { return nil }
    if let source = items.baseAddress { (base + count).update(from: source, count: items.count) }
    count += items.count
    return count - items.count
  }

  func append(_ item: Element) -> Int? {
    withUnsafePointer(to: item) { append(UnsafeBufferPointer(start: $0, count: 1)) }
  }

  func prefetch() { madvise(base, bytes, MADV_WILLNEED) }
}

// Open addressing from path hashes to entry or folder numbers (+ 1, as 0 is an empty slot). Whoever
// looks one up compares the path itself, so a slot needs only 4 bytes.
struct HashTable {
  let slots: Arena<Int32>  // a power of two
  var used = 0
  var is_crowded: Bool { used * 4 >= slots.count * 3 }

  init(slots: Arena<Int32> = Arena(capacity: 1024, count: 1024), used: Int = 0) {
    (self.slots, self.used) = (slots, used)
  }

  // Twice the size of a crowded table, with the `items` it holds.
  init(replacing table: HashTable, _ items: some Sequence<(UInt64, Int)>) {
    self.init(slots: Arena(capacity: table.slots.count * 2, count: table.slots.count * 2))
    for (hash, idx) in items { insert(hash, idx) }
  }

  @inline(__always) private func slot(_ hash: UInt64) -> Int {
    Int(truncatingIfNeeded: hash ^ hash >> 32) & (slots.count - 1)
  }

  mutating func insert(_ hash: UInt64, _ idx: Int) {
    var slot = slot(hash)
    while slots.base[slot] != 0 { slot = (slot + 1) & (slots.count - 1) }
    slots.base[slot] = Int32(idx + 1)
    used += 1
  }

  @inline(__always) func first(_ hash: UInt64, where matches: (Int) -> Bool) -> Int? {
    var slot = slot(hash)
    while slots.base[slot] != 0 {
      let idx = Int(slots.base[slot]) - 1
      if matches(idx) { return idx }
      slot = (slot + 1) & (slots.count - 1)
    }
    return nil
  }
}

// 16 bytes per path. The text lives in PathStore.names and .dir_text, each folder's path once, so
// the index holds ~20% of the path bytes a flat list would.
struct Entry {
  var mask: UInt64  // char_bits of the path and live_bit, 0 once a patch removed it
  let name: Int32  // offset in PathStore.names of the last component, which ends at a newline
  let packed: UInt32  // parent folder (index into PathStore.dirs, or no_dir) << 8 | flags
  var dir: Int { Int(packed >> 8) }
  var flags: UInt8 { UInt8(truncatingIfNeeded: packed) }
  var is_dir: Bool { packed & UInt32(flag_dir) != 0 }
}
let no_dir = 0xff_ffff  // a path without "/", stored whole as its name

struct Dir {
  let hash: UInt64  // path_hash of the folder's path
  let start: Int32  // offset of the folder's path, without trailing "/", in PathStore.dir_text
  let length: Int32
  let folded: Bool  // non-ASCII: the matching form follows the path
}

// Of the entry with the same number. A date of 0 is not known (yet).
struct FileStat {
  var modified = 0, size = 0  // seconds since 1970, bytes

  init() {}

  // Nil if nothing is there. Links are not followed.
  @inline(__always) init?(_ path: UnsafePointer<CChar>) {
    guard let info = file_info(path) else { return nil }
    (modified, size) = (info.st_mtimespec.tv_sec, Int(info.st_size))
  }
}

// macOS reports a write only once the file is closed, so stored dates this recent (seconds) are not
// trusted: logs and databases stay open for hours.
let live_stat_age = 86400

struct PathStore {
  let names: Arena<UInt8>, dir_text: Arena<UInt8>, dirs: Arena<Dir>, entries: Arena<Entry>, stats: Arena<FileStat>
  var by_path: HashTable, by_folder: HashTable

  // Text capacity covers every path twice, as the matching form follows non-ASCII ones. Reading a
  // name may overshoot by its length, hence the extra.
  init(max_bytes: Int) {
    names = Arena(capacity: 2 * max_bytes + 1 << 16)
    dir_text = Arena(capacity: 2 * max_bytes + 1 << 16)
    dirs = Arena(capacity: max_bytes + 1)
    entries = Arena(capacity: max_bytes + 1)
    stats = Arena(capacity: max_bytes + 1)
    (by_path, by_folder) = (HashTable(), HashTable())
  }

  // Maps the sections of an index file (see PathIndex.save), with room for patches to append.
  init(file: Int32, offsets: [Int], counts: [Int], used: (Int, Int)) throws {
    names = try Arena(file: file, offset: offsets[0], count: counts[0], slack: 1 << 25)
    dir_text = try Arena(file: file, offset: offsets[1], count: counts[1], slack: 1 << 25)
    dirs = try Arena(file: file, offset: offsets[2], count: counts[2], slack: 1 << 17)
    entries = try Arena(file: file, offset: offsets[3], count: counts[3], slack: 1 << 18)
    stats = try Arena(file: file, offset: offsets[6], count: counts[6], slack: 1 << 18)
    by_path = HashTable(slots: try Arena(file: file, offset: offsets[4], count: counts[4], slack: 0), used: used.0)
    by_folder = HashTable(slots: try Arena(file: file, offset: offsets[5], count: counts[5], slack: 0), used: used.1)
  }

  @inline(__always) func is_folder(_ dir: Int, _ text: UnsafeBufferPointer<UInt8>) -> Bool {
    let folder = dirs.base[dir]
    return Int(folder.length) == text.count
      && (text.isEmpty || memcmp(dir_text.base + Int(folder.start), text.baseAddress!, text.count) == 0)
  }

  @inline(__always) func is_named(_ entry: Entry, _ name: UnsafeBufferPointer<UInt8>) -> Bool {
    let stored = names.base + Int(entry.name)
    return stored[name.count] == 10 && (name.isEmpty || memcmp(stored, name.baseAddress!, name.count) == 0)
  }

  func entry_hash(_ entry: Entry) -> UInt64 {
    var hash = entry.dir == no_dir ? fnv_offset : fnv_step(dirs.base[entry.dir].hash, 47)
    var name = names.base + Int(entry.name)
    while name.pointee != 10 {
      hash = fnv_step(hash, name.pointee)
      name += 1
    }
    return hash
  }
}

// Per-thread buffers that hold one path at a time while matching: the original bytes and the
// matching form (see fold_path), at the same offsets.
final class Scratch {
  let orig: UnsafeMutablePointer<UInt8>
  let lower: UnsafeMutablePointer<UInt8>
  var dir = -1  // folder currently in the buffers
  var base = 0  // where the name starts

  init(_ index: PathIndex) {
    orig = .allocate(capacity: index.max_length + 2)
    lower = .allocate(capacity: index.max_length + 2)
  }

  // The path of this length in `orig`, for system calls.
  @inline(__always) func c_path(_ length: Int) -> UnsafePointer<CChar> {
    orig[length] = 0
    return UnsafeRawPointer(orig).assumingMemoryBound(to: CChar.self)
  }

  deinit {
    orig.deallocate()
    lower.deallocate()
  }
}

@inline(__always) func lower_ascii(_ src: UnsafePointer<UInt8>, _ dst: UnsafeMutablePointer<UInt8>, _ count: Int) {
  for idx in 0..<count {
    let byte = src[idx]
    dst[idx] = byte &- 65 < 26 ? byte + 32 : byte
  }
}

struct LineInfo {
  var end: Int  // without a folder's trailing "/"
  var slash: Int  // the "/" before its name, -1 if none
  var mask: UInt64
  var hash: UInt64, dir_hash: UInt64  // path_hash of the path and of its part before `slash`
  var flags: UInt8
}
let library_bytes = Array("/Library/".utf8)

struct IndexBuilder {
  private var store: PathStore
  private var max_length = 0, n_live = 0
  private var fold = [UInt8](repeating: 0, count: 4096), cache: [[UInt8]: [UInt8]] = [:]
  private var last_dir = no_dir  // fd lists siblings together, so most lines reuse the previous folder
  var count: Int { store.entries.count }

  init(max_bytes: Int) { store = PathStore(max_bytes: max_bytes) }

  // Appends to the storage of `index`, whose `n_live` paths remain.
  init(extending index: PathIndex, n_live: Int) {
    (store, max_length, self.n_live) = (index.store, index.max_length, n_live)
  }

  func index(collapsed: [String] = []) -> PathIndex {
    PathIndex(store, count: count, n_live: n_live, max_length: max_length, collapsed: collapsed)
  }

  // A trailing "/" marks folders. False if the storage is full.
  mutating func add(_ src: UnsafeBufferPointer<UInt8>, _ start: Int, _ line_end: Int) -> Bool {
    let info = analyze(src, start, line_end)
    let non_ascii = src[start..<info.end].contains { $0 >= 128 }
    if non_ascii { fold_line(src, start, info.end) }
    var dir = no_dir
    if info.slash >= 0 {
      let folder = UnsafeBufferPointer(rebasing: src[start..<info.slash])
      if last_dir != no_dir && store.is_folder(last_dir, folder) {
        dir = last_dir
      } else if let known = store.by_folder.first(info.dir_hash, where: { store.is_folder($0, folder) }) {
        dir = known
      } else {
        guard let added = add_folder(folder, hash: info.dir_hash) else { return false }
        dir = added
      }
      last_dir = dir
    }
    let name = UnsafeBufferPointer(rebasing: src[(info.slash < 0 ? start : info.slash + 1)..<info.end])
    let entries = store.entries.base
    let known = store.by_path.first(info.hash) { idx in
      entries[idx].mask != 0 && entries[idx].dir == dir && store.is_named(entries[idx], name)
    }
    if known != nil { return true }
    guard let offset = store.names.append(name), store.names.append(10) != nil else { return false }
    var flags = info.flags, mask = info.mask
    if non_ascii {
      // mask what matching compares against: the folded form
      mask = char_mask(fold[..<(info.end - start)])
      if name.contains(where: { $0 >= 128 }) {
        flags |= flag_folded
        let folded = fold[(info.end - start - name.count)..<(info.end - start)]
        guard folded.withUnsafeBufferPointer({ store.names.append($0) }) != nil else { return false }
      }
    }
    let entry = Entry(mask: mask, name: Int32(offset), packed: UInt32(dir) << 8 | UInt32(flags))
    guard let idx = store.entries.append(entry), store.stats.append(FileStat()) != nil else { return false }
    store.by_path.insert(info.hash, idx)
    if store.by_path.is_crowded {
      let live = (0..<count).lazy.filter { entries[$0].mask != 0 }
      store.by_path = HashTable(replacing: store.by_path, live.map { [store] in (store.entry_hash(entries[$0]), $0) })
    }
    max_length = max(max_length, info.end - start)
    n_live += 1
    return true
  }

  private mutating func add_folder(_ folder: UnsafeBufferPointer<UInt8>, hash: UInt64) -> Int? {
    let folded = folder.contains { $0 >= 128 }
    guard let start = store.dir_text.append(folder),
      !folded || fold[..<folder.count].withUnsafeBufferPointer({ store.dir_text.append($0) }) != nil,
      let idx = store.dirs.append(Dir(hash: hash, start: Int32(start), length: Int32(folder.count), folded: folded)),
      idx < no_dir
    else { return nil }
    store.by_folder.insert(hash, idx)
    if store.by_folder.is_crowded {
      let dirs = store.dirs
      store.by_folder = HashTable(replacing: store.by_folder, (0..<dirs.count).lazy.map { (dirs.base[$0].hash, $0) })
    }
    return idx
  }

  private func analyze(_ src: UnsafeBufferPointer<UInt8>, _ start: Int, _ line_end: Int) -> LineInfo {
    var mask = live_bit, flags: UInt8 = 0, hash = fnv_offset, dir_hash = fnv_offset, slash = -1
    let is_dir = line_end > start + 1 && src[line_end - 1] == 47
    let end = is_dir ? line_end - 1 : line_end
    if is_dir { flags |= flag_dir }
    char_bits.withUnsafeBufferPointer { bits in
      for idx in start..<end {
        let byte = src[idx]
        mask |= bits[Int(byte)]
        if byte == 47 {
          (slash, dir_hash) = (idx, hash)
          if line_end - idx >= 9 && memcmp(src.baseAddress! + idx, library_bytes, 9) == 0 { flags |= flag_library }
        } else if byte == 46 && idx > start && src[idx - 1] == 47 {
          flags |= flag_hidden
        }
        hash = fnv_step(hash, byte)
      }
    }
    if end - start > 4
      && strncasecmp(UnsafeRawPointer(src.baseAddress! + end - 4).assumingMemoryBound(to: CChar.self), ".app", 4) == 0
    {
      flags |= flag_app
      let parent = src[start..<max(start, slash)]
      if app_dirs.contains(where: { parent.elementsEqual($0) }) { flags |= flag_installed }
    }
    return LineInfo(end: end, slash: slash, mask: mask, hash: hash, dir_hash: dir_hash, flags: flags)
  }

  private mutating func fold_line(_ src: UnsafeBufferPointer<UInt8>, _ lo: Int, _ hi: Int) {
    if hi - lo > fold.count { fold = [UInt8](repeating: 0, count: (hi - lo) * 2) }
    fold.withUnsafeMutableBufferPointer { dst in
      lower_ascii(src.baseAddress! + lo, dst.baseAddress!, hi - lo)
      fold_path(
        UnsafeBufferPointer(rebasing: src[lo..<hi]), UnsafeMutableBufferPointer(rebasing: dst[..<(hi - lo)]),
        cache: &cache)
    }
  }
}

// Patches mark removed entries and update dates and sizes in place, so an older index gets that too, and
// append new entries, which only the patched index sees. All of it happens on one queue (Indexer.patch_queue).
final class PathIndex: @unchecked Sendable {
  let store: PathStore
  let entries: UnsafeBufferPointer<Entry>
  let n_live: Int  // entries not removed
  let max_length: Int  // longest path
  let collapsed: [String]  // huge folders whose contents the index leaves out

  fileprivate init(_ store: PathStore, count: Int, n_live: Int, max_length: Int, collapsed: [String]) {
    self.store = store
    entries = UnsafeBufferPointer(start: store.entries.base, count: count)
    (self.n_live, self.max_length, self.collapsed) = (n_live, max_length, collapsed)
  }

  // Newline-separated paths, few enough to fit.
  convenience init(bytes: [UInt8]) {
    var builder = IndexBuilder(max_bytes: bytes.count)
    bytes.withUnsafeBufferPointer { src in each_line(src) { _ = builder.add(src, $0, $1) } }
    let built = builder.index()
    self.init(built.store, count: built.count, n_live: built.n_live, max_length: built.max_length, collapsed: [])
  }

  // Parses index.sh's output (folders end in "/"), leaving out what is in huge folders except for
  // `opened` paths, or maps a file written by save().
  static func open(_ path: String, opened: [String]) throws -> PathIndex {
    let data = try Data(contentsOf: URL(fileURLWithPath: path), options: .alwaysMapped)
    if data.starts(with: index_magic) { return try map(path) }
    guard data.count < Int32.max else { throw CocoaError(.fileReadTooLarge) }
    return try data.withUnsafeBytes { raw in
      let src = raw.bindMemory(to: UInt8.self)
      let huge = huge_folders(src)
      var builder = IndexBuilder(max_bytes: src.count), full = false
      var run = (start: 0, length: -1), skipped = false  // lines with the same parent
      each_line(src) { start, end in
        if !huge.isEmpty {
          let length = parent_length(src, start, end)
          if length != run.length || memcmp(src.baseAddress! + start, src.baseAddress! + run.start, length) != 0 {
            skipped = huge.contains { is_within(src.baseAddress! + start, length, $0) }
            run = (start, length)
          }
          if skipped { return }
        }
        if !builder.add(src, start, end) { full = true }
      }
      for path in opened {
        guard let item = on_disk(path) else { continue }
        Array((path + (item == .folder ? "/" : "")).utf8).withUnsafeBufferPointer { line in
          let parent = parent_length(line, 0, line.count)
          if huge.contains(where: { is_within(line.baseAddress!, parent, $0) }), !builder.add(line, 0, line.count) {
            full = true
          }
        }
      }
      if full { throw CocoaError(.fileReadTooLarge) }
      return builder.index(collapsed: huge.map { String(decoding: $0, as: UTF8.self) })
    }
  }

  // Writes the index for map(): index_magic, a page of header, then each section on its own pages.
  func save(to path: String) throws {
    let folders = Array(collapsed.joined(separator: "\n").utf8)
    try folders.withUnsafeBytes { folder_bytes in
      let sections = [
        store.names.section, store.dir_text.section, store.dirs.section, store.entries.section,
        store.by_path.slots.section, store.by_folder.slots.section, store.stats.section,
        (folder_bytes.baseAddress, folder_bytes.count, folder_bytes.count),
      ]
      let header =
        [build_stamp, n_live, max_length, store.by_path.used, store.by_folder.used]
        + sections.map(\.count) + sections.map(\.bytes)
      let tmp_path = path + ".tmp"  // renamed into place: a mapped file must never change
      guard FileManager.default.createFile(atPath: tmp_path, contents: nil),
        let file = FileHandle(forWritingAtPath: tmp_path)
      else { throw CocoaError(.fileWriteUnknown) }
      try file.write(contentsOf: Data(index_magic) + header.withUnsafeBytes { Data($0) })
      var offset = page_bytes
      for (base, _, bytes) in sections {
        try file.seek(toOffset: UInt64(offset))
        if let base, bytes > 0 {
          let data = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: base), count: bytes, deallocator: .none)
          try file.write(contentsOf: data)
        }
        offset += page_aligned(bytes)
      }
      try file.truncate(atOffset: UInt64(offset))
      try file.close()
      if rename(tmp_path, path) != 0 { throw CocoaError(.fileWriteUnknown) }
    }
  }

  private static func map(_ path: String) throws -> PathIndex {
    let file = try FileHandle(forReadingFrom: URL(fileURLWithPath: path)), fd = file.fileDescriptor
    var header = [Int](repeating: 0, count: 21)
    let n_read = header.withUnsafeMutableBytes { pread(fd, $0.baseAddress!, $0.count, off_t(index_magic.count)) }
    // another build may lay the index out differently
    guard n_read == header.count * 8, header[0] == build_stamp else { throw CocoaError(.fileReadCorruptFile) }
    let counts = Array(header[5..<13]), sizes = header[13...]
    let offsets = sizes.reduce(into: [page_bytes]) { $0.append($0[$0.count - 1] + page_aligned($1)) }
    guard try file.seekToEnd() >= offsets[8] else { throw CocoaError(.fileReadCorruptFile) }
    let store = try PathStore(file: fd, offsets: offsets, counts: counts, used: (header[3], header[4]))
    try file.seek(toOffset: UInt64(offsets[7]))
    let folders = String(decoding: try file.read(upToCount: counts[7]) ?? Data(), as: UTF8.self)
    return PathIndex(
      store, count: store.entries.count, n_live: header[1], max_length: header[2],
      collapsed: folders.split(separator: "\n").map(String.init))
  }

  var count: Int { entries.count }  // with removed entries, see n_live

  func in_collapsed(_ path: String) -> Bool { collapsed.contains { path.hasPrefix($0 + "/") } }

  // macOS drops file pages when memory runs short: asking for them when the panel opens has them
  // back before the first keystroke.
  func prefetch() {
    store.names.prefetch()
    store.dir_text.prefetch()
    store.dirs.prefetch()
    store.entries.prefetch()
  }

  // Puts the path at `entry` into scratch (orig and lower) and returns its length. The folder part
  // stays from the previous call when unchanged, as for neighbors in fd's order.
  @inline(__always) func load(_ entry: Entry, into scratch: Scratch) -> Int {
    let dir = entry.dir
    if dir != scratch.dir {
      scratch.dir = dir
      if dir == no_dir {
        scratch.base = 0
      } else {
        let folder = store.dirs.base[dir], length = Int(folder.length)
        let text = store.dir_text.base + Int(folder.start)
        memcpy(scratch.orig, text, length)
        if folder.folded {
          memcpy(scratch.lower, text + length, length)
        } else {
          lower_ascii(text, scratch.lower, length)
        }
        scratch.orig[length] = 47
        scratch.lower[length] = 47
        scratch.base = length + 1
      }
    }
    let name = store.names.base + Int(entry.name), base = scratch.base
    let length = name_length(name)
    memcpy(scratch.orig + base, name, length)
    if entry.flags & flag_folded != 0 {
      memcpy(scratch.lower + base, name + length + 1, length)
    } else {
      lower_ascii(name, scratch.lower + base, length)
    }
    return base + length
  }

  @inline(__always) private func name_length(_ name: UnsafePointer<UInt8>) -> Int {
    UnsafeRawPointer(name).distance(to: UnsafeRawPointer(memchr(name, 10, max_length + 1)!))
  }

  func base(_ idx: Int) -> Int {
    let dir = entries[idx].dir
    return dir == no_dir ? 0 : Int(store.dirs.base[dir].length) + 1
  }

  func path_bytes(_ idx: Int) -> [UInt8] {
    let entry = entries[idx]
    var bytes: [UInt8] = []
    if entry.dir != no_dir {
      let folder = store.dirs.base[entry.dir]
      bytes += UnsafeBufferPointer(start: store.dir_text.base + Int(folder.start), count: Int(folder.length))
      bytes.append(47)
    }
    let name = store.names.base + Int(entry.name)
    bytes += UnsafeBufferPointer(start: name, count: name_length(name))
    return bytes
  }

  func path(_ idx: Int) -> String { String(decoding: path_bytes(idx), as: UTF8.self) }

  func is_dir(_ idx: Int) -> Bool { entries[idx].is_dir }

  // Nil if only the disk can tell.
  @inline(__always) func known_stat(_ idx: Int, now: Double) -> FileStat? {
    let stat = store.stats.base[idx]
    return stat.modified != 0 && Int(now) - stat.modified > live_stat_age ? stat : nil
  }

  // Stats every path, in ~4 CPU-s for half a million (more threads take more), or takes over what is `known`
  // but for drives, which can change while unplugged. Only for an index not in use yet.
  func fill_stats(from known: PathIndex? = nil) {
    let n_parts = 2
    DispatchQueue.concurrentPerform(iterations: n_parts) { part in
      let scratch = Scratch(self)
      for idx in count * part / n_parts..<count * (part + 1) / n_parts {
        if let known, case let path = path(idx), !path.hasPrefix("/Volumes/"), let old = known.find(path) {
          store.stats.base[idx] = known.store.stats.base[old]
          if store.stats.base[idx].modified != 0 { continue }
        }
        store.stats.base[idx] = FileStat(scratch.c_path(load(entries[idx], into: scratch))) ?? FileStat()
      }
    }
  }

  func refresh_stat(_ path: String) {
    if let idx = find(path) { store.stats.base[idx] = FileStat(path) ?? FileStat() }
  }

  // The entry of a path without trailing "/".
  func find(_ path: String) -> Int? {
    var path = path
    return path.withUTF8 { path in
      let slash = path.lastIndex(of: 47)
      let name = UnsafeBufferPointer(rebasing: path[(slash.map { $0 + 1 } ?? 0)...])
      return store.by_path.first(path_hash(path)) { idx in
        guard idx < count, entries[idx].mask != 0, store.is_named(entries[idx], name) else { return false }
        let dir = entries[idx].dir
        guard let slash, dir != no_dir else { return slash == nil && dir == no_dir }
        return store.is_folder(dir, UnsafeBufferPointer(rebasing: path[..<slash]))
      }
    }
  }

  // This index without the `removed` paths (folders with everything inside) and with the `added`
  // lines (a trailing "/" marks folders). Itself if that changes nothing, nil if the storage is full.
  func patched(removing removed: [String], adding added: [String]) -> PathIndex? {
    var n_live = n_live, gone: [[UInt8]] = []
    for path in removed {
      guard let idx = find(path) else { continue }
      store.entries.base[idx].mask = 0
      n_live -= 1
      if entries[idx].is_dir { gone.append(Array(path.utf8)) }
    }
    gone = outermost(gone)
    if !gone.isEmpty {
      let gone_dirs = (0..<store.dirs.count).map { idx in
        let dir = store.dirs.base[idx], text = store.dir_text.base + Int(dir.start)
        return gone.contains { is_within(text, Int(dir.length), $0) }
      }
      for (idx, entry) in entries.enumerated() where entry.mask != 0 && entry.dir != no_dir && gone_dirs[entry.dir] {
        store.entries.base[idx].mask = 0
        n_live -= 1
      }
    }
    var builder = IndexBuilder(extending: self, n_live: n_live)
    for line in added {
      if !Array(line.utf8).withUnsafeBufferPointer({ builder.add($0, 0, $0.count) }) { return nil }
    }
    return n_live == self.n_live && builder.count == count ? self : builder.index(collapsed: collapsed)
  }
}

let index_magic = Array("SeekIdx\n".utf8)

// Changes with every build, so an index written by another one is never misread.
let build_stamp: Int = {
  var info = stat()
  guard let path = Bundle.main.executablePath, stat(path, &info) == 0 else { fatalError("Seek: no executable") }
  return info.st_mtimespec.tv_sec * 1_000_000_000 + info.st_mtimespec.tv_nsec
}()

// Nil if nothing is there. Links are not followed.
@inline(__always) func file_info(_ path: UnsafePointer<CChar>) -> stat? {
  var info = stat()
  return lstat(path, &info) == 0 ? info : nil
}

extension PathIndex {
  // As the CLI prints it: folders end in "/".
  func line(_ idx: Int) -> String { path(idx) + (is_dir(idx) ? "/" : "") }
}

enum DiskItem { case file, folder }

// What is at exactly `path`. lstat alone would also find Notes.txt as notes.txt, so a rename that
// only changes case would leave the old spelling indexed.
func on_disk(_ path: String) -> DiskItem? {
  var wanted = attrlist()
  wanted.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
  wanted.commonattr = attrgroup_t(ATTR_CMN_NAME) | attrgroup_t(ATTR_CMN_OBJTYPE)
  // the total length, the name's offset (from its own position) and length, the type, the name
  var buffer = [UInt32](repeating: 0, count: 260)
  if getattrlist(path, &wanted, &buffer, buffer.count * 4, UInt32(FSOPT_NOFOLLOW)) != 0 { return nil }
  let name = buffer.withUnsafeBytes { raw in
    String(cString: raw.baseAddress!.advanced(by: 4 + Int(buffer[1])).assumingMemoryBound(to: CChar.self))
  }
  // Swift compares canonically, so a name stored as NFD equals its NFC spelling
  guard name == path.split(separator: "/").last ?? "/" else { return nil }
  return buffer[3] == VDIR.rawValue ? .folder : .file
}
