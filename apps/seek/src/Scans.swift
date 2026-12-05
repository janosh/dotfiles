import Foundation
import Quartz

// === Content search ===

// "?example 2026" searches file contents through Spotlight for words starting with each of these. Words
// split at anything but letters and digits, as Spotlight tokenizes text: punctuation inside a word
// makes its query take 30+ s. Nil for path queries.
func content_words(_ query: String) -> [Substring]? {
  let trimmed = query.drop(while: \.isWhitespace)
  guard trimmed.first == "?" else { return nil }
  return trimmed.dropFirst().split { !($0.isLetter || $0.isNumber) }
}

func content_expression(_ words: [Substring]) -> String {
  words.map { "kMDItemTextContent == \"\($0)*\"cdw" }.joined(separator: " && ")
}

// Terminating the returned process (a newer query did) ends collect_content_paths early.
func launch_content_search(_ words: [Substring]) throws -> Process {
  let process = Process()
  process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
  process.arguments = ["mdfind", "-0", content_expression(words)]
  process.standardOutput = Pipe()
  process.standardError = Pipe()
  try process.run()
  return process
}

struct SeekError: Error, CustomStringConvertible { let description: String }

// mdfind prints matches in no useful order, so this reads up to 10x `limit` of them and keeps the
// newest, hidden and Library paths last.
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
    throw SeekError(description: "mdfind failed (\(process.terminationStatus)): \(message)")
  }
  let ranked = found.sorted { lhs, rhs in
    if lhs.sunk != rhs.sunk { return !lhs.sunk }
    if lhs.mtime != rhs.mtime { return lhs.mtime > rhs.mtime }
    return lhs.path < rhs.path
  }
  return PathIndex(bytes: Array(ranked.prefix(limit).map { $0.path + "\n" }.joined().utf8))
}

// The first line holding a query word, cut to about `width` characters around it.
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

// === Folder scans ===

// An in: folder that index.sh skips (/opt/homebrew, node_modules, .app bundles) or that the index holds
// under another path (a symlink's) is scanned on demand. fd keeps the root as typed, so the query's in:
// prefix matches the scanned paths.
let max_scan_bytes = 200_000_000  // of paths, ~2 million: a scan stops there, keeping what it read

// It ships inside Seek.app; a bare binary (the tests') finds it beside itself.
func index_script(_ args: [String], exclude_lines: [String]) throws -> Process {
  guard let script = Bundle.main.path(forResource: "index", ofType: "sh") else {
    throw SeekError(description: "index.sh missing, reinstall Seek")
  }
  let process = Process()
  process.executableURL = URL(fileURLWithPath: "/bin/zsh")
  process.arguments = [script] + args + exclude_patterns(exclude_lines)
  return process
}

// Every in: must hold, so the deepest bounds the results tightest.
func deepest_in_folder(_ query: String) -> String? {
  query_tokens(query).compactMap(in_folder).max { $0.count < $1.count }
}

// Ignores case and Unicode form, as in: does.
func folder_contains(_ folder: String, _ path: String) -> Bool {
  let folder = Array(folder.flatMap(fold_cluster)), path = Array(path.flatMap(fold_cluster))
  return path == folder || path.starts(with: folder + [47])
}

func needs_scan(_ folder: String, _ filter: WatchFilter) -> Bool {
  guard let resolved = realpath(folder, nil) else { return false }
  defer { free(resolved) }
  var info = stat()
  guard stat(resolved, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return false }
  let real = String(cString: resolved)  // also the on-disk case, which in: ignores
  return real.flatMap(fold_cluster) != folder.flatMap(fold_cluster) || !filter.indexes_contents(real)
}

struct ScanOutcome {
  let truncated: Bool  // stopped at max_scan_bytes
  let unreadable: Int  // folders fd could not list: no permission, or Seek lacks Full Disk Access
  let error: String?

  var notes: [String] {
    let folders = unreadable == 1 ? "1 folder" : "\(unreadable) folders"
    return (truncated ? ["stopped at \(max_scan_bytes / 1_000_000) MB of paths, narrow in:"] : [])
      + (unreadable > 0 ? ["\(folders) unreadable (Full Disk Access?)"] : []) + (error.map { [$0] } ?? [])
  }
}

final class FolderScan {
  let root: String
  var process: Process?
  var paths = PathIndex(bytes: [])
  var outcome: ScanOutcome?
  init(root: String) { self.root = root }

  // Whether this scan serves an in: folder: one inside its root, partly typed ones included, unless
  // the scan failed, or the folder needs a scan of its own while this one still runs or stopped
  // short, as rescanning there is faster or complete.
  func serves(_ folder: String, wanted: Bool) -> Bool {
    guard folder_contains(root, folder), outcome?.error == nil else { return false }
    return !wanted || outcome?.truncated == false || folder_contains(folder, root)
  }
}

func launch_folder_scan(_ root: String, exclude_lines: [String]) throws -> Process {
  let process = try index_script(["--folder", root], exclude_lines: exclude_lines)
  process.standardOutput = Pipe()
  process.standardError = Pipe()
  try process.run()
  return process
}

final class Drained: @unchecked Sendable { var data = Data() }

// Hands `partial` the index so far each time it doubled.
func collect_folder_scan(_ process: Process, partial: (PathIndex) -> Void) -> (PathIndex, ScanOutcome) {
  let stdout = (process.standardOutput as! Pipe).fileHandleForReading
  let stderr = (process.standardError as! Pipe).fileHandleForReading
  let errors = Drained(), drained = DispatchGroup()
  // fd reports each unreadable folder there: drain it alongside, or a full pipe stalls fd
  DispatchQueue.global(qos: .utility).async(group: drained) { errors.data = stderr.readDataToEndOfFile() }
  var builder = IndexBuilder(max_bytes: max_scan_bytes)
  var buffer = [UInt8](repeating: 0, count: 1 << 18), held = 0  // bytes of a line still incomplete
  var n_bytes = 0, next_partial = 1000, truncated = false
  while !truncated {
    // not availableData, whose chunks stay allocated until this thread's work ends
    let n_read = buffer.withUnsafeMutableBytes { read(stdout.fileDescriptor, $0.baseAddress! + held, $0.count - held) }
    if n_read <= 0 { break }
    n_bytes += n_read
    truncated = n_bytes > max_scan_bytes
    let filled = held + n_read, whole = (buffer[..<filled].lastIndex(of: 10) ?? -1) + 1
    buffer.withUnsafeMutableBytes { raw in
      each_line(UnsafeBufferPointer(rebasing: raw.bindMemory(to: UInt8.self)[..<whole])) { start, end in
        if !builder.add(UnsafeBufferPointer(raw.bindMemory(to: UInt8.self)), start, end) { truncated = true }
      }
      memmove(raw.baseAddress!, raw.baseAddress! + whole, filled - whole)
    }
    held = filled - whole
    if builder.count >= next_partial {
      partial(builder.index())
      next_partial = builder.count * 2
    }
  }
  if truncated { process.terminate() }
  drained.wait()
  process.waitUntilExit()
  let lines = String(decoding: errors.data, as: UTF8.self).split(separator: "\n")
  let denied = { (line: Substring) in line.contains("(os error 1)") || line.contains("(os error 13)") }
  let failed = !truncated && (process.terminationReason != .exit || process.terminationStatus != 0)
  let message = lines.filter { !denied($0) }.joined(separator: " ")
  return (
    builder.index(),
    ScanOutcome(
      truncated: truncated, unreadable: lines.filter(denied).count,
      error: failed ? "scan failed (\(process.terminationStatus)): \(message)" : nil)
  )
}
