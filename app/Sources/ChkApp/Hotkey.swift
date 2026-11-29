import Carbon.HIToolbox
import ChkCore
import Foundation

/// Global shortcuts through Carbon `RegisterEventHotKey`: no Input Monitoring permission, no event tap. Owned by the
/// `AppModel`; Carbon delivers application-target hot-key events on the main thread.
@MainActor final class HotkeyCenter {
    private static let signature: OSType = 0x6368_6B20  // 'chk '

    nonisolated(unsafe) private var handler: EventHandlerRef?  // nonisolated: `deinit` removes it
    private var refs: [UInt32: EventHotKeyRef] = [:]
    private var actions: [UInt32: () -> Void] = [:]

    deinit {
        // The handler holds this object unretained: it must not outlive it.
        if let handler { RemoveEventHandler(handler) }
    }

    private func installHandlerIfNeeded() {
        guard handler == nil else { return }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, userData in
                var id = EventHotKeyID()
                GetEventParameter(
                    event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                    MemoryLayout<EventHotKeyID>.size, nil, &id)
                guard let userData else { return noErr }
                let center = Unmanaged<HotkeyCenter>.fromOpaque(userData).takeUnretainedValue()
                MainActor.assumeIsolated { center.actions[id.id]?() }
                return noErr
            }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &handler)
    }

    /// nil on success, else a message for the user (for example when another app owns the shortcut).
    func register(id: UInt32, _ shortcut: Shortcut, action: @escaping () -> Void) -> String? {
        installHandlerIfNeeded()
        unregister(id: id)
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            shortcut.keyCode, shortcut.modifiers, EventHotKeyID(signature: Self.signature, id: id),
            GetApplicationEventTarget(), 0, &ref)
        guard status == noErr, let ref else {
            if status == OSStatus(eventHotKeyExistsErr) { return "\(shortcut.display) is already taken by another app" }
            return "\(shortcut.display) could not be registered (error \(status))"
        }
        refs[id] = ref
        actions[id] = action
        return nil
    }

    func unregister(id: UInt32) {
        if let ref = refs.removeValue(forKey: id) { UnregisterEventHotKey(ref) }
        actions[id] = nil
    }
}
