import AppKit
import ApplicationServices
import ChkCore
import Carbon.HIToolbox
import Foundation
import Darwin

// The real implementations of the protocols in Protocols.swift. Nothing here has logic worth testing without a GUI
// session; the orchestrator is tested with fakes.

public final class SystemFrontmost: FrontmostAppProvider {
    public init() {}

    public func frontmost() -> AppInfo? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        let pid = RunningProcess.pid(of: app)
        return AppInfo(pid: pid, bundleID: app.bundleIdentifier ?? "unknown.pid\(pid)", name: app.localizedName ?? "?")
    }

    public func activate(_ app: AppInfo) {
        NSRunningApplication(processIdentifier: app.pid)?.activate(options: [])
    }
}

public final class SystemSecureInput: SecureInputProbe {
    public init() {}
    public func isSecureEventInputEnabled() -> Bool { IsSecureEventInputEnabled() }
}

public final class SystemModifiers: ModifierSource {
    public init() {}
    public func anyModifierHeld() -> Bool {
        // Physical keys only: .combinedSessionState also reflects the events we post ourselves (a ⌘C without a Command
        // release would look like a held modifier). CGEventSource.h: .hidSystemState is "the combined state of all
        // hardware event sources", .combinedSessionState that of "all event sources posting to the login session".
        !CGEventSource.flagsState(.hidSystemState)
            .intersection([.maskCommand, .maskAlternate, .maskControl, .maskShift, .maskSecondaryFn]).isEmpty
    }
}

/// Posts through a private event source so the modifiers the user is still holding do not merge into our
/// event: the flags are exactly the ones we pass.
public final class SystemKeyPoster: KeyPoster {
    private let source = CGEventSource(stateID: .privateState)
    public init() {}

    public func post(keyCode: UInt16, down: Bool, flags: KeyFlags) {
        guard let e = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(keyCode), keyDown: down) else { return }
        if keyCode == TextReplacer.keyCommand { e.type = .flagsChanged }  // a modifier key is a flagsChanged event
        e.flags = flags.contains(.command) ? .maskCommand : []
        e.post(tap: .cghidEventTap)
    }
}

public struct SystemClock: Clock {
    public init() {}
    public func nowMs() -> Int { Int(DispatchTime.now().uptimeNanoseconds / 1_000_000) }
    /// Always the full time, also in a cancelled task: the callers wait for another app to copy or paste.
    public func sleep(ms: Int) async {
        let ns = UInt64(max(0, ms)) * 1_000_000
        await Task.detached { try? await Task.sleep(nanoseconds: ns) }.value
    }
}

// MARK: Accessibility

public final class AXTextElement: TextElement {
    public let element: AXUIElement
    public let pid: Int32

    public init(_ element: AXUIElement) {
        self.element = element
        AXUIElementSetMessagingTimeout(element, TextReplacer.axTimeoutSeconds)  // an unresponsive app must not freeze the menu-bar app
        var p: pid_t = 0
        AXUIElementGetPid(element, &p)
        pid = p
    }

    private func copy(_ attribute: String) -> CFTypeRef? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &v) == .success else { return nil }
        return v
    }

    public var role: String? { copy(kAXRoleAttribute) as? String }
    public var subrole: String? { copy(kAXSubroleAttribute) as? String }
    public var selectedText: String? { copy(kAXSelectedTextAttribute) as? String }
    public var value: String? { copy(kAXValueAttribute) as? String }

    public var selectedRange: UTF16Range? {
        guard let v = copy(kAXSelectedTextRangeAttribute), CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var r = CFRange()
        guard AXValueGetValue(v as! AXValue, .cfRange, &r) else { return nil }
        return UTF16Range(location: r.location, length: r.length)
    }

    public func substring(in range: UTF16Range) -> String? {
        var r = CFRange(location: range.location, length: range.length)
        guard let param = AXValueCreate(.cfRange, &r) else { return nil }
        var out: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(element, kAXStringForRangeParameterizedAttribute as CFString, param, &out) == .success
        else { return nil }
        return out as? String
    }

    public func setSelectedText(_ text: String) {
        _ = AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFString)
    }

    public func describe() -> String { "\(role ?? "-")/\(subrole ?? "-") hash=\(CFHash(element))" }

    public func isSame(as other: TextElement) -> Bool {
        guard let o = other as? AXTextElement else { return false }
        return CFEqual(element, o.element)
    }
}

public final class SystemAccessibility: AccessibilityProvider {
    public init() {}

    public func isTrusted() -> Bool { AXIsProcessTrusted() }

    public func focusedElement(of app: AppInfo) -> TextElement? {
        let appElement = AXUIElementCreateApplication(app.pid)
        AXUIElementSetMessagingTimeout(appElement, TextReplacer.axTimeoutSeconds)
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXFocusedUIElementAttribute as CFString, &v) == .success,
            let v, CFGetTypeID(v) == AXUIElementGetTypeID()
        else { return nil }
        return AXTextElement(v as! AXUIElement)
    }

    public func enableManualAccessibility(for app: AppInfo) {
        _ = AXUIElementSetAttributeValue(AXUIElementCreateApplication(app.pid), "AXManualAccessibility" as CFString, kCFBooleanTrue)
    }
}

extension TextIOEnvironment {
    /// The real thing; `pasteboard` is injectable for tests that touch a named pasteboard.
    public static func system(pasteboard: PasteboardAccess = SystemPasteboard()) -> TextIOEnvironment {
        TextIOEnvironment(
            frontmost: SystemFrontmost(), ax: SystemAccessibility(), pasteboard: pasteboard, keys: SystemKeyPoster(),
            modifiers: SystemModifiers(), secureInput: SystemSecureInput(), clock: SystemClock())
    }
}

public enum RunningProcess {
    /// `NSRunningApplication.processIdentifier`, or for an app LaunchServices registered without a process (pid -1; seen
    /// with LibreOffice, whose `soffice` is started through a launcher) the pid of a process running its executable.
    /// Paths are compared with symlinks resolved on both sides (`proc_pidpath` gives the kernel's resolved path). When
    /// several processes share the executable (a headless converter next to the GUI), the lowest pid wins: that is the
    /// oldest, usually the GUI app; the pid is only used for AX and activation, never to address the ⌘C/⌘V events.
    public static func pid(of app: NSRunningApplication) -> Int32 {
        if app.processIdentifier > 0 { return app.processIdentifier }
        guard let url = app.executableURL else { return app.processIdentifier }
        let path = url.resolvingSymlinksInPath().path
        var pids = [pid_t](repeating: 0, count: Int(max(proc_listallpids(nil, 0), 0)) + 32)
        let n = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        var buf = [CChar](repeating: 0, count: 4096)
        for pid in pids.prefix(Int(max(n, 0))).filter({ $0 > 0 }).sorted() {
            let len = proc_pidpath(pid, &buf, UInt32(buf.count))
            if len > 0, URL(fileURLWithPath: String(cString: buf)).resolvingSymlinksInPath().path == path { return pid }
        }
        return app.processIdentifier
    }
}
