import AppKit
import MurmurCore
import SwiftUI

/// Edit a dictation and choose what Murmur should remember from the edit. Used in History and in the quick panel.
/// Fixes of misheard words are ticked; rewording and word forms are listed unticked and can be forced.
struct CorrectionEditor: View {
    let item: HistoryItem
    let source: String
    let done: (Corrections.Learned?, String) -> Void   // nil = cancelled

    @State private var draft: String
    @State private var edits: [CorrectionEdit] = []
    @State private var off: Set<String> = []   // suggested, unticked by the user
    @State private var on: Set<String> = []    // not suggested, ticked by the user
    @FocusState private var focused: Bool

    init(item: HistoryItem, source: String, done: @escaping (Corrections.Learned?, String) -> Void) {
        self.item = item; self.source = source; self.done = done
        _draft = State(initialValue: item.finalText)
    }

    private var candidates: [CorrectionEdit] { edits.filter { !$0.from.isEmpty && !$0.to.isEmpty && $0.kind != .casing } }

    private func chosen() -> [CorrectionEdit] {
        candidates.compactMap { e in
            var e = e
            if e.action == .none {
                guard on.contains(e.id) else { return nil }
                e.action = .replace
            } else if off.contains(e.id) { return nil }
            return e
        }
    }

    private func ticked(_ e: CorrectionEdit) -> Binding<Bool> {
        Binding(get: { e.action == .none ? on.contains(e.id) : !off.contains(e.id) },
                set: { v in
                    if e.action == .none { if v { on.insert(e.id) } else { on.remove(e.id) } }
                    else { if v { off.remove(e.id) } else { off.insert(e.id) } }
                })
    }

    private func label(_ e: CorrectionEdit) -> String {
        switch e.kind {
        case .misheard: return e.action == .none ? "ordinary words" : "misheard"
        case .spelling: return "spelling"
        case .form: return "word form"
        default: return e.action == .hint ? "term, as a hint" : "rewording"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextEditor(text: $draft)
                .font(.title3)
                .focused($focused)
                .scrollContentBackground(.hidden)
                .padding(6)
                .frame(minHeight: 84, maxHeight: 240)
                .background(RoundedRectangle(cornerRadius: 8).fill(.quaternary.opacity(0.5)))
            if !candidates.isEmpty {
                Text("Murmur will remember").font(.caption).foregroundStyle(.secondary)
                ForEach(candidates) { e in
                    Toggle(isOn: ticked(e)) {
                        HStack(spacing: 6) {
                            Text(e.from).strikethrough().foregroundStyle(.secondary)
                            Image(systemName: "arrow.right").font(.caption).foregroundStyle(.secondary)
                            Text(e.to).fontWeight(.medium)
                            Text(label(e)).font(.caption).foregroundStyle(.tertiary)
                        }
                    }
                    .toggleStyle(.checkbox)
                }
            } else if draft != item.text {
                Text("No misheard word to remember here; the corrected text is still kept as an example.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Button("Cancel") { done(nil, draft) }.keyboardShortcut(.cancelAction)
                Spacer()
                Text("⌘↩").font(.caption).foregroundStyle(.tertiary)
                Button("Save") {
                    done(DictionaryStore.shared.correct(item, to: draft, edits: chosen(), source: source), draft)
                }
                .keyboardShortcut(.return, modifiers: .command)
                .buttonStyle(.borderedProminent)
                .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || draft == item.finalText)
            }
        }
        .onAppear { edits = Corrections.diff(original: item.text, corrected: draft); focused = true }
        .onChange(of: draft) { edits = Corrections.diff(original: item.text, corrected: draft) }
    }
}

/// The quick way to fix the last dictation from anywhere: double-tap the hotkey (or the menu). A small floating
/// window with the text; ⌘↩ learns the fix, puts the corrected text on the clipboard and returns to the app.
@MainActor
final class CorrectionPanel: NSObject, NSWindowDelegate {
    static let shared = CorrectionPanel()
    private var panel: NSPanel?
    private var previous: NSRunningApplication?

    func show() {
        guard let item = HistoryStore.shared.items.first(where: { !$0.text.isEmpty }) else {
            Dictation.shared.notify("Nothing to correct yet", ok: false)
            return
        }
        panel?.close()
        let front = NSWorkspace.shared.frontmostApplication
        if front?.processIdentifier != ProcessInfo.processInfo.processIdentifier { previous = front }
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 560, height: 280),
                        styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        p.title = "Correct last dictation"
        p.isFloatingPanel = true
        p.level = .floating
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.contentView = NSHostingView(rootView:
            VStack(alignment: .leading, spacing: 8) {
                Text([item.appName, item.date.formatted(date: .omitted, time: .shortened)].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary)
                CorrectionEditor(item: item, source: "panel") { [weak self] learned, text in self?.finish(learned, text) }
            }
            .padding(16)
            .frame(minWidth: 460, minHeight: 220))
        p.center()
        p.delegate = self
        panel = p
        NSApp.activate(ignoringOtherApps: true)
        p.makeKeyAndOrderFront(nil)
    }

    private func finish(_ learned: Corrections.Learned?, _ text: String) {
        panel?.close()
        panel = nil
        if learned != nil { Inserter.copy(text) }
        previous?.activate()
        previous = nil
        guard let learned else { return }
        let what = learned.added.first.map { "Learned: \($0.from) → \($0.to)" + (learned.added.count > 1 ? " +\(learned.added.count - 1)" : "") } ?? "Corrected"
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { Dictation.shared.notify(what + " · copied") }
    }

    func windowWillClose(_ notification: Notification) { panel = nil }
}

// MARK: - Dictionary

struct DictionaryView: View {
    @EnvironmentObject var s: Settings
    @EnvironmentObject var dict: DictionaryStore
    @State private var heard = ""
    @State private var meant = ""
    @State private var confirmDelete = false

    private var rules: [CorrectionRule] { dict.rules.sorted { $0.lastSeen > $1.lastSeen } }

    var body: some View {
        Form {
            Section {
                TextField("Vocabulary", text: $s.vocabulary, prompt: Text("e.g. ClickHouse, Kubernetes, Тимур Галиев"), axis: .vertical)
                    .lineLimit(1...4).labelsHidden()
            } header: { Text("Vocabulary") } footer: {
                Text("Names and terms you use. A hint for the speech model and the dictionary of the cleanup model.")
            }
            Section {
                if rules.isEmpty {
                    Text("Nothing learned yet. Fix a misheard word — right in the field after the text is pasted, in History, or double-tap the hotkey for the last dictation — and Murmur remembers it.")
                        .foregroundStyle(.secondary)
                }
                ForEach(rules) { r in
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(r.from).foregroundStyle(.secondary)
                                Image(systemName: "arrow.right").font(.caption).foregroundStyle(.secondary)
                                Text(r.to).fontWeight(.medium)
                            }
                            Text("corrected ×\(r.count) · applied \(r.applied)× · \(r.source == "field" ? "from an edit in the field" : r.source == "manual" ? "added by hand" : "from a correction")\(r.replace ? "" : " · hint only")")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Toggle("Replace", isOn: Binding(get: { r.replace }, set: { dict.setReplace(r.id, $0) })).labelsHidden()
                            .help("On: the heard form is rewritten in every dictation. Off: only a hint for the models.")
                        Button(role: .destructive) { dict.remove(r.id) } label: { Image(systemName: "trash") }.buttonStyle(.borderless)
                    }
                }
                HStack {
                    TextField("Heard", text: $heard, prompt: Text("heard, e.g. кат буст")).labelsHidden()
                    Image(systemName: "arrow.right").foregroundStyle(.secondary)
                    TextField("Meant", text: $meant, prompt: Text("meant, e.g. CatBoost")).labelsHidden()
                    Button("Add") { dict.add(from: heard, to: meant, replace: true); heard = ""; meant = "" }
                        .disabled(meant.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            } header: { Text("Learned from your corrections") } footer: {
                Text("Switch on: the heard form is replaced in every dictation, in any Russian case form. Switch off: the word only biases the speech and cleanup models. A replacement you undo switches itself off.")
            }
            Section {
                Toggle("Learn from edits I make in the field after the text is pasted", isOn: $s.learnFromEdits)
                LabeledContent("Corrected dictations kept", value: "\(dict.events.count) (\(dict.events.filter { $0.audioFile != nil }.count) with audio)")
                LabeledContent("Speech model hint") {
                    Text(Corrections.whisperPrompt(vocabulary: s.vocabulary, rules: dict.rules)).font(.caption).foregroundStyle(.secondary)
                        .multilineTextAlignment(.trailing).textSelection(.enabled)
                }
                HStack {
                    Button("Show in Finder") { NSWorkspace.shared.open(Paths.corrections) }
                    Button("Delete corrected dictations…", role: .destructive) { confirmDelete = true }.disabled(dict.events.isEmpty)
                }
            } header: { Text("Learning") } footer: {
                Text("Corrected dictations are kept with their audio beyond the history period: examples for fine-tuning and the true references of the accuracy check (murmur-cli corrections eval / export).")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Dictionary")
        .confirmationDialog("Delete \(dict.events.count) corrected dictations and their audio?", isPresented: $confirmDelete) {
            Button("Delete", role: .destructive) { dict.deleteEvents() }
        } message: { Text("The learned words stay.") }
    }
}
