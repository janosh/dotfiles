import AppKit

// `seek find` asks the running app, as only its index is current: the one on disk lacks what changed since the
// last scan. It ranks as the panel does. File contents and folders the index leaves out are searched by the
// command itself, with the caller's file access instead of Seek's.
struct FindRequest: Codable { let query: String, limit: Int }
enum FindReply: Codable { case paths([String]), scan(folder: String, excludes: [String]), loading }

struct FoundPath: Encodable {
  let path: String, is_dir: Bool
  let modified: String?, size: Int?  // absent if the caller may not read them
  let line: String?  // the first one that a content search matched
}

let find_usage = "seek find [--json] [--limit <n>] <query>"
let find_port_name = "dev.janosh.seek.find\(NSHomeDirectory())" as CFString  // tests have a home of their own

// Folders end in "/".
func find_paths(_ query: String, in index: PathIndex, limit: Int, boosts: Boosts?) -> [String] {
  var narrowing = NarrowingSearch()
  let found = narrowing.run(index, query: query, limit: limit, boosts: boosts, generation: Generation(), gen: 0)!
  return pin_pasted_path(query, index, found.hits, limit: limit).map { index.line(Int($0.idx)) }
}

func ask_seek(_ query: String, limit: Int) throws -> [String] {
  guard let port = CFMessagePortCreateRemote(nil, find_port_name) else {
    throw SeekError(description: "the app is not running. Open /Applications/Seek.app")
  }
  let request = try JSONEncoder().encode(FindRequest(query: query, limit: limit))
  var data: Unmanaged<CFData>?
  let sent = CFMessagePortSendRequest(port, 0, request as CFData, 5, 30, CFRunLoopMode.defaultMode.rawValue, &data)
  guard sent == kCFMessagePortSuccess, let data = data?.takeRetainedValue() as Data? else {
    throw SeekError(description: "the app did not answer (\(sent))")
  }
  switch try JSONDecoder().decode(FindReply.self, from: data) {
  case .paths(let paths): return paths
  case .loading: throw SeekError(description: "the app is still indexing, try again in a few seconds")
  case .scan(let folder, let excludes):
    let (index, outcome) = collect_folder_scan(try launch_folder_scan(folder, exclude_lines: excludes)) { _ in }
    for note in outcome.notes { FileHandle.standardError.write(Data("Seek: \(note)\n".utf8)) }
    return find_paths(query, in: index, limit: limit, boosts: nil)
  }
}

func run_find_cli(_ args: [String]) -> Never {
  var words: [String] = [], limit = 20, json = false, rest = args[...]
  while let word = rest.popFirst() {
    if word == "--json" {
      json = true
    } else if word == "--limit", let count = rest.popFirst().flatMap({ Int($0) }), count > 0 {
      limit = count
    } else if word.hasPrefix("--") {
      fail("usage: \(find_usage)", status: 2)
    } else {
      words.append(word)
    }
  }
  let query = words.joined(separator: " "), content = content_words(query)
  if content?.isEmpty ?? query.allSatisfy(\.isWhitespace) { fail("usage: \(find_usage)", status: 2) }
  let lines = or_fail("cannot search") {
    guard let content else { return try ask_seek(query, limit: limit) }
    let index = try collect_content_paths(try launch_content_search(content), limit: limit)
    return (0..<index.count).map(index.line)
  }
  if !json {
    lines.forEach { print($0) }
    exit(0)
  }
  let found = lines.map { line in
    let path = trim_slash(line), is_dir = line.hasSuffix("/"), stat = FileStat(path)
    return FoundPath(
      path: path, is_dir: is_dir,
      modified: stat.map { Date(timeIntervalSince1970: Double($0.modified)).formatted(.iso8601) },
      size: is_dir ? nil : stat?.size, line: content.flatMap { content_snippet(path, words: $0) })
  }
  let encoder = JSONEncoder()
  encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
  print(String(decoding: or_fail("cannot encode the results") { try encoder.encode(found) }, as: UTF8.self))
  exit(0)
}

extension Controller {
  // Answers on search_queue, so that a search never blocks the panel's main thread.
  func serve_find() {
    var context = CFMessagePortContext()
    context.info = Unmanaged.passUnretained(self).toOpaque()
    find_port = CFMessagePortCreateLocal(
      nil, find_port_name,
      { _, _, data, info in
        let controller = Unmanaged<Controller>.fromOpaque(info!).takeUnretainedValue()
        guard let data, let request = try? JSONDecoder().decode(FindRequest.self, from: data as Data),
          let reply = try? JSONEncoder().encode(controller.find(request))
        else { return nil }
        return Unmanaged.passRetained(reply as CFData)
      }, &context, nil)
    // nil if another Seek runs, which then answers
    if let find_port { CFMessagePortSetDispatchQueue(find_port, search_queue) }
  }

  private func find(_ request: FindRequest) -> FindReply {
    let (index, usage, stamp, excludes, drives) = DispatchQueue.main.sync {
      (self.index, self.usage, usage_stamp, config.index_excludes, indexer.drives)
    }
    guard let index else { return .loading }
    if let folder = deepest_in_folder(request.query),
      needs_scan(folder, WatchFilter(excludes, drives: drives, index: index))
    {
      return .scan(folder: folder, excludes: excludes)
    }
    update_boosts(index, usage: usage, stamp: stamp)
    return .paths(find_paths(request.query, in: index, limit: request.limit, boosts: boosts))
  }
}
