import AppKit
import Carbon.HIToolbox
import ChkCore
import ChkIcon
import SwiftUI

// MARK: onboarding

struct OnboardingView: View {
    @ObservedObject var model: AppModel
    var close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(nsImage: ChkIcon.largeImage(side: 64)).accessibilityHidden(true)
                Text("Welcome to chk").font(.title2).bold()
            }
            if model.trusted {
                Label("Accessibility access is granted.", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                Text("Select text in any app and press \(model.settings.diacriticsShortcut.display) to restore Czech diacritics. The menu-bar icon shows what is going on.")
                Button("Done", action: close).keyboardShortcut(.defaultAction)
            } else {
                Text("chk reads the text you selected and replaces it with the corrected text. macOS only allows that after you grant Accessibility access to chk.")
                Text("Nothing leaves your Mac. chk does not record what you type and needs no Input Monitoring permission.").foregroundStyle(.secondary)
                Text("If chk is already listed and switched on, the entry is stale (chk was re-signed): select chk, remove it with −, then add it again — or run `make ax-reset`.")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("Grant Accessibility…") { model.requestAccessibility() }.keyboardShortcut(.defaultAction)
                Text("This window moves on by itself once access is granted.").font(.footnote).foregroundStyle(.secondary)
            }
        }
        .padding(24)
        .frame(width: 460)
        .task {  // poll only while this window is open: it moves on by itself once access is granted
            while !Task.isCancelled {
                model.refreshTrust()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }
}

// MARK: settings

struct ShortcutRecorderView: View {
    @ObservedObject var model: AppModel
    @Binding var shortcut: Shortcut
    @State private var recording = false
    @State private var hint = ""
    @State private var monitor: Any?

    var body: some View {
        HStack {
            Button(recording ? "Press the new shortcut…" : shortcut.display) { recording ? cancel() : start() }
                .frame(minWidth: 170)
            if recording { Text(hint.isEmpty ? "Esc cancels" : hint).font(.footnote).foregroundStyle(.secondary) }
        }
        .onDisappear { if recording { cancel() } }
    }

    private func start() {
        recording = true
        hint = ""
        model.suspendHotkeys()  // the global ⌃⌥D would swallow the key press before our window sees it
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if Int(event.keyCode) == kVK_Escape { cancel(); return nil }
            var mods: UInt32 = 0
            if event.modifierFlags.contains(.control) { mods |= Shortcut.control }
            if event.modifierFlags.contains(.option) { mods |= Shortcut.option }
            if event.modifierFlags.contains(.shift) { mods |= Shortcut.shift }
            if event.modifierFlags.contains(.command) { mods |= Shortcut.command }
            let candidate = Shortcut(keyCode: UInt32(event.keyCode), modifiers: mods)
            guard candidate.isValidGlobal else {
                hint = "Needs at least one of ⌃ ⌥ ⌘ and a letter, digit or named key"
                return nil
            }
            finish()
            if candidate != shortcut { shortcut = candidate } else { model.registerHotkeys() }  // the model re-registers on a change
            return nil
        }
    }

    private func finish() {
        if let m = monitor { NSEvent.removeMonitor(m) }
        monitor = nil
        recording = false
    }

    private func cancel() {
        finish()
        model.registerHotkeys()
    }
}

struct SettingsView: View {
    @ObservedObject var model: AppModel
    @State private var confirmDelete = false

    var body: some View {
        Form {
            Section("Shortcuts") {
                LabeledContent("Restore diacritics") { ShortcutRecorderView(model: model, shortcut: $model.settings.diacriticsShortcut) }
                if let err = model.hotkeyError { Text(err).foregroundStyle(.red).font(.footnote) }
                LabeledContent("Fix grammar") { ShortcutRecorderView(model: model, shortcut: $model.settings.grammarShortcut) }
            }
            Section("Grammar model") {
                if let p = model.modelDownload {
                    ProgressView(value: p) { Text("Downloading the grammar model… \(Int(p * 100)) %") }
                    Button("Cancel download") { model.cancelModelDownload() }
                } else if model.modelInstalled {
                    Label("The grammar model is installed.", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                } else {
                    Text("Fix grammar needs a language model (Apache-2.0) that stays on this Mac. It is downloaded once, only when you ask, and checked against a checksum.")
                        .font(.footnote).foregroundStyle(.secondary)
                    Button(model.modelDownloadText) { model.downloadGrammarModel() }
                }
                if let e = model.modelError { Text(e).font(.footnote).foregroundStyle(.red) }
            }
            Section("General") {
                Toggle("Launch at login", isOn: Binding(get: { model.loginStatus == .enabled }, set: { model.setLaunchAtLogin($0) }))
                Text(loginText).font(.footnote).foregroundStyle(.secondary)
                Stepper(value: $model.settings.idleUnloadMinutes, in: 0...240) {
                    Text(model.settings.idleUnloadMinutes == 0 ? "Keep the model loaded: always" : "Unload the model after \(model.settings.idleUnloadMinutes) min idle")
                }
                Stepper(value: $model.settings.maxSelectionLength, in: 100...20000, step: 100) {
                    Text("Longest selection: \(model.settings.maxSelectionLength) characters")
                }
            }
            Section("Eval log") {
                Toggle("Keep an on-device eval log", isOn: $model.settings.evalLogEnabled)
                Text("Off by default. When on, every correction (the text before and after, the app, timings) and what you did with it (undo, “wrong”, later edits) is written to a file on this Mac, to build your own accuracy tests. It never leaves your Mac, never covers password managers, terminals or password fields, and is capped at 10 000 corrections.")
                    .font(.footnote).foregroundStyle(.secondary)
                HStack {
                    Button("Open eval log folder") { model.openEvalLogFolder() }
                    Button("Delete eval log…", role: .destructive) { confirmDelete = true }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 540, height: 700)
        .onAppear { model.refreshLoginStatus() }
        .confirmationDialog("Delete the whole eval log?", isPresented: $confirmDelete) {
            Button("Delete", role: .destructive) { model.deleteEvalLog() }
        }
    }

    private var loginText: String {
        if let e = model.loginError { return e }
        switch model.loginStatus {
        case .enabled: return "chk starts when you log in."
        case .requiresApproval: return "Approve chk in System Settings › General › Login Items."
        case .notFound: return "Login item unavailable (install chk.app first: make install-app)."
        default: return "chk does not start at login."
        }
    }
}

// MARK: history

struct DiffTextView: View {
    let segments: [Diff.Segment]
    let side: Diff.Kind  // .delete shows the "before" text, .insert the "after" text

    var body: some View {
        Text(attributed).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
    }

    private var attributed: AttributedString {
        var out = AttributedString()
        for s in segments where s.kind == .equal || s.kind == side {
            var part = AttributedString(s.text)
            if s.kind != .equal {
                part.backgroundColor = (side == .delete ? Color.red : Color.green).opacity(0.3)
            }
            out += part
        }
        return out
    }
}

struct HistoryView: View {
    @ObservedObject var model: AppModel
    @State private var selection: String?
    @State private var marked: Set<String> = []  // ids marked wrong in this window

    var body: some View {
        NavigationSplitView {
            List(model.history, selection: $selection) { e in
                VStack(alignment: .leading, spacing: 2) {
                    Text(e.output.prefix(60)).lineLimit(1)
                    Text("\(e.date.formatted(date: .abbreviated, time: .standard)) · \(e.appName) · \(e.mode) · \(e.capture)→\(e.replace)")
                        .font(.caption).foregroundStyle(.secondary)
                }.tag(e.id)
            }
            .overlay { if model.history.isEmpty { Text("No corrections yet").foregroundStyle(.secondary) } }
            .navigationSplitViewColumnWidth(min: 260, ideal: 320)
        } detail: {
            if let e = model.history.first(where: { $0.id == selection }) {
                detail(e)
            } else {
                Text("Select a correction").foregroundStyle(.secondary)
            }
        }
        .toolbar {
            Button("Clear history", role: .destructive) { model.clearHistory() }
        }
        .frame(minWidth: 820, idealWidth: 860, minHeight: 460, idealHeight: 520)
    }

    private func detail(_ e: HistoryEntry) -> some View {
        let segments = Diff.words(old: e.input, new: e.output)
        return ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("\(e.appName) — \(e.date.formatted(date: .complete, time: .standard))").font(.headline)
                GroupBox("Before") { DiffTextView(segments: segments, side: .delete).padding(4) }
                GroupBox("After") { DiffTextView(segments: segments, side: .insert).padding(4) }
                if e.mode == "grammar" { guardrailBox(e) }
                HStack {
                    Button("Copy original") { model.copyOriginal(e) }
                    Button {
                        model.markWrong(e)
                        marked.insert(e.id)
                    } label: {
                        Label(marked.contains(e.id) ? "Marked as wrong" : "Wrong", systemImage: "hand.thumbsdown")
                    }
                    .disabled(marked.contains(e.id))
                }
            }.padding()
        }
    }

    /// ⌃⌥G: which chunks the guardrails kept at the stage A text, and why.
    @ViewBuilder private func guardrailBox(_ e: HistoryEntry) -> some View {
        GroupBox("Guardrails") {
            VStack(alignment: .leading, spacing: 2) {
                if e.fallback == "diacritics_only" {
                    Text("Grammar skipped: too many chunks were rejected, only diacritics were applied.").foregroundStyle(.orange)
                }
                if let rejections = e.rejections, !rejections.isEmpty {
                    ForEach(rejections, id: \.self) { Text($0).font(.callout.monospaced()) }
                } else if e.fallback != "diacritics_only" {
                    Text("Every chunk passed.").foregroundStyle(.secondary)
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(4)
        }
    }
}
