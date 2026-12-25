import Foundation

func fail(_ message: String, status: Int32 = 1) -> Never {
  FileHandle.standardError.write(Data("Seek: \(message)\n".utf8))
  exit(status)
}

func or_fail<T>(_ failure: String, status: Int32 = 1, _ work: () throws -> T) -> T {
  do { return try work() } catch { fail("\(failure): \(error)", status: status) }
}

func flag_value(_ args: [String], _ flag: String) -> String? {
  guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else { return nil }
  return args[idx + 1]
}
func flag_values(_ args: [String], _ flag: String) -> [String] {
  zip(args, args.dropFirst()).filter { $0.0 == flag }.map(\.1)
}

// --build-index <paths.txt> <index>: index.sh ends with this, in a process of its own so that the
// memory it takes goes with it. A usage store that can't be read (the panel says so) opens nothing.
func run_build_cli(_ args: [String]) -> Never {
  guard let flag = args.firstIndex(of: "--build-index"), args.count > flag + 2 else {
    fail("--build-index needs a path list and an output file", status: 2)
  }
  let usage = (try? load_usage(flag_value(args, "--usage") ?? default_usage_path)) ?? [:]
  or_fail("cannot build \(args[flag + 2])") {
    let index = try PathIndex.open(args[flag + 1], opened: Array(usage.keys))
    // else the app fills in those it knows
    if ProcessInfo.processInfo.environment["SEEK_KNOWS_DATES"] == nil { index.fill_stats() }
    try index.save(to: args[flag + 2])
  }
  exit(0)
}

func run_cli(_ args: [String]) -> Never {
  let value = { flag_value(args, $0) }
  guard let query = value("--query") else {
    fail(
      "usage: --query <text> [--index <file>] [--limit <n>] [--queries] [--highlight] [--snippets] [--usage <file>]"
        + " [--exclude <pattern>]... [--drive <path>]...",
      status: 2)
  }
  let index_path = value("--index") ?? default_index_path
  guard let limit = Int(value("--limit") ?? "20"), limit > 0 else {
    fail("--limit must be a positive integer", status: 2)
  }
  if let words = content_words(query) {
    if words.isEmpty { exit(0) }  // a bare "?" lists nothing yet, as in the panel
    let found = or_fail("content search failed") {
      try collect_content_paths(try launch_content_search(words), limit: limit)
    }
    for idx in 0..<found.count {
      let snippet = args.contains("--snippets") ? "\t" + (content_snippet(found.path(idx), words: words) ?? "") : ""
      print(found.path(idx) + (found.is_dir(idx) ? "/" : "") + snippet)
    }
    exit(0)
  }
  var usage: [String: Usage] = [:]  // the CLI only reads a usage store when given one
  if let usage_path = value("--usage") {
    usage = or_fail("cannot read usage \(usage_path)") {
      guard FileManager.default.fileExists(atPath: usage_path) else { throw CocoaError(.fileNoSuchFile) }
      return try load_usage(usage_path)
    }
  }
  var index = or_fail("cannot read index \(index_path)") {
    try PathIndex.open(index_path, opened: Array(usage.keys))
  }
  // the Settings excludes and drives come from flags, not the app
  let excludes = flag_values(args, "--exclude"), drives = Set(flag_values(args, "--drive"))
  // as the watcher would report them
  let changes = LiveChanges(
    paths: Set(flag_values(args, "--changed")), rescans: Set(flag_values(args, "--rescan")),
    touched: Set(flag_values(args, "--touched")))
  if !changes.is_empty {
    let filter = WatchFilter(excludes, drives: drives, index: index, opened: Set(usage.keys))
    guard let patched = live_patch(index, changes, filter) else { fail("the changes need a reindex", status: 3) }
    index = patched
  }
  let boosts = make_boosts(index, usage: usage, now: Date().timeIntervalSince1970)
  let generation = Generation()
  // --queries runs newline-separated queries in turn through the UI's narrowing (or, with --fresh,
  // each from scratch) and prints each one's results after a "# <query>" line.
  let list_each = args.contains("--queries"), fresh = args.contains("--fresh"), highlight = args.contains("--highlight")
  let filter = WatchFilter(excludes, drives: drives, index: index)
  var narrowing = NarrowingSearch()
  var scan: FolderScan?  // kept across --queries lines as the panel keeps it, noted on stderr
  for text in list_each ? query.components(separatedBy: "\n") : [query] {
    if fresh { narrowing = NarrowingSearch() }
    let folder = deepest_in_folder(text)
    let wanted = folder.map { needs_scan($0, filter) } ?? false
    if !(folder.flatMap { scan?.serves($0, wanted: wanted) } ?? false) {
      scan = nil
      if wanted, let folder {
        let started = FolderScan(root: folder)
        FileHandle.standardError.write(Data("scanning \(folder)\n".utf8))
        let process = or_fail("cannot scan \(folder)") { try launch_folder_scan(folder, exclude_lines: excludes) }
        (started.paths, started.outcome) = collect_folder_scan(process) { _ in }
        for note in started.outcome?.notes ?? [] { FileHandle.standardError.write(Data("\(note)\n".utf8)) }
        scan = started
      }
    }
    let searched = scan?.paths ?? index
    let result = narrowing.run(searched, query: text, limit: limit, boosts: boosts, generation: generation, gen: 0)!
    let hits = pin_pasted_path(text, searched, result.hits, limit: limit)
    if list_each { print("# \(text)") }
    for hit in hits {
      let idx = Int(hit.idx)
      let shown = highlight ? bracket_matches(searched, idx, query: parse_query(text).text) : searched.path(idx)
      print(shown + (searched.is_dir(idx) ? "/" : ""))
    }
  }
  exit(0)
}

func bracket_matches(_ index: PathIndex, _ idx: Int, query: String) -> String {
  let path = index.path_bytes(idx)
  let marked = highlighted(
    path, 0, path.count, offsets: match_offsets(index, idx: idx, query: query), normal: [:],
    highlight: [.underlineStyle: 1])
  var out = ""
  marked.enumerateAttribute(.underlineStyle, in: NSRange(location: 0, length: marked.length)) { value, range, _ in
    let text = (marked.string as NSString).substring(with: range)
    out += value == nil ? text : "[\(text)]"
  }
  return out
}

func run_calc_cli(_ text: String) -> Never {
  guard let calculation = calculate(text) else { exit(1) }
  print(calculation.display)
  exit(0)
}

func run_contact_cli(_ args: [String]) -> Never {
  guard let query = flag_value(args, "--contact"), let path = flag_value(args, "--contacts") else { exit(2) }
  let contacts = or_fail("cannot read contacts") {
    try JSONDecoder().decode([Contact].self, from: Data(contentsOf: URL(fileURLWithPath: path)))
  }
  guard let contact = match_contact(query, fold_contacts(contacts)) else { exit(1) }
  print(([contact.name] + contact.detail).joined(separator: "\t"))
  exit(0)
}

// --setting <query> [--settings-dir <dir>]
func run_setting_cli(_ args: [String]) -> Never {
  guard let query = flag_value(args, "--setting") else { exit(2) }
  let topics = load_settings_topics(dir: flag_value(args, "--settings-dir") ?? settings_extensions_dir)
  guard let (topic, exact) = match_setting(query, topics) else { exit(1) }
  print([topic.title, topic.pane ?? "", topic.url.absoluteString, String(exact)].joined(separator: "\t"))
  exit(0)
}

// Simulates events (created ones unless --event names another kind). --roots prints what a batch asks for,
// --contents the folders whose contents index.sh indexes.
func run_watch_cli(_ args: [String]) -> Never {
  let events = [
    "created": kFSEventStreamEventFlagItemCreated, "renamed": kFSEventStreamEventFlagItemRenamed,
    "modified": kFSEventStreamEventFlagItemModified, "subtree": kFSEventStreamEventFlagMustScanSubDirs,
    "dropped": kFSEventStreamEventFlagKernelDropped,
  ]
  guard let event = events[flag_value(args, "--event") ?? "created"] else { fail("unknown --event", status: 2) }
  let index = flag_value(args, "--index").map { path in
    or_fail("cannot read index \(path)", status: 2) { try PathIndex.open(path, opened: []) }
  }
  let with_value = ["--exclude", "--drive", "--index", "--event"]
  let paths = zip(args, args.dropFirst()).filter { !$1.hasPrefix("--") && !with_value.contains($0) }.map(\.1)
  let filter = WatchFilter(
    flag_values(args, "--exclude"), drives: Set(flag_values(args, "--drive")), index: index,
    scanning: args.contains("--scanning"))
  if args.contains("--roots") {
    let changes = filter.changes(paths as NSArray) { _ in FSEventStreamEventFlags(event) }
    for root in changes.roots.sorted() { print("reindex", root) }
    for path in changes.rescans.sorted() { print("rescan", path) }
    for path in changes.paths.sorted() { print("patch", path) }
    for path in changes.touched.sorted() { print("touch", path) }
  } else if args.contains("--contents") {
    for path in paths where filter.indexes_contents(path) { print(path) }
  } else {
    for path in paths where filter.changed(path) { print(path) }
  }
  exit(0)
}
