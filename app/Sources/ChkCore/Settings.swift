import Foundation

/// User settings (the launch-at-login switch lives in `SMAppService`, not here).
public struct ChkSettings: Codable, Sendable, Equatable {
    public var diacriticsShortcut: Shortcut = .diacriticsDefault
    /// ⌃⌥G: fix grammar with the language model (needs the grammar model).
    public var grammarShortcut: Shortcut = .grammarDefault
    /// Minutes of inactivity after which the inference helper exits; 0 = never.
    public var idleUnloadMinutes: Int = 10
    public var maxSelectionLength: Int = Pipeline.defaultMaxCharacters
    public var evalLogEnabled: Bool = false

    public init() {}

    enum CodingKeys: String, CodingKey { case diacriticsShortcut, grammarShortcut, idleUnloadMinutes, maxSelectionLength, evalLogEnabled }

    /// Missing keys fall back to the defaults so an older settings blob keeps working.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = ChkSettings()
        diacriticsShortcut = try c.decodeIfPresent(Shortcut.self, forKey: .diacriticsShortcut) ?? d.diacriticsShortcut
        grammarShortcut = try c.decodeIfPresent(Shortcut.self, forKey: .grammarShortcut) ?? d.grammarShortcut
        idleUnloadMinutes = try c.decodeIfPresent(Int.self, forKey: .idleUnloadMinutes) ?? d.idleUnloadMinutes
        maxSelectionLength = try c.decodeIfPresent(Int.self, forKey: .maxSelectionLength) ?? d.maxSelectionLength
        evalLogEnabled = try c.decodeIfPresent(Bool.self, forKey: .evalLogEnabled) ?? d.evalLogEnabled
    }

    public var idleSeconds: Int { max(0, idleUnloadMinutes) * 60 }
}

public final class SettingsStore: @unchecked Sendable {
    private let defaults: UserDefaults
    private let key = "chk.settings.v1"

    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    public func load() -> ChkSettings {
        guard let data = defaults.data(forKey: key), let s = try? JSONDecoder().decode(ChkSettings.self, from: data) else {
            return ChkSettings()
        }
        return s
    }

    public func save(_ s: ChkSettings) {
        if let data = try? JSONEncoder().encode(s) { defaults.set(data, forKey: key) }
    }
}
