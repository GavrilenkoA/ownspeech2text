import AppKit
import ApplicationServices
import MurmurCore

/// Learns from what the user does to a dictation after it was pasted: they fix a misheard word right in the field,
/// Murmur reads the field again (Accessibility), finds the dictation in it and learns the fix. No extra step.
///
/// The field is read about every 1.5 s for up to three minutes, until the next dictation, or until the dictation is
/// gone from the field (sent, deleted). Only changes that are corrections of misheard words are learned
/// (`CorrectionEdit.action`); rewording, deletions and whatever is typed around the dictation are ignored. Nothing is
/// read in password fields, password managers, or when the context level in Settings is not "full". Fields that do
/// not give their text (some web inputs) are noted in logs/corrections.log and left alone: History and the quick
/// panel (double-tap the hotkey) work everywhere.
@MainActor
final class EditWatcher {
    static let shared = EditWatcher()

    private struct AX: @unchecked Sendable { let el: AXUIElement }

    private final class Session: @unchecked Sendable {   // touched on the main actor only
        let item: HistoryItem
        let ax: AX
        let app: String
        let started = Date()
        var field: String?       // the last text of the field that still held the dictation
        var segment: String?     // the dictation as it stands there
        var pasted: String?      // ... as it stood right after the paste: what differs from it is the user's edit
        var saved: String?       // ... as last learned from
        var cost = 0             // words changed
        var changedAt: Date?     // an edit not learned yet
        var misses = 0
        init(item: HistoryItem, ax: AX, app: String) { self.item = item; self.ax = ax; self.app = app }
    }

    private var session: Session?
    private var timer: Timer?
    private let queue = DispatchQueue(label: "murmur.editwatcher", qos: .utility)
    static let interval = 1.5, settle = 4.0, limit = 180.0

    func watch(_ item: HistoryItem, element: AXUIElement?, app: String?) {
        finish("next dictation")
        let s = Settings.shared
        guard s.learnFromEdits, s.contextLevel == "full", let element, !item.text.isEmpty else { return }
        session = Session(item: item, ax: AX(el: element), app: app ?? "?")
        timer = Timer.scheduledTimer(withTimeInterval: Self.interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    /// Read the field one last time, learn what is there, stop watching.
    func finish(_ reason: String) {
        guard let s = session else { return }
        session = nil
        timer?.invalidate(); timer = nil
        read(s) { [weak self] value in
            if let value { self?.take(value, s) }
            self?.commit(s)
        }
    }

    private nonisolated static func value(_ ax: AX) -> (String?, String?) {
        AXUIElementSetMessagingTimeout(ax.el, 0.3)
        var v: CFTypeRef?, r: CFTypeRef?
        AXUIElementCopyAttributeValue(ax.el, kAXRoleAttribute as CFString, &r)
        guard AXUIElementCopyAttributeValue(ax.el, kAXValueAttribute as CFString, &v) == .success else { return (nil, r as? String) }
        return (v as? String, r as? String)
    }

    private func read(_ s: Session, then: @escaping @MainActor (String?) -> Void) {
        let ax = s.ax
        queue.async {
            let (value, role) = Self.value(ax)
            Task { @MainActor in
                if value == nil && s.field == nil && s.misses == 0 {
                    CorrectionFiles.log("watch \(s.app): the field gives no text (role \(role ?? "-"))")
                }
                then(value)
            }
        }
    }

    private func tick() {
        guard let s = session else { return }
        if Date().timeIntervalSince(s.started) > Self.limit { finish("time limit"); return }
        read(s) { [weak self] value in
            guard let self, self.session === s else { return }
            if let value, self.take(value, s) {
                s.misses = 0
                if let t = s.changedAt, Date().timeIntervalSince(t) >= Self.settle { self.commit(s) }
            } else {
                // No text, or the dictation is no longer in it: unreadable field, message sent, text deleted.
                s.misses += 1
                if s.misses >= 2 { self.stop(s) }
            }
        }
    }

    private func stop(_ s: Session) {
        commit(s)
        if session === s { session = nil; timer?.invalidate(); timer = nil }
    }

    /// Find the dictation in the field's text. False when it is not there.
    @discardableResult
    private func take(_ value: String, _ s: Session) -> Bool {
        if value == s.field { return true }
        guard let hit = Corrections.locate(s.item.text, in: value), Double(hit.cost) <= 0.5 * Double(hit.words) else {
            if s.field == nil && s.misses == 0 { CorrectionFiles.log("watch \(s.app): the pasted text is not in the field's value") }
            return false
        }
        if s.field == nil { CorrectionFiles.log("watch \(s.app): reading the field (\(hit.words) words)") }
        s.field = value
        if hit.segment != s.segment {
            if s.segment == nil { s.pasted = hit.segment } else { s.changedAt = Date() }
            s.segment = hit.segment
            s.cost = hit.cost
        }
        return true
    }

    private func commit(_ s: Session) {
        s.changedAt = nil
        guard let segment = s.segment, s.cost > 0, segment != s.pasted, segment != s.saved else { return }
        s.saved = segment
        let words = max(1, s.item.words)
        guard Double(s.cost) <= 0.4 * Double(words) else {
            CorrectionFiles.log("watch \(s.app): \(s.cost) of \(words) words changed, taken as a rewrite")
            return
        }
        let edits = Corrections.diff(original: s.item.text, corrected: segment).filter { $0.action != .none }
        guard !edits.isEmpty else { return }
        // The history item may have been corrected or re-run since: work on its current state.
        let item = HistoryStore.shared.items.first { $0.id == s.item.id } ?? s.item
        guard item.text == s.item.text else { return }
        let learned = DictionaryStore.shared.correct(item, to: segment, edits: edits, source: "field")
        if let first = learned.added.first {
            let more = learned.added.count > 1 ? " +\(learned.added.count - 1)" : ""
            Dictation.shared.notify("Learned: \(first.from) → \(first.to)\(more)")
        }
    }
}
