import AppKit

extension Controller {
  func load_usage_store() {
    do {
      usage = try load_usage(default_usage_path)
    } catch {
      usage_error = "cannot read \(default_usage_path): \(error.localizedDescription)"
    }
  }

  func record_open(_ path: String) {
    var updated = usage
    record_usage(&updated, path: path, now: Date().timeIntervalSince1970)
    store_usage(updated)
    if index?.in_collapsed(path) == true { indexer.follow(LiveChanges(paths: [path])) }  // now shown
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
    history_store.removeObject(forKey: "query_history")
    recall_pos = nil
    panel.undoManager?.registerUndo(withTarget: self) { controller in
      controller.history_store.set(history, forKey: "query_history")
    }
    replace_usage([:], done: "Cleared recents and search history")
  }

  func replace_usage(_ updated: [String: Usage], done: String) {
    if usage_error != nil { return update_status() }
    let previous = usage
    store_usage(updated)
    panel.undoManager?.registerUndo(withTarget: self) { controller in
      controller.notice = nil
      controller.store_usage(previous)
      controller.run_search()
    }
    // the recents list drops the forgotten rows; ranked results keep them until the next keystroke
    if showing_recents, let index = results_index {
      results = results.filter { updated[index.path(Int($0.idx))] != nil }
      reload_rows()
      if !results.isEmpty { table.selectRowIndexes([0], byExtendingSelection: false) }
    }
    notice = "\(done)  ·  ⌘Z puts it back"
    update_status()
  }

  func store_usage(_ updated: [String: Usage]) {
    if usage_error != nil { return }  // never overwrite a store that failed to load
    usage = updated
    usage_stamp += 1
    let snapshot = usage, stamp = usage_stamp, index = index
    search_queue.async {
      if let index { self.update_boosts(index, usage: snapshot, stamp: stamp) }  // before the next show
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
