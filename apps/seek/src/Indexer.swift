import AppKit

// Created, removed and renamed paths patch the index (live_patch, well under 1 ms). FSEvents batches
// them for live_latency, and the first relevant one arms a timer for live_settle so bursts (unzip,
// git checkout) cost one patch. Only dropped events, Settings changes, (un)mounted drives and
// patches over live_patch_max paths need a reindex (index.sh, ~2.5 CPU-s, and ~4 for the dates and sizes if
// changes may have been missed). Those start at least live_min_interval apart, so that steady churn stays cheap.
let live_latency: CFTimeInterval = 1
let live_settle: TimeInterval = 1
let live_min_interval: TimeInterval = 30
let live_patch_max = 5000  // changed paths, or paths found in changed folders

let live_change_flags = FSEventStreamEventFlags(
  kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemRenamed
    | kFSEventStreamEventFlagItemCloned)
let live_touch_flags = FSEventStreamEventFlags(
  kFSEventStreamEventFlagItemModified | kFSEventStreamEventFlagItemInodeMetaMod)
let live_dropped_flags = FSEventStreamEventFlags(
  kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped)
let live_subtree_flag = FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs)
let live_renamed_flag = FSEventStreamEventFlags(kFSEventStreamEventFlagItemRenamed)

struct WatchFilter {
  let drives: Set<String>
  let folders: [String], globs: [String]  // excluded
  let index: PathIndex?  // its collapsed folders' contents count as skipped
  let opened: Set<String>  // opened paths, which even collapsed folders show
  // While index.sh scans, the index can't tell whether a path's change will be in the next one, so
  // every change counts.
  let scanning: Bool

  init(_ lines: [String], drives: Set<String>, index: PathIndex?, opened: Set<String> = [], scanning: Bool = false) {
    (self.drives, self.index, self.opened, self.scanning) = (drives, index, opened, scanning)
    let patterns = exclude_patterns(lines)
    folders = patterns.filter { $0.hasPrefix("/") }
    globs = patterns.filter { !$0.hasPrefix("/") }.map { $0.hasPrefix("**/") ? String($0.dropFirst(3)) : $0 }
  }

  func changes(_ paths: NSArray, flags: (Int) -> FSEventStreamEventFlags) -> LiveChanges {
    var changes = LiveChanges()
    for idx in 0..<paths.count {
      let event = flags(idx)
      if event & live_dropped_flags != 0 { return LiveChanges(roots: drives.union(["/"])) }
      guard event & (live_change_flags | live_touch_flags | live_subtree_flag) != 0, let path = paths[idx] as? String
      else { continue }
      if event & live_subtree_flag != 0 {
        // events inside were merged into this one, so what it holds is unknown
        if path == "/" || path == "/Volumes" { return LiveChanges(roots: drives.union(["/"])) }
        if path == scan_root(path) { changes.roots.insert(path) } else if covers(path) { changes.rescans.insert(path) }
      } else {
        if event & live_change_flags != 0 {
          if changed(path) { changes.paths.insert(path) }
          let folder = (path as NSString).deletingLastPathComponent  // even a temporary file changes its date
          if touched(folder) { changes.touched.insert(folder) }
        }
        if touched(path) { changes.touched.insert(path) }
      }
      // a folder that replaced another brings other contents without events for them
      if event & live_renamed_flag != 0 && covers(path) && on_disk(path) == .folder { changes.rescans.insert(path) }
    }
    return changes
  }

  func scan_root(_ path: String) -> String? {
    if path == "/Volumes" { return nil }
    if !path.hasPrefix("/Volumes/") { return "/" }
    return drives.first { path == $0 || path.hasPrefix($0 + "/") }
  }

  // Whether index.sh indexes `path`. Globs match from any folder below the root on, so a drive named
  // "target" or "Library" is still indexed.
  func covers(_ path: String) -> Bool {
    guard let root = scan_root(path), !path.utf8.contains(10),
      !folders.contains(where: { path == $0 || path.hasPrefix($0 + "/") }),
      opened.contains(path) || !(index?.in_collapsed(path) ?? false)
    else { return false }
    return path.dropFirst(root == "/" ? 0 : root.count).withCString { start in
      var rest = start
      while let slash = strchr(rest, 47) {
        rest = UnsafePointer(slash) + 1
        if globs.contains(where: { fnmatch($0, rest, FNM_PATHNAME | FNM_LEADING_DIR) == 0 }) { return false }
      }
      return true
    }
  }

  // Judged by a child the folder would hold, so false for .app bundles. (A Settings glob matching
  // "Contents" would make every folder count as skipped.)
  func indexes_contents(_ folder: String) -> Bool {
    folder == "/Volumes" || covers(folder + (folder.hasSuffix("/") ? "" : "/") + "Contents")
  }

  // Weeds out temporary files and repeated ItemCreated events. NSWorkspace handles mount points.
  func changed(_ path: String) -> Bool {
    let indexed = index?.find(path) != nil  // also opened paths in collapsed folders
    guard let root = scan_root(path), path != root, indexed || covers(path) else { return false }
    return index == nil || scanning || (on_disk(path) != nil) != indexed
  }

  func touched(_ path: String) -> Bool { index?.find(path) != nil || scanning && covers(path) }
}

// Paths to patch, folders to patch with all they hold, roots to reindex, and indexed paths whose date
// or size may be new.
struct LiveChanges {
  var paths = Set<String>(), rescans = Set<String>(), roots = Set<String>(), touched = Set<String>()
  var is_empty: Bool { paths.isEmpty && rescans.isEmpty && roots.isEmpty && touched.isEmpty }

  mutating func merge(_ other: LiveChanges) {
    paths.formUnion(other.paths)
    rescans.formUnion(other.rescans)
    roots.formUnion(other.roots)
    touched.formUnion(other.touched)
  }
}

// `base` itself if nothing changed, nil if a reindex is due: over live_patch_max paths, or no room left
// to append.
func live_patch(_ base: PathIndex, _ changes: LiveChanges, _ filter: WatchFilter) -> PathIndex? {
  var removed: [String] = [], added: [String] = []
  for path in changes.paths.union(changes.rescans) {
    guard let item = on_disk(path) else {
      removed.append(path)
      continue
    }
    if !filter.covers(path) { continue }
    if item == .file {
      added.append(path)
      continue
    }
    if base.find(path) != nil && !changes.rescans.contains(path) { continue }  // what's inside has its own events
    removed.append(path)
    added.append(path + "/")
    guard filter.indexes_contents(path), let walker = FileManager.default.enumerator(atPath: path) else { continue }
    while let relative = walker.nextObject() as? String {
      let child = path + "/" + relative
      if !filter.covers(child) {
        walker.skipDescendants()
      } else {
        added.append(walker.fileAttributes?[.type] as? FileAttributeType == .typeDirectory ? child + "/" : child)
      }
      if added.count > live_patch_max { return nil }
    }
  }
  let patched = base.patched(removing: removed, adding: added)
  for line in changes.touched.union(added) {
    patched?.refresh_stat(trim_slash(line))
  }
  return patched
}

// `delay` counts the seconds the Mac sleeps.
@discardableResult
func after(_ delay: TimeInterval, _ action: @escaping () -> Void) -> DispatchWorkItem {
  let work = DispatchWorkItem(block: action)
  DispatchQueue.main.asyncAfter(wallDeadline: .now() + delay, execute: work)
  return work
}

// Main thread only, but for what the queues do.
final class Indexer {
  unowned let controller: Controller
  var index: PathIndex?
  var failure: String?
  var drives = Set<String>()
  var scan: (process: Process, roots: Set<String>)?
  var dirty = Set<String>()  // roots the next scan can't reuse
  var full = true  // the next scan reuses nothing, not even dates, as changes may have been missed
  var rescan = false  // once the running scan ends
  var timer: DispatchWorkItem?
  var last_reindex = Date()
  // Everything is scanned again this long after the last full scan (or on wake if the Mac slept
  // through it), for what live patches can't see: a folder that was unreadable during a scan.
  var full_scan_interval: TimeInterval = 6 * 3600
  var full_scan_timer: DispatchWorkItem?
  var last_full_scan: Date?
  var pending = LiveChanges()  // to patch the index with
  var applied = LiveChanges()  // patched since the last scan of their roots, whose parts lack them
  var patch_timer: DispatchWorkItem?
  var patching = false
  let patch_queue = DispatchQueue(label: "seek.patch", qos: .userInitiated)
  // Events are filtered off main: a build can deliver thousands of (mostly excluded) ones per batch.
  let watch_queue = DispatchQueue(label: "seek.live", qos: .utility)
  var filter = WatchFilter([], drives: [], index: nil)  // only touched on watch_queue

  init(controller: Controller) { self.controller = controller }

  func start() {
    // The last session's index serves until the reindex below replaces it, if this build wrote it.
    if let last = try? PathIndex.open(default_index_path + ".bin", opened: []) { use(last) }
    // Observe before enumerating, so a drive that mounts during launch isn't missed.
    let volume_events = [
      NSWorkspace.didMountNotification, NSWorkspace.willUnmountNotification, NSWorkspace.didUnmountNotification,
      NSWorkspace.didRenameVolumeNotification,
    ]
    for name in volume_events {
      NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) {
        [unowned self] note in
        let path = (note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL)?.path
        if name == NSWorkspace.willUnmountNotification {
          if let path, let scan, scan.roots.contains(path), scan.process.isRunning { scan.process.terminate() }
          return
        }
        let mounted = mounted_drives()
        var added = mounted.subtracting(drives)
        // A replacement drive can already be at the old mount point when notifications arrive.
        if let path, mounted.contains(path) { added.insert(path) }
        if mounted == drives && added.isEmpty { return }
        drives = mounted
        update_filter()
        reindex(added)
      }
    }
    drives = mounted_drives()
    update_filter()
    watch()
    reindex()
  }

  func watch() {
    var context = FSEventStreamContext(
      version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
    let callback: FSEventStreamCallback = { _, info, _, paths, flags, _ in
      let indexer = Unmanaged<Indexer>.fromOpaque(info!).takeUnretainedValue()
      let changes = indexer.filter.changes(unsafeBitCast(paths, to: NSArray.self)) { flags[$0] }
      if !changes.is_empty { DispatchQueue.main.async { indexer.follow(changes) } }
    }
    let stream = FSEventStreamCreate(
      nil, callback, &context, ["/"] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), live_latency,
      FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents))
    guard let stream else { fatalError("Seek: FSEventStreamCreate failed") }
    FSEventStreamSetDispatchQueue(stream, watch_queue)
    if !FSEventStreamStart(stream) { fatalError("Seek: FSEventStreamStart failed") }
  }

  func update_filter() {
    let filter = WatchFilter(controller.config.index_excludes, drives: drives, index: index, scanning: scan != nil)
    watch_queue.async { self.filter = filter }
  }

  func follow(_ changes: LiveChanges) {
    if changes.roots.contains("/") { full = true }
    if !changes.roots.isEmpty { schedule(changes.roots) }
    pending.merge(LiveChanges(paths: changes.paths, rescans: changes.rescans, touched: changes.touched))
    if pending.paths.count > live_patch_max { scan_pending() }
    if !pending.is_empty && patch_timer == nil { arm_patch() }
  }

  // For too many to patch. A folder that replaced another can hold the same names with other dates.
  func scan_pending() {
    if !pending.rescans.isEmpty { full = true }
    schedule(scan_roots(of: pending))
    pending = LiveChanges(touched: pending.touched)
  }

  func scan_roots(of changes: LiveChanges) -> Set<String> {
    let filter = WatchFilter([], drives: drives, index: nil)
    return Set(changes.paths.union(changes.rescans).compactMap(filter.scan_root))
  }

  func arm_patch() { patch_timer = after(live_settle) { [unowned self] in patch() } }

  // Patches off the main thread. A reindex or load in flight could predate the changes, so the
  // patch waits for it, and is redone on the newer index if one arrives meanwhile.
  func patch() {
    patch_timer?.cancel()  // a rename doesn't wait for it
    patch_timer = nil
    guard let base = index, scan == nil, !patching else { return arm_patch() }
    let changes = pending
    pending = LiveChanges()
    patching = true
    let filter = WatchFilter(
      controller.config.index_excludes, drives: drives, index: base, opened: Set(controller.usage.keys))
    patch_queue.async {
      let patched = live_patch(base, changes, filter)
      DispatchQueue.main.async {
        self.patching = false
        guard let patched else {
          self.pending.merge(changes)
          return self.scan_pending()
        }
        if self.index !== base { return self.follow(changes) }
        if patched === base { return }
        self.applied.merge(LiveChanges(paths: changes.paths, rescans: changes.rescans))
        if self.applied.paths.count > live_patch_max {  // too many to redo: the next reindex rescans
          self.dirty.formUnion(self.scan_roots(of: self.applied))
          self.applied = LiveChanges()
        }
        self.use(patched)
        self.controller.update_status()
      }
    }
  }

  // Batch changes per root. A mount, unmount or Settings change consumes the timer's work too.
  func schedule(_ changed: Set<String>) {
    dirty.formUnion(changed)
    if timer != nil { return }
    let delay = max(live_settle, live_min_interval - Date().timeIntervalSince(last_reindex))
    timer = after(delay) { [unowned self] in reindex([]) }
  }

  func reindex(_ changed: Set<String>? = nil) {
    let roots = drives.union(["/"])
    timer?.cancel()
    timer = nil
    if let changed { dirty.formUnion(changed) } else { full = true }
    if scan != nil {
      rescan = true  // even an unmount with no dirty roots needs a new combined index
      return
    }
    dirty = full ? roots : dirty.intersection(roots)
    let reused = roots.subtracting(dirty), known = full ? nil : index
    let filter = WatchFilter(controller.config.index_excludes, drives: drives, index: nil)
    let process: Process, stderr = Pipe()
    do {
      process = try index_script([default_index_path], exclude_lines: controller.config.index_excludes)
      let variables = [
        "SEEK_DRIVES": drives.filter(filter.covers).sorted().joined(separator: "\n"),
        "SEEK_REUSE": reused.joined(separator: "\n"), "SEEK_BIN": Bundle.main.executablePath!,
      ]
      process.environment = ProcessInfo.processInfo.environment.merging(variables) { $1 }
      if known != nil { process.environment?["SEEK_KNOWS_DATES"] = "1" }
      process.qualityOfService = .utility  // otherwise fd's crawl competes with Seek
      process.standardError = stderr
      try process.run()
    } catch {
      failure = "cannot run index.sh: \(error)"
      return controller.update_status()
    }
    scan = (process, dirty)
    if full {
      full_scan_timer?.cancel()
      full_scan_timer = after(full_scan_interval) { [unowned self] in reindex() }
    }
    let is_reused = { (path: String) in filter.scan_root(path).map(reused.contains) ?? false }
    applied = LiveChanges(paths: applied.paths.filter(is_reused), rescans: applied.rescans.filter(is_reused))
    update_filter()
    full = false
    dirty.removeAll()
    last_reindex = Date()
    controller.update_status()
    DispatchQueue.global(qos: .utility).async {
      let output = stderr.fileHandleForReading.readDataToEndOfFile()  // drain before waiting to avoid deadlock
      process.waitUntilExit()
      let loaded = Result {
        if process.terminationStatus != 0 {
          let message = String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
          throw SeekError(description: "indexing failed (\(process.terminationStatus)): \(message)")
        }
        let index = try PathIndex.open(default_index_path + ".bin", opened: [])
        if let known { self.patch_queue.sync { index.fill_stats(from: known) } }  // after a patch still running
        return index
      }
      DispatchQueue.main.async { self.scan_ended(process, loaded, was_full: known == nil) }
    }
  }

  func scan_ended(_ process: Process, _ loaded: Result<PathIndex, Error>, was_full: Bool) {
    let failed = (try? loaded.get()) == nil
    if failed, let scan { dirty.formUnion(scan.roots) }
    if was_full && (failed || rescan) { full = true }
    scan = nil
    if rescan {
      rescan = false
      return reindex([])
    }
    do {
      use(try loaded.get())
      if was_full { last_full_scan = Date() }
      failure = nil
      follow(applied)  // which the reused parts lack
    } catch {
      if process.terminationReason == .uncaughtSignal && process.terminationStatus == SIGTERM {
        schedule([])  // didUnmount normally starts the next pass. Retry if the eject was cancelled.
      } else {
        failure = (error as? SeekError)?.description ?? "cannot read the index: \(error.localizedDescription)"
      }
    }
    update_filter()  // with the new index, so that no event is compared with the old one
    controller.update_status()
  }

  func use(_ loaded: PathIndex) {
    index = loaded
    update_filter()
    controller.index_changed()
  }
}
