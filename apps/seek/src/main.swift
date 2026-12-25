// Seek: minimal fuzzy finder for every file and directory on this Mac and its connected external
// drives, plus contacts, System Settings and a calculator.
// Cmd+Space (Cmd+, changes it) toggles a search panel; Cmd+/ in it lists every filter and key. Opened
// paths rank higher and an empty query lists recent ones. Paths come from index.sh (fd), patched or
// re-run when FSEvents report created, removed or renamed paths.
// CLI: seek find, ssh and otp (see --help). For testing: Seek --calc <text> | --watch [--roots] [--scanning] [--event <kind>] [--index <file>] [--exclude <pattern>]... [--drive <path>]... path ... |
//   --contact <text> --contacts <file.json> | --query <text> [--index <paths.txt>] [--limit <n>]
//   [--queries [--fresh]] [--highlight] [--snippets] [--usage <usage.json>] [--changed <path>]... [--rescan <path>]... |
//   --build-index <paths.txt> <index>
import AppKit

let args = CommandLine.arguments
if ProcessInfo.processInfo.environment["SEEK_SSH_ASKPASS"] == "1" {
  do { try SSHAskpass.reply(Array(args.dropFirst())); exit(0) } catch { exit(1) }
}
if args == [args[0], "--init-config"] {
  do { try SeekConfig.initialize(); exit(0) } catch { fail(auth_message(error)) }
}
if args.count > 1, args[1] == "find" { run_find_cli(Array(args.dropFirst(2))) }
if args.count > 1, ["ssh", "otp", "--help"].contains(args[1]) { run_auth_cli(Array(args.dropFirst())) }
if let text = flag_value(args, "--calc") { run_calc_cli(text) }
if args.contains("--watch") { run_watch_cli(args) }
if args.contains("--contact") { run_contact_cli(args) }
if args.contains("--setting") { run_setting_cli(args) }
if args.contains("--build-index") { run_build_cli(args) }
if args.contains("--query") { run_cli(args) }
#if !SEEK_TESTS
  if args.contains("--ui-check") || args.contains("--live-check") { fail("Test build required", status: 2) }
#endif
let app = NSApplication.shared
let controller = Controller()
#if SEEK_TESTS
  if args.contains("--ui-check") { run_ui_check(controller) }
  if let folder = flag_value(args, "--live-check") { run_live_check(folder, controller) }
#endif
do { controller.config = try SeekConfig.read() } catch {
  let alert = NSAlert()
  alert.messageText = "Seek cannot load config.json"
  alert.informativeText = auth_message(error)
  alert.addButton(withTitle: "Show in Finder")
  alert.addButton(withTitle: "Quit")
  if alert.runModal() == .alertFirstButtonReturn {
    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: SeekConfig.path)])
  }
  exit(0)  // launchd restarts failed exits, including a deliberate Quit from this alert.
}
app.delegate = controller
app.setActivationPolicy(.accessory)
app.run()
