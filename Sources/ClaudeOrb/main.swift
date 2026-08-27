// Floating overlay showing the live status of every Claude Code session on this
// machine. See README.md for the data sources, the tuning knobs, and the known
// limits.
//
// Run:  swift run orb
// Test: swift run orb --selftest
import AppKit

let usage = """
orb — floating overlay of every Claude Code session on this machine

Usage: orb [options]

Options:
  --auto-hide   Fade the overlay out while cmux is the frontmost app.
  --selftest    Run assertions and compile the Metal shader, then exit.
  -h, --help    Show this help.
"""

let args = CommandLine.arguments.dropFirst()
if args.contains("--help") || args.contains("-h") {
    print(usage)
    exit(0)
}
if let bad = args.first(where: { $0 != "--auto-hide" && $0 != "--selftest" }) {
    FileHandle.standardError.write("orb: unknown option \(bad)\n\n\(usage)\n".data(using: .utf8)!)
    exit(2)
}
if args.contains("--selftest") { runSelfTest() }

let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
