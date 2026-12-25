import AppKit

extension Controller {
  // === Content search UI ===

  // mdfind runs off the main thread. A newer query terminates it (run_search) and bumps the
  // generation, so stale results are dropped.
  func run_content_search(_ query: String, words: [Substring], gen: Int) {
    if words.isEmpty { return show_content_results(.success(PathIndex(bytes: [])), query: query) }
    let process: Process
    do { process = try launch_content_search(words) } catch {
      let error = SeekError(description: "cannot run mdfind: \(error.localizedDescription)")
      return show_content_results(.failure(error), query: query)
    }
    content_process = process
    DispatchQueue.global(qos: .userInitiated).async {
      let outcome = Result { try collect_content_paths(process, limit: max_results) }
      DispatchQueue.main.async {
        guard self.generation.current() == gen else { return }
        self.content_process = nil
        self.show_content_results(outcome, query: query)
      }
    }
  }

  // Content hits are rows 0..<n of their own small PathIndex, so selected_path and the cells work
  // unchanged.
  func show_content_results(_ outcome: Result<PathIndex, Error>, query: String) {
    if case .failure(let error) = outcome { notice = "\(error)" }
    let found = (try? outcome.get()) ?? PathIndex(bytes: [])
    let hits = (0..<found.count).map { Hit(idx: Int32($0), score: 0, length: 0) }
    show_results(hits, in: found, query: query, match_count: found.count)
  }

  func stop_content_search() {
    content_process?.terminate()
    content_process = nil
  }

  // === Folder scan UI ===

  // Keeps, starts or drops the scan for the query's deepest in: folder (see FolderScan.serves).
  func folder_scan_for(_ query: String) -> FolderScan? {
    let folder = content_words(query) == nil ? deepest_in_folder(query) : nil
    let filter = WatchFilter(config.index_excludes, drives: indexer.drives, index: index)
    let wanted = folder.map { needs_scan($0, filter) } ?? false
    if let scan = folder_scan, let folder, scan.serves(folder, wanted: wanted) { return scan }
    stop_folder_scan()
    guard wanted, let folder else { return nil }
    let scan = FolderScan(root: folder)
    folder_scan = scan
    // typing on into a subfolder drops this scan, so start it only after a pause
    after(0.15) { [self] in
      guard folder_scan === scan else { return }
      do {
        let process = try launch_folder_scan(folder, exclude_lines: config.index_excludes)
        scan.process = process
        DispatchQueue.global(qos: .userInitiated).async {
          let (paths, outcome) = collect_folder_scan(process) { partial in
            DispatchQueue.main.async { self.scan_progressed(scan, paths: partial, outcome: nil) }
          }
          DispatchQueue.main.async { self.scan_progressed(scan, paths: paths, outcome: outcome) }
        }
      } catch {
        let outcome = ScanOutcome(truncated: false, unreadable: 0, error: "cannot scan: \(error)")
        scan_progressed(scan, paths: scan.paths, outcome: outcome)
      }
    }
    return scan
  }

  func stop_folder_scan() {
    folder_scan?.process?.terminate()
    folder_scan = nil
  }

  // A hidden panel picks up the new paths on show(), whose results then come from an older index.
  func scan_progressed(_ scan: FolderScan, paths: PathIndex, outcome: ScanOutcome?) {
    guard folder_scan === scan else { return }
    scan.paths = paths
    scan.outcome = outcome
    if panel.isVisible { run_search() }
  }
}
