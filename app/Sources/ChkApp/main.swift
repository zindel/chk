import AppKit
import ChkCore
import ChkIcon

// chk: menu-bar app (LSUIElement). The delegate owns everything; the hotkey never activates the app.
switch LaunchMode.parse(CommandLine.arguments, bundleID: Bundle.main.bundleIdentifier ?? "") {
case .exit(let status, let message):
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(status)
case .probe(let bundleID, let out):
    AXProbe.run(bundleID: bundleID, out: out)  // exits: no UI, hotkey or relay
case .renderIcon(let dir):
    do { try ChkIcon.writeIconset(to: URL(fileURLWithPath: dir)) } catch {
        FileHandle.standardError.write(Data("chk --render-icon: \(error.localizedDescription)\n".utf8))
        exit(1)
    }
    exit(0)
case .run:
    break
}
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = MainActor.assumeIsolated { AppDelegate() }
app.delegate = delegate
app.run()
