import AppKit
import ChkCore
import ChkIcon
import Combine
import SwiftUI

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var model: AppModel!
    private var statusItem: NSStatusItem!
    private var windows: [WindowKey: NSWindow] = [:]
    private var iconWatch: AnyCancellable?

    private enum WindowKey { case onboarding, settings, history }

    func applicationDidFinishLaunching(_ notification: Notification) {
        model = AppModel()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        updateIcon()
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        // @Published emits before the value is stored: update on the next turn of the main loop
        iconWatch = Publishers.Merge3(
            model.$runningMode.map { _ in () }, model.$trusted.map { _ in () }, model.$hotkeyError.map { _ in () }
        ).receive(on: DispatchQueue.main).sink { [weak self] in self?.updateIcon() }
        if !model.trusted { showOnboarding() }
    }

    func applicationWillTerminate(_ notification: Notification) { model.shutdown() }

    /// Idle, working (busy) or no Accessibility; a failed hotkey registration dims the icon (`appearsDisabled`).
    private func updateIcon() {
        let state: ChkIcon.State = !model.trusted ? .noAccessibility : model.busy ? .working : .idle
        let button = statusItem.button
        button?.image = ChkIcon.menuBarImage(state)
        button?.appearsDisabled = model.hotkeyError != nil
        let text: String
        switch state {
        case .noAccessibility: text = "chk: needs Accessibility access"
        case .working: text = "chk is working…"
        case .idle: text = "chk"
        }
        button?.toolTip = model.hotkeyError.map { "\(text) — shortcut unavailable: \($0)" } ?? text
    }

    // MARK: menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        model.refreshTrust()
        model.refreshModelState()
        menu.removeAllItems()
        let go = menu.addItem(withTitle: "Restore diacritics  \(model.settings.diacriticsShortcut.display)", action: #selector(restoreDiacritics), keyEquivalent: "")
        go.target = self
        go.isEnabled = !model.busy
        let grammar = menu.addItem(withTitle: "Fix grammar  \(model.settings.grammarShortcut.display)", action: #selector(fixGrammar), keyEquivalent: "")
        grammar.target = self
        grammar.isEnabled = !model.busy
        if model.busy && model.runningMode == .grammar {
            menu.addItem(withTitle: "Cancel  (Esc)", action: #selector(cancelRun), keyEquivalent: "").target = self
        }
        if !model.modelInstalled {
            menu.addItem(withTitle: "Download grammar model…", action: #selector(downloadModel), keyEquivalent: "").target = self
        }
        if let err = model.hotkeyError {
            let item = menu.addItem(withTitle: "⚠︎ \(err)", action: #selector(openSettings), keyEquivalent: "")
            item.target = self
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "History…", action: #selector(openHistory), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Settings…", action: #selector(openSettings), keyEquivalent: ",").target = self
        if !model.trusted {
            menu.addItem(withTitle: "Grant Accessibility…", action: #selector(grantAccessibility), keyEquivalent: "").target = self
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit chk", action: #selector(quit), keyEquivalent: "q").target = self
    }

    @objc private func restoreDiacritics() { model.restoreDiacritics() }
    @objc private func fixGrammar() { model.fixGrammar() }
    @objc private func cancelRun() { model.cancelRun() }
    /// Starts the download and opens Settings, where its progress and its cancel button are.
    @objc private func downloadModel() {
        model.downloadGrammarModel()
        openSettings()
    }
    @objc private func openHistory() { show(.history, title: "chk — History", resizable: true) { HistoryView(model: self.model) } }
    @objc private func openSettings() { show(.settings, title: "chk — Settings") { SettingsView(model: self.model) } }
    @objc private func grantAccessibility() { showOnboarding() }
    @objc private func quit() { NSApp.terminate(nil) }

    private func showOnboarding() {
        show(.onboarding, title: "chk — Accessibility") {
            OnboardingView(model: self.model) { [weak self] in self?.windows[.onboarding]?.close() }
        }
    }

    /// Opening a window of our own is the only time chk activates itself. The window takes the size of its SwiftUI view.
    private func show<V: View>(_ key: WindowKey, title: String, resizable: Bool = false, content: () -> V) {
        if let w = windows[key], w.isVisible {
            NSApp.activate()
            w.makeKeyAndOrderFront(nil)
            return
        }
        let w = NSWindow(contentViewController: NSHostingController(rootView: content()))
        w.title = title
        w.styleMask = resizable ? [.titled, .closable, .miniaturizable, .resizable] : [.titled, .closable, .miniaturizable]
        w.isReleasedWhenClosed = false
        w.center()
        windows[key] = w
        NSApp.activate()
        w.makeKeyAndOrderFront(nil)
    }
}
