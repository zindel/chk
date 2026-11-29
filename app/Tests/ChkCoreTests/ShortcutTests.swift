import Foundation
import Testing

@testable import ChkCore

@Suite struct ShortcutTests {
    @Test func defaultsFormatAsControlOptionLetter() {
        #expect(Shortcut.diacriticsDefault.display == "⌃⌥D")
        #expect(Shortcut.grammarDefault.display == "⌃⌥G")
        #expect(Shortcut.diacriticsDefault.keyCode == 2)  // kVK_ANSI_D
        #expect(Shortcut.grammarDefault.keyCode == 5)  // kVK_ANSI_G
        #expect(Shortcut.diacriticsDefault.modifiers == 0x1000 | 0x800)  // controlKey | optionKey
    }

    @Test func modifierOrderIsControlOptionShiftCommand() {
        let s = Shortcut(keyCode: 49, modifiers: Shortcut.command | Shortcut.shift | Shortcut.option | Shortcut.control)
        #expect(s.display == "⌃⌥⇧⌘Space")
    }

    @Test func aGlobalShortcutNeedsControlOptionOrCommand() {
        #expect(Shortcut(keyCode: 2, modifiers: Shortcut.control).isValidGlobal)
        #expect(Shortcut(keyCode: 2, modifiers: Shortcut.command).isValidGlobal)
        #expect(!Shortcut(keyCode: 2, modifiers: Shortcut.shift).isValidGlobal)
        #expect(!Shortcut(keyCode: 2, modifiers: 0).isValidGlobal)
        #expect(!Shortcut(keyCode: 250, modifiers: Shortcut.control).isValidGlobal)  // unknown key
    }

    @Test func theGrammarShortcutIsAStoredSettingOfItsOwn() {
        let s = ChkSettings()
        #expect(s.diacriticsShortcut == .diacriticsDefault)
        #expect(s.grammarShortcut == .grammarDefault && s.grammarShortcut != s.diacriticsShortcut)
    }

    @Test func settingsDefaultsAndPersistence() throws {
        let s = ChkSettings()
        #expect(s.idleUnloadMinutes == 10 && s.idleSeconds == 600)
        #expect(s.maxSelectionLength == 2000)
        #expect(!s.evalLogEnabled)  // off by default
        let defaults = UserDefaults(suiteName: "chk-test-\(UUID())")!
        let store = SettingsStore(defaults: defaults)
        #expect(store.load() == ChkSettings())
        var changed = s
        changed.evalLogEnabled = true
        changed.idleUnloadMinutes = 0
        store.save(changed)
        #expect(store.load() == changed)
        // An old blob without newer keys decodes with defaults.
        let old = try JSONDecoder().decode(ChkSettings.self, from: Data(#"{"idleUnloadMinutes":3}"#.utf8))
        #expect(old.idleUnloadMinutes == 3 && old.maxSelectionLength == 2000 && !old.evalLogEnabled)
    }
}
