import AppKit
import Foundation

private func parseSelfTestOutputDir(from args: [String]) -> URL? {
    guard args.contains("--self-test") else { return nil }
    if let outIdx = args.firstIndex(of: "--out"), outIdx + 1 < args.count {
        return URL(fileURLWithPath: args[outIdx + 1], isDirectory: true)
    }
    return FileManager.default.temporaryDirectory
        .appendingPathComponent("snipping-tool-selftest", isDirectory: true)
}

let app = NSApplication.shared
let selfTestDir = parseSelfTestOutputDir(from: CommandLine.arguments)
// Start as menu-bar accessory app (`LSUIElement`); promotes to `.regular` only when an Editor opens.
app.setActivationPolicy(.accessory)

// Keep a strong global reference because NSApplication.delegate is weak.
let appDelegate = AppDelegate(selfTestOutputDir: selfTestDir)
app.delegate = appDelegate
app.run()
