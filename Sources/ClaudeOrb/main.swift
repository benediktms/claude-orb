// Floating overlay showing the live status of every Claude Code session on this
// machine. See README.md for the data sources, the tuning knobs, and the known
// limits.
//
// Run:  swift run orb
// Test: swift run orb --selftest
import AppKit

if CommandLine.arguments.contains("--selftest") { runSelfTest() }

let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
