// Seek: minimal fuzzy finder for every file and directory on this Mac and its connected external
// drives, plus contacts, System Settings and a calculator.
// Cmd+Space (Cmd+, changes it) toggles a search panel; Cmd+/ in it lists every filter and key. Opened
// paths rank higher and an empty query lists recent ones. Paths come from index.sh (fd), patched or
// re-run when FSEvents report created, removed or renamed paths.
// CLI for testing: Seek --calc <text> | --watch [--roots] [--scanning] [--event <kind>] [--index <file>] [--exclude <pattern>]... [--drive <path>]... path ... |
//   --ui-check | --contact <text> --contacts <file.json> | --query <text> [--index <paths.txt>] [--limit <n>]
//   [--queries [--fresh]] [--highlight] [--snippets] [--usage <usage.json>] [--changed <path>]... [--rescan <path>]... |
//   --build-index <paths.txt> <index>
import AppKit

let args = CommandLine.arguments
if let text = flag_value(args, "--calc") { run_calc_cli(text) }
if args.contains("--watch") { run_watch_cli(args) }
if args.contains("--contact") { run_contact_cli(args) }
if args.contains("--setting") { run_setting_cli(args) }
if args.contains("--build-index") { run_build_cli(args) }
if args.contains("--query") { run_cli(args) }
let app = NSApplication.shared
let controller = Controller()
if args.contains("--ui-check") { run_ui_check(controller) }
if let folder = flag_value(args, "--live-check") { run_live_check(folder, controller) }
app.delegate = controller
app.setActivationPolicy(.accessory)
app.run()
