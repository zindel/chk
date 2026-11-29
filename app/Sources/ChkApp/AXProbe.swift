import AppKit
import ChkTextIO
import ApplicationServices

/// `chk --ax-probe <bundle id> [--out file]`: reads, never writes, what Accessibility shows for an app's focused
/// element, with chk's own TCC trust (start it through LaunchServices: `open -n -a chk.app --args --ax-probe …`).
/// Starts none of the app (no UI, hotkey or relay). Prints JSON to the file or stdout; lengths, never contents.
enum AXProbe {
    static func run(bundleID: String, out: String?) -> Never {
        let json = probe(bundleID: bundleID)
        let data = (try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys])) ?? Data()
        if let out {
            do { try data.write(to: URL(fileURLWithPath: out)) } catch {
                FileHandle.standardError.write(Data("chk --ax-probe: cannot write \(out): \(error.localizedDescription)\n".utf8))
                exit(1)
            }
        } else {
            FileHandle.standardOutput.write(data)
        }
        exit(json["error"] == nil ? 0 : 1)
    }

    private static func attr(_ e: AXUIElement, _ name: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
    }

    private static func element(_ e: AXUIElement, _ name: String) -> AXUIElement? {
        guard let v = attr(e, name), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    private static func describe(_ e: AXUIElement) -> [String: Any] {
        var d: [String: Any] = ["hash": CFHash(e)]
        d["role"] = attr(e, kAXRoleAttribute) as? String ?? NSNull()
        d["subrole"] = attr(e, kAXSubroleAttribute) as? String ?? NSNull()
        d["roleDescription"] = attr(e, kAXRoleDescriptionAttribute) as? String ?? NSNull()
        func settable(_ name: String) -> Any {
            var b: DarwinBoolean = false
            return AXUIElementIsAttributeSettable(e, name as CFString, &b) == .success ? b.boolValue : NSNull()
        }
        // the same reads the replacer makes
        let t = AXTextElement(e)
        let text = t.selectedText, range = t.selectedRange, value = t.value
        var attrs: [String: Any] = [:]
        attrs["AXSelectedText"] = ["readable": text != nil, "length": text?.utf16.count ?? NSNull(), "settable": settable(kAXSelectedTextAttribute)]
        attrs["AXSelectedTextRange"] = [
            "readable": range != nil, "location": range?.location ?? NSNull(), "length": range?.length ?? NSNull(),
            "settable": settable(kAXSelectedTextRangeAttribute),
        ]
        attrs["AXValue"] = ["readable": value != nil, "length": value?.utf16.count ?? NSNull(), "settable": settable(kAXValueAttribute)]
        let slice = range.flatMap { t.substring(in: $0) }
        attrs["AXStringForRange"] = ["readable": slice != nil, "length": slice?.utf16.count ?? NSNull()]
        d["attributes"] = attrs
        return d
    }

    static func probe(bundleID: String) -> [String: Any] {
        var r: [String: Any] = ["trusted": AXIsProcessTrusted(), "bundleID": bundleID]
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first else {
            r["error"] = "not running"
            return r
        }
        let pid = RunningProcess.pid(of: app)
        r["pid"] = pid
        r["appIsActive"] = app.isActive
        r["frontmostBundleID"] = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? NSNull()
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, TextReplacer.axTimeoutSeconds)
        var reads: [[String: Any]] = []
        var first: AXUIElement?
        var previous: AXUIElement?
        for n in 0..<5 {
            if n > 0 { Thread.sleep(forTimeInterval: 0.1) }
            guard let el = element(appEl, kAXFocusedUIElementAttribute) else {
                reads.append(["focusedElement": NSNull()])
                previous = nil
                continue
            }
            var row = describe(el)
            row["equalToFirst"] = first.map { CFEqual($0, el) } ?? NSNull()
            row["equalToPrevious"] = previous.map { CFEqual($0, el) } ?? NSNull()
            if first == nil { first = el }
            previous = el
            reads.append(row)
        }
        r["focusedReads"] = reads
        if let el = first {
            var chain: [String] = []
            var cur: AXUIElement? = el
            while let c = cur, chain.count < 12 {
                chain.append("\(attr(c, kAXRoleAttribute) as? String ?? "?")/\(attr(c, kAXSubroleAttribute) as? String ?? "-")")
                cur = element(c, kAXParentAttribute)
            }
            r["parentChain"] = chain
        }
        r["focusedWindow"] = element(appEl, kAXFocusedWindowAttribute).map(describe) ?? NSNull()
        return r
    }
}
