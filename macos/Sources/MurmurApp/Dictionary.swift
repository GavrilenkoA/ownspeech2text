import Foundation
import MurmurCore

/// What Murmur learned from the user's corrections (MurmurCore/Corrections.swift): the rules in dictionary.json and
/// the corrected dictations in corrections/. Every dictation reads `rules`; every correction goes through `correct`.
@MainActor
final class DictionaryStore: ObservableObject {
    static let shared = DictionaryStore()
    @Published private(set) var rules: [CorrectionRule]
    @Published private(set) var events: [CorrectionEvent]

    private init() {
        rules = CorrectionFiles.loadRules()
        events = CorrectionFiles.loadEvents()
    }

    private func save() { CorrectionFiles.saveRules(rules) }

    /// The user corrected `item` to `corrected`; `edits` are the changes to remember (action != .none).
    /// Updates the rules, keeps the dictation with its audio as a training example, marks the history item.
    @discardableResult
    func correct(_ item: HistoryItem, to corrected: String, edits: [CorrectionEdit], source: String) -> Corrections.Learned {
        let chosen = edits.filter { $0.action != .none }
        // Correcting the same dictation again must not count its changes twice.
        let before = events.first { $0.id == item.id }?.edits ?? []
        let known = Set(before.map(\.id))
        let learned = Corrections.learn(chosen.filter { !known.contains($0.id) }, into: &rules,
                                        source: source == "field" ? "field" : "edit", appliedIDs: item.autoFixIDs)
        save()

        var e = CorrectionEvent(id: item.id, source: source, transcript: item.transcript, text: item.text, corrected: corrected)
        e.appName = item.appName; e.bundleID = item.bundleID; e.category = item.category; e.language = item.language
        e.asrModel = item.asrModel; e.llmModel = item.llmModel; e.audioSeconds = item.audioSeconds
        e.edits = before + chosen.filter { !known.contains($0.id) }
        CorrectionFiles.save(e, audio: item.audioURL)
        events = CorrectionFiles.loadEvents()

        if HistoryStore.shared.items.contains(where: { $0.id == item.id }) {
            var it = item
            it.corrected = corrected
            it.correctedAt = Date()
            HistoryStore.shared.update(it)
        }
        CorrectionFiles.log("corrected [\(source)] \(item.id): learned \(learned.added.map { "\($0.from) → \($0.to)" }), demoted \(learned.demoted.map(\.from))")
        return learned
    }

    /// A rule typed by the user. An empty `from` is just a term for the vocabulary.
    func add(from: String, to: String, replace: Bool) {
        let f = from.trimmingCharacters(in: .whitespacesAndNewlines), t = to.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        if f.isEmpty {
            let s = Settings.shared
            if !CtxV2.User.entries(s.vocabulary).contains(where: { $0.caseInsensitiveCompare(t) == .orderedSame }) {
                s.vocabulary += (s.vocabulary.trimmingCharacters(in: .whitespaces).isEmpty ? "" : ", ") + t
            }
            return
        }
        let e = CorrectionEdit(from: f, to: t, kind: .misheard, similarity: 1, action: replace ? .replace : .hint)
        _ = Corrections.learn([e], into: &rules, source: "manual")
        save()
    }

    func setReplace(_ id: String, _ on: Bool) {
        guard let i = rules.firstIndex(where: { $0.id == id }) else { return }
        rules[i].replace = on
        save()
    }

    func remove(_ id: String) {
        rules.removeAll { $0.id == id }
        save()
    }

    func noteApplied(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        for i in rules.indices where ids.contains(rules[i].id) { rules[i].applied += 1 }
        save()
    }

    func deleteEvents() {
        events.forEach { CorrectionFiles.delete($0.id) }
        events = []
    }
}
