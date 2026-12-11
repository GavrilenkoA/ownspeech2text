import AppKit
import ApplicationServices
import MurmurCore
import SwiftUI

/// Checks that need the app's own identity (permissions, SwiftUI), run through `open` and then quit:
///   open -n -g Murmur.app --args --ax-probe          can Murmur read the text of the field that has focus now?
///   open -n -g Murmur.app --args --render-ui <dir>   the correction screens as PNG files, with sample text
enum DevTools {
    /// EditWatcher learns from edits made in the field only where the field gives its text. Writes the app, the
    /// role and the length of the text, never the text, to logs/corrections.log.
    static func axProbe() -> Never {
        var line = "ax-probe: trusted=\(AXIsProcessTrusted())"
        if let app = NSWorkspace.shared.frontmostApplication {
            let el = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetAttributeValue(el, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            AXUIElementSetMessagingTimeout(el, 1)
            var f: CFTypeRef?, role: CFTypeRef?, value: CFTypeRef?
            let rc = AXUIElementCopyAttributeValue(el, kAXFocusedUIElementAttribute as CFString, &f)
            if rc == .success, let f, CFGetTypeID(f) == AXUIElementGetTypeID() {
                let fe = f as! AXUIElement
                AXUIElementCopyAttributeValue(fe, kAXRoleAttribute as CFString, &role)
                AXUIElementCopyAttributeValue(fe, kAXValueAttribute as CFString, &value)
            }
            line += " app=\(app.localizedName ?? "?") focus=\(rc.rawValue) role=\(role as? String ?? "-") text=\((value as? String).map { "\($0.count) chars" } ?? "unreadable")"
        }
        CorrectionFiles.log(line)
        exit(0)
    }

    @MainActor
    static func renderUI(to dir: String) -> Never {
        let out = URL(fileURLWithPath: dir)
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        var item = HistoryItem(appName: "Claude", bundleID: "com.anthropic.claudefordesktop", category: "default",
                               transcript: "проверь статус реди в тритоне и запусти шедоу на ранере, маржа там тридцать процентов",
                               text: "Проверь статус реди в тритоне и запусти шедоу на ранере, маржа там 30%.", action: "raw", reason: "llm_off")
        item.language = "ru"; item.asrModel = Settings.shared.asrModelID; item.audioSeconds = 6.2; item.asrSeconds = 1.1; item.totalSeconds = 1.2
        item.inserted = true
        item.autoFixes = ["катбустом → CatBoost"]
        var fixed = item
        fixed.corrected = "Проверь статус Ready в Triton и запусти Shadow на ранкере, маржу там 30%."

        func shot(_ name: String, _ size: NSSize, _ view: some View) {
            let host = NSHostingView(rootView: view
                .environmentObject(Settings.shared).environmentObject(HistoryStore.shared)
                .environmentObject(DictionaryStore.shared).environmentObject(ModelManager.shared).environmentObject(Dictation.shared))
            let win = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
            win.contentView = host
            host.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.6))
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
            host.cacheDisplay(in: host.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: out.appendingPathComponent(name + ".png"))
        }
        shot("dictionary", NSSize(width: 760, height: 700), DictionaryView())
        shot("correction", NSSize(width: 560, height: 320), CorrectionEditor(item: fixed, source: "panel") { _, _ in }.padding(16))
        shot("history", NSSize(width: 560, height: 680), HistoryDetail(item: fixed))
        exit(0)
    }
}
