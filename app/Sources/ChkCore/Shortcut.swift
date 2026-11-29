import Foundation

/// A global shortcut: a macOS virtual key code and Carbon modifier flags (`cmdKey` …), no AppKit needed.
public struct Shortcut: Codable, Sendable, Equatable {
    public static let command: UInt32 = 0x100
    public static let shift: UInt32 = 0x200
    public static let option: UInt32 = 0x800
    public static let control: UInt32 = 0x1000

    public var keyCode: UInt32
    public var modifiers: UInt32

    public init(keyCode: UInt32, modifiers: UInt32) {
        self.keyCode = keyCode
        self.modifiers = modifiers
    }

    public static let diacriticsDefault = Shortcut(keyCode: 2, modifiers: control | option)  // ⌃⌥D (kVK_ANSI_D)
    public static let grammarDefault = Shortcut(keyCode: 5, modifiers: control | option)  // ⌃⌥G (kVK_ANSI_G)

    /// Letters and digits of the ANSI layout plus a few named keys (virtual key code → label).
    static let names: [UInt32: String] = [
        0: "A", 11: "B", 8: "C", 2: "D", 14: "E", 3: "F", 5: "G", 4: "H", 34: "I", 38: "J", 40: "K", 37: "L", 46: "M",
        45: "N", 31: "O", 35: "P", 12: "Q", 15: "R", 1: "S", 17: "T", 32: "U", 9: "V", 13: "W", 7: "X", 16: "Y", 6: "Z",
        29: "0", 18: "1", 19: "2", 20: "3", 21: "4", 23: "5", 22: "6", 26: "7", 28: "8", 25: "9",
        27: "-", 24: "=", 33: "[", 30: "]", 41: ";", 39: "'", 43: ",", 47: ".", 44: "/", 42: "\\", 50: "`",
        36: "↩", 48: "⇥", 49: "Space", 51: "⌫", 117: "⌦", 115: "↖", 119: "↘", 116: "⇞", 121: "⇟",
        123: "←", 124: "→", 125: "↓", 126: "↑",
        122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8", 101: "F9", 109: "F10", 103: "F11", 111: "F12",
    ]  // fmt: skip

    /// "⌃⌥D": modifiers in the macOS order ⌃⌥⇧⌘, then the key.
    public var display: String {
        var s = ""
        if modifiers & Self.control != 0 { s += "⌃" }
        if modifiers & Self.option != 0 { s += "⌥" }
        if modifiers & Self.shift != 0 { s += "⇧" }
        if modifiers & Self.command != 0 { s += "⌘" }
        return s + (Self.names[keyCode] ?? "key\(keyCode)")
    }

    /// Global shortcuts need at least one of ⌃ ⌥ ⌘ (⇧ alone would break typing).
    public var isValidGlobal: Bool {
        modifiers & (Self.control | Self.option | Self.command) != 0 && Self.names[keyCode] != nil
    }
}
