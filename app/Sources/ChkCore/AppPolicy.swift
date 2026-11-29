import Foundation

/// Which apps chk never touches. Shared by the text capture (refuses), the eval log (never records) and
/// the per-app table.
public enum AppPolicy {
    /// Password managers and the keychain UI: refuse, touch nothing, log nothing.
    public static let denylisted: Set<String> = [
        "com.1password.1password", "com.agilebits.onepassword7", "com.agilebits.onepassword-osx",
        "com.bitwarden.desktop", "com.apple.keychainaccess", "com.apple.Passwords",
    ]

    /// Terminals: the selection is not a text field and ⌘V would paste at the cursor. Refuse with a hint.
    public static let terminals: Set<String> = [
        "com.apple.Terminal", "net.kovidgoyal.kitty", "org.alacritty", "com.superlogical.rex", "com.googlecode.iterm2",
        "com.mitchellh.ghostty", "com.github.wez.wezterm", "dev.warp.Warp-Stable", "co.zeit.hyper", "org.tabby",
        "com.raphaelamorim.rio", "com.termius-dmg.mac",
    ]

    public static func isDenylisted(_ bundleID: String) -> Bool { denylisted.contains(bundleID) }
    public static func isTerminal(_ bundleID: String) -> Bool { terminals.contains(bundleID) }

    /// False for apps whose text must never reach the history or the eval log.
    public static func isLoggable(_ bundleID: String) -> Bool { !isDenylisted(bundleID) && !isTerminal(bundleID) }
}
