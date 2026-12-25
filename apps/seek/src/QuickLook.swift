import Quartz

extension Controller {
  // Cmd+Y, as in Finder.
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
      quick_look_pending = after(wait) { [self] in set_quick_look(quick_look_wanted) }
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
}
