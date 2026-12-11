import Foundation
import ImageIO
import MurmurCore

// Headless checks of the macOS pipeline:
//   murmur-cli selftest <repo>/prompts          ctx v2 + full-prompt goldens (byte-exact) and guard contract cases
//   murmur-cli guard < cases.jsonl              {"transcript","output","ctx"} -> {"text","action","reason"} per line
//   murmur-cli render <input.json> [template]   full prompt for a golden-style input
//   murmur-cli transcribe <audio> [lang]        whisper.cpp with the selected / default model
//   murmur-cli clean "<transcript>" [ctx.json]  LLM cleanup + guard
//   murmur-cli pipeline <audio> [lang]          transcribe + clean, with timings
//   murmur-cli ocr <image>                      Vision OCR lines
//   murmur-cli models                           catalog with install state
//   murmur-cli corrections diff "<inserted>" "<corrected>"   what a correction teaches (kinds, rules)
//   murmur-cli corrections add <history item.json> "<corrected>"   correct a dictation as the app does (rules + example)
//   murmur-cli corrections apply "<text>"       the learned rules on a text
//   murmur-cli corrections rules                the learned rules (dictionary.json)
//   murmur-cli corrections prompt "<vocabulary>"   the speech model's initial prompt with the learned terms
//   murmur-cli corrections eval [--asr]         leave-one-out WER over the corrected dictations
//   murmur-cli corrections export <dir>         fine-tuning data: asr.jsonl (audio, text) + cleanup.jsonl (SFT rows)

let args = CommandLine.arguments
func fail(_ s: String) -> Never { FileHandle.standardError.write((s + "\n").data(using: .utf8)!); exit(1) }
func out(_ s: String) { print(s) }

func installed(_ kind: String) -> ModelEntry? {
    let env = ProcessInfo.processInfo.environment[kind == "asr" ? "MURMUR_ASR" : "MURMUR_LLM"]
    let cat = Resources.catalog
    if let env, let m = cat.model(env) { return m }
    let def = kind == "asr" ? cat.defaultASR : cat.defaultLLM
    if def.isInstalled { return def }
    return (kind == "asr" ? cat.asr : cat.llm).first { $0.isInstalled }
}

func loadInput(_ path: String) -> (CtxV2, String) {
    guard let d = FileManager.default.contents(atPath: path),
          let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
          let c = j["context"], let t = j["transcript"] as? String else { fail("bad input \(path)") }
    let ctx = try! JSONDecoder().decode(CtxV2.self, from: JSONSerialization.data(withJSONObject: c))
    return (ctx, t)
}

func selftest(_ prompts: String) -> Int32 {
    var failed = 0, passed = 0
    let ex = URL(fileURLWithPath: prompts).appendingPathComponent("examples")
    let files = (try? FileManager.default.contentsOfDirectory(atPath: ex.path)) ?? []
    for f in files.sorted() where f.hasPrefix("ctxv2_") && f.hasSuffix(".input.json") {
        let stem = String(f.dropLast(".input.json".count))
        let (ctx, tr) = loadInput(ex.appendingPathComponent(f).path)
        let checks: [(String, String)] = [
            ("\(stem).context.txt", PromptRenderer.renderContext(ctx)),
        ] + ["qwen3.5", "lfm3"].map { tpl in
            let sys = PromptRenderer.systemPrompt(base: Resources.systemPrompt("default.v1"), preferences: nil, preferencesBlock: "")
            let user = PromptRenderer.userMessage(ctx, transcript: tr, tones: Resources.tones)
            return ("\(stem).\(tpl).default.v1.txt", PromptRenderer.chat(system: sys, user: user, template: tpl))
        }
        for (name, got) in checks {
            let want = (try? String(contentsOf: ex.appendingPathComponent(name), encoding: .utf8)) ?? "<missing>"
            if got == want { passed += 1 } else {
                failed += 1
                out("FAIL golden \(name)")
                let g = got.split(separator: "\n", omittingEmptySubsequences: false), w = want.split(separator: "\n", omittingEmptySubsequences: false)
                for i in 0..<max(g.count, w.count) where (i < g.count ? g[i] : "") != (i < w.count ? w[i] : "") {
                    out("  line \(i + 1)\n    want: \(i < w.count ? w[i] : "<eof>")\n    got:  \(i < g.count ? g[i] : "<eof>")")
                    break
                }
            }
        }
    }
    // guard contract (a subset of prompts/tests/test_guard.py, same expectations)
    let ctxChat = CtxV2(app: .init(label: "Telegram", category: "messaging"), field: .init(kind: "message"),
                        screen: .init(size: [1080, 2520], lines: [.init(text: "Тимур Галиев", conf: 0.9, box: [0, 0, 300, 40]),
                                                                  .init(text: "Тимофей Гальцев", conf: 0.9, box: [0, 60, 300, 100])]))
    let cases: [(String, String, CtxV2?, OutputGuard.Action, String)] = [
        ("эээ ну", "Ну.", nil, .empty, "filler_only"),
        ("Субтитры сделал DimaTorzok", "x", nil, .empty, "asr_hallucination"),
        ("ну короче давай созвонимся завтра в три", "Давай созвонимся завтра в 3.", nil, .accept, "ok"),
        ("давай созвонимся завтра", "<think>x</think>Давай созвонимся завтра.", nil, .accept, "repaired"),
        ("давай созвонимся завтра", "«Давай созвонимся завтра.»", nil, .accept, "repaired"),
        ("давай созвонимся завтра", "", nil, .fallback, "R1_empty"),
        ("давай созвонимся завтра", "<transcript>Давай</transcript>", nil, .fallback, "R2_leaked_tags"),
        ("давай созвонимся завтра", "Конечно! Давай созвонимся завтра.", nil, .fallback, "R3_preamble"),
        ("напиши маме что я задержусь на полчаса", "Write to mom that I will be half an hour late.", nil, .fallback, "R5_script"),
        ("купи молоко и хлеб", "Купи молоко и хлеб. Также не забудь оплатить интернет, позвонить бабушке и забрать посылку.", nil, .fallback, "R4_length"),
        ("тимур галеев уже дал доступ", "Тимур Галиев уже дал доступ.", ctxChat, .accept, "ok"),
        ("тимур галеев уже дал доступ", "Тимофей Гальцев уже дал доступ.", ctxChat, .fallback, "R7_distractor"),
        ("я запушил фикс в гитхаб", "Я запушил фикс в GitHub.", nil, .accept, "ok"),
    ]
    for (t, o, c, act, reason) in cases {
        let v = OutputGuard.guardOutput(transcript: t, output: o, ctx: c)
        if v.action == act && v.reason == reason { passed += 1 } else {
            failed += 1
            out("FAIL guard \(t) | \(o) -> \(v.action.rawValue)/\(v.reason), want \(act.rawValue)/\(reason)")
        }
    }
    // ctx v2 user.dictionary: same text as prompts/render.py render_context_v2 (no shared golden: the Android
    // RoundTripTest decodes every examples/ctxv2_* file and has no dictionary yet).
    var dctx = CtxV2(app: .init(label: "Slack", category: "work_chat"), field: .init(kind: "message"), language: .init(asr: "ru"),
                     privacy: .init(level: "app_only", reason: "user_setting"))
    dctx.user = .init(dictionary: CtxV2.User.entries("Triton,  triton ;нейроранкер\nCatBoost."))
    let dwant = "<context>\nApp: Slack — message field\nDictation language: Russian\nUser's dictionary: Triton; нейроранкер; CatBoost\n</context>"
    if PromptRenderer.renderContext(dctx) == dwant { passed += 1 } else { failed += 1; out("FAIL dictionary render:\n\(PromptRenderer.renderContext(dctx))") }
    let dv = OutputGuard.guardOutput(transcript: "проверь статус в тритоне и орсид", output: "Проверь статус в Triton и ORCID.",
                                     ctx: { var c = dctx; c.user = .init(dictionary: ["Triton", "ORCID"]); return c }())
    if dv.action == .accept { passed += 1 } else { failed += 1; out("FAIL dictionary guard: \(dv.action.rawValue)/\(dv.reason)") }
    let (cp, cf) = correctionsSelftest()
    passed += cp; failed += cf
    out("selftest: \(passed) passed, \(failed) failed")
    return failed == 0 ? 0 : 1
}

/// Learning from corrections (Corrections.swift), with a fixed word list instead of the system dictionary.
func correctionsSelftest() -> (Int, Int) {
    var passed = 0, failed = 0
    func check(_ name: String, _ got: String, _ want: String) {
        if got == want { passed += 1 } else { failed += 1; out("FAIL corrections \(name)\n  want: \(want)\n  got:  \(got)") }
    }
    let words: Set<String> = ["я", "запустил", "на", "у", "нас", "упал", "маржа", "маржу", "процентов", "сделал", "реализовал", "это",
                              "можно", "посмотреть", "зашёл", "в", "сервис", "по", "этому", "поэтому", "поводу", "тритоне", "делал",
                              "все", "всё", "готово", "factor", "service", "и", "много", "раннер", "фактор", "напиши", "вообще", "ну"]
    let lex = Lexicon { w, _ in words.contains(w.lowercased()) }
    func show(_ a: String, _ b: String) -> String {
        Corrections.diff(original: a, corrected: b, lexicon: lex).map { "\($0.from)>\($0.to):\($0.kind.rawValue)/\($0.action.rawValue)" }.joined(separator: " | ")
    }
    check("misheard terms", show("я запустил кат буст на тритоне", "Я запустил CatBoost на Triton."),
          "я>Я:casing/none | кат буст>CatBoost:misheard/replace | тритоне>Triton:misheard/replace")
    check("non-word source", show("у нас ранер упал", "у нас ранкер упал"), "ранер>ранкер:misheard/replace")
    check("word form", show("маржа 30 процентов", "маржу 30 процентов"), "маржа>маржу:form/none")
    check("rewording", show("я сделал это", "я реализовал это"), "сделал>реализовал:wording/none")
    check("ordinary words that sound alike", show("я делал это", "я сделал это"), "делал>сделал:misheard/none")
    check("sentence capital", show("можно посмотреть. все готово", "Можно посмотреть. Всё готово"), "можно>Можно:casing/none | все>Всё:casing/none")
    check("capital inside a sentence", show("я запустил catboost", "я запустил CatBoost"), "catboost>CatBoost:spelling/replace")
    check("joined words", show("аб тест и нейро ранкер", "АБ-тест и нейроранкер"), "аб тест>АБ-тест:spelling/replace | нейро ранкер>нейроранкер:spelling/replace")
    check("ordinary joined words", show("по этому я", "поэтому я"), "по этому>поэтому:spelling/none")
    check("word inside a name", show("зашёл в Factor сервис", "зашёл в Factor Service"), "Factor сервис>Factor Service:misheard/replace")
    check("two words of one name", show("зашёл в фактор сервис", "зашёл в Factor Service"), "фактор сервис>Factor Service:misheard/replace")
    check("acronym heard as letters", show("это эм эл", "это ML"), "эм эл>ML:wording/hint")
    check("dropped filler", show("Ну вообще как тебе идея", "Вообще, как тебе идея?"), "Ну>:delete/none | вообще>Вообще:casing/none")
    check("name in a phrase", show("напиши тимуру галееву", "напиши Тимуру Галиеву"), "тимуру>Тимуру:spelling/replace | галееву>Галиеву:misheard/replace")
    check("name with a filler word", show("зашёл в фактор сервис и дженкинс", "зашёл в Factor Service и Jenkins"),
          "фактор сервис>Factor Service:misheard/replace | дженкинс>Jenkins:misheard/replace")
    check("latin name", show("посмотри Twinbee", "посмотри Twinby"), "Twinbee>Twinby:misheard/replace")
    check("moved word", show("сделаю сегодня вечером", "сделаю завтра утром, а не сегодня").contains("сегодня>сегодня") ? "bad" : "ok", "ok")

    var rules: [CorrectionRule] = []
    for (a, b) in [("кат буст на тритоне", "CatBoost на Triton"), ("ранер упал", "ранкер упал"), ("тимур галеев", "Тимур Галиев")] {
        _ = Corrections.learn(Corrections.diff(original: a, corrected: b, lexicon: lex), into: &rules, source: "edit")
    }
    check("rules learned", rules.map { "\($0.from)>\($0.to)" }.joined(separator: " | "),
          "кат буст>CatBoost | тритоне>Triton | ранер>ранкер | галеев>Галиев")
    let ap = Corrections.apply(rules, to: "Ранеров много, кат-буст в тритоне, катбуст у Тритона. Спроси Тимура Галеева про ранер.")
    check("rules applied", ap.text, "Ранкеров много, CatBoost в Triton, CatBoost у Triton. Спроси Тимура Галиева про ранкер.")
    check("rules untouched text", Corrections.apply(rules, to: "Тритоновый ранерный катбустер").text, "Тритоновый ранерный катбустер")
    check("whisper prompt", Corrections.whisperPrompt(vocabulary: "Triton, Jenkins", rules: rules), "Triton, Jenkins, Галиев, ранкер, CatBoost")  // most recent first
    check("whisper prompt without repeats", Corrections.whisperPrompt(vocabulary: "Нейроранкер, статус Ready", rules: [
        CorrectionRule(from: "nira ranker", to: "нейроранкера"), CorrectionRule(from: "рейде", to: "Ready"), CorrectionRule(from: "тритоне", to: "Triton")]),
          "Нейроранкер, статус Ready, Triton")
    // The user changes a rule's output back: the rule becomes a hint.
    var r2 = [CorrectionRule(from: "раннер", to: "ранкер")]
    let applied = Corrections.apply(r2, to: "упал раннер на CI")
    let back = Corrections.learn(Corrections.diff(original: applied.text, corrected: "упал раннер на CI", lexicon: lex), into: &r2,
                                 source: "edit", appliedIDs: applied.applied.map(\.id))
    check("revert demotes", "\(applied.text) | \(back.demoted.count) | \(r2.count) | \(r2[0].replace)", "упал ранкер на CI | 1 | 1 | false")
    check("hint rule does not replace", Corrections.apply(r2, to: "упал раннер").text, "упал раннер")
    let loc = Corrections.locate("привет мир как дела", in: "Ранее было так. Привет, мирр, как дела? И ещё что-то дописал")
    check("locate in field", "\(loc?.segment ?? "nil") | \(loc?.cost ?? -1)", "Привет, мирр, как дела? | 1")
    check("locate missing", "\(Corrections.locate("совсем другой текст", in: "ничего общего тут нет") == nil)", "true")
    let we = Corrections.wordErrors(ref: "Я запустил CatBoost, всё ок", hyp: "я запустил кат буст все ок")
    check("word errors", "\(we.errors)/\(we.words)", "2/5")
    return (passed, failed)
}

func runAsync(_ body: @escaping @Sendable () async -> Int32) -> Never {
    var code: Int32 = 0
    let sem = DispatchSemaphore(value: 0)
    Task { code = await body(); sem.signal() }
    sem.wait()
    exit(code)
}

guard args.count >= 2 else { fail("usage: murmur-cli selftest|guard|render|transcribe|clean|pipeline|ocr|models|corrections …") }

switch args[1] {
case "selftest":
    exit(selftest(args.count > 2 ? args[2] : "../prompts"))

case "guard":
    while let line = readLine(strippingNewline: true) {
        guard let j = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
        var ctx: CtxV2?
        if let c = j["ctx"], !(c is NSNull) { ctx = try? JSONDecoder().decode(CtxV2.self, from: JSONSerialization.data(withJSONObject: c)) }
        let v = OutputGuard.guardOutput(transcript: j["transcript"] as? String ?? "", output: j["output"] as? String ?? "", ctx: ctx)
        let o: [String: String] = ["text": v.text, "action": v.action.rawValue, "reason": v.reason]
        out(String(decoding: try! JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]), as: UTF8.self))
    }

case "render":
    let (ctx, tr) = loadInput(args[2])
    let sys = PromptRenderer.systemPrompt(base: Resources.systemPrompt("default.v1"), preferences: nil, preferencesBlock: "")
    print(PromptRenderer.chat(system: sys, user: PromptRenderer.userMessage(ctx, transcript: tr, tones: Resources.tones),
                              template: args.count > 3 ? args[3] : "qwen3.5"), terminator: "")

case "models":
    for m in Resources.catalog.models {
        out("\(m.isInstalled ? "✓" : " ") \(m.kind.padding(toLength: 4, withPad: " ", startingAt: 0)) \(m.id.padding(toLength: 34, withPad: " ", startingAt: 0)) \(m.totalBytes >> 20) MB  \(m.isDefault ? "default" : "")")
    }

case "ocr":
    guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: args[2]) as CFURL, nil),
          let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { fail("cannot read image") }
    for l in try ScreenOCR.recognize(img) { out("\(l.box!) \(l.conf!) \(l.text)") }

case "transcribe", "pipeline":
    guard let asr = installed("asr") else { fail("no speech model installed (see `murmur-cli models`)") }
    let samples = try WAV.read(URL(fileURLWithPath: args[2]))
    let lang = args.count > 3 ? args[3] : "auto"
    let pipeline = args[1] == "pipeline"
    runAsync {
        let w = WhisperEngine()
        do {
            let r = try w.transcribe(samples, modelPath: asr.mainFile.path, language: lang)
            out("asr[\(asr.id)] \(String(format: "%.2f", r.seconds))s audio=\(String(format: "%.1f", Double(samples.count) / 16000))s lang=\(r.language): \(r.text)")
            guard pipeline else { return 0 }
            let llm = installed("llm")
            var cfg = CleanupConfig(model: llm)
            cfg.preferences = nil
            let server = LlamaServer()
            let ctx = CtxV2(app: .init(label: "Notes", category: "notes"), field: .init(kind: "note"), language: .init(asr: r.language))
            let c = await Cleaner.run(transcript: r.text, ctx: ctx, config: cfg, llm: server)
            out("llm[\(llm?.id ?? "none")] \(String(format: "%.2f", c.llmSeconds))s \(c.action)/\(c.reason): \(c.text)")
            server.stop()
            return 0
        } catch { out("error: \(error.localizedDescription)"); return 1 }
    }

case "clean":
    let tr = args[2]
    let ctx: CtxV2? = {
        guard args.count > 3, let d = FileManager.default.contents(atPath: args[3]) else { return nil }
        if let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any], let c = j["context"] {
            return try? JSONDecoder().decode(CtxV2.self, from: JSONSerialization.data(withJSONObject: c))
        }
        return try? JSONDecoder().decode(CtxV2.self, from: d)
    }()
    let llm = installed("llm")
    runAsync {
        let server = LlamaServer()
        let first = await Cleaner.run(transcript: tr, ctx: ctx, config: CleanupConfig(model: llm), llm: server)
        out("cold \(String(format: "%.2f", first.llmSeconds))s \(first.action)/\(first.reason) [\(first.promptTokens) prompt tok, \(first.predictedTokens) out tok]: \(first.text)")
        let warm = await Cleaner.run(transcript: tr, ctx: ctx, config: CleanupConfig(model: llm), llm: server)
        out("warm \(String(format: "%.2f", warm.llmSeconds))s \(warm.action)/\(warm.reason)")
        if first.action != "accept" { out("raw: \(first.rawOutput ?? "")") }
        server.stop()
        return 0
    }

case "asr-batch":
    // asr-batch <ggml model> <lang|auto> <initial prompt or ""> <file with one WAV path per line> -> JSONL on stdout.
    // Same WhisperEngine and decoding parameters as the app.
    guard args.count >= 6 else { fail("usage: murmur-cli asr-batch <model.bin> <lang> <prompt> <wavs.txt>") }
    let wavs = (try String(contentsOfFile: args[5], encoding: .utf8)).split(separator: "\n").map(String.init).filter { !$0.isEmpty }
    let w = WhisperEngine()
    for path in wavs {
        do {
            let samples = try WAV.read(URL(fileURLWithPath: path))
            let r = try w.transcribe(samples, modelPath: args[2], language: args[3], prompt: args[4].isEmpty ? nil : args[4])
            let o: [String: Any] = ["file": path, "text": r.text, "language": r.language, "seconds": r.seconds]
            out(String(decoding: try JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]), as: UTF8.self))
        } catch { out(#"{"file":"\#(path)","error":"\#(error.localizedDescription)"}"#) }
    }

case "speech-gate":
    // speech-gate <file with one WAV path per line>: seconds above SpeechGate.thresholdDB and the gate's decision.
    for path in (try String(contentsOfFile: args[2], encoding: .utf8)).split(separator: "\n").map(String.init) where !path.isEmpty {
        let samples = try WAV.read(URL(fileURLWithPath: path))
        out("\(String(format: "%.2f", SpeechGate.speechSeconds(samples)))\t\(SpeechGate.hasSpeech(samples) ? "speech" : "silent")\t\(path)")
    }

case "clean-batch":
    // clean-batch <model id under models/> <template> <in.jsonl> -> JSONL on stdout.
    // In: {id, transcript, appName, bundleID, category, language, terms?}. The context is built as ContextCapture does
    // (no field text or screen OCR: the history keeps neither); `terms` is the Settings vocabulary (user.dictionary).
    guard args.count >= 5 else { fail("usage: murmur-cli clean-batch <model id> <template> <in.jsonl>") }
    let entry: [String: Any] = ["id": args[2], "kind": "llm", "displayName": args[2], "publisher": "", "params": 0,
                                "languages": "", "license": "", "description": "", "runtime": "llama.cpp", "default": false,
                                "template": args[3], "promptProfile": "default.v1",
                                "files": [["name": "model.gguf", "url": "https://localhost/", "bytes": 0, "sha256": ""]]]
    let model = try! JSONDecoder().decode(ModelEntry.self, from: JSONSerialization.data(withJSONObject: entry))
    guard model.isInstalled else { fail("not installed: \(model.mainFile.path)") }
    let rows = (try String(contentsOfFile: args[4], encoding: .utf8)).split(separator: "\n").compactMap {
        try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
    }
    runAsync {
        let server = LlamaServer()
        let cfg = CleanupConfig(model: model)
        for j in rows {
            let cat = j["category"] as? String
            let kind: String = switch cat {
                case "messaging", "work_chat", "social": "message"
                case "email": "email_body"
                case "notes": "note"
                case "code": "code"
                default: "generic"
            }
            var ctx = CtxV2()
            ctx.app = .init(package: j["bundleID"] as? String, label: j["appName"] as? String, category: cat)
            ctx.field = .init(kind: kind)
            ctx.language = .init(asr: (j["language"] as? String).flatMap { $0.isEmpty ? nil : $0 })
            ctx.privacy = .init(level: "full")
            if let t = j["terms"] as? String, !t.isEmpty { ctx.user = .init(dictionary: CtxV2.User.entries(t)) }
            // MURMUR_PREFILL=1: read the prompt prefix first (untimed), as the app does while the user speaks.
            if ProcessInfo.processInfo.environment["MURMUR_PREFILL"] == "1" { await Cleaner.prefill(ctx: ctx, config: cfg, llm: server) }
            let c = await Cleaner.run(transcript: j["transcript"] as? String ?? "", ctx: ctx, config: cfg, llm: server)
            let o: [String: Any] = ["id": j["id"] ?? "", "text": c.text, "action": c.action, "reason": c.reason,
                                    "seconds": c.llmSeconds, "raw": c.rawOutput ?? "",
                                    "promptTokens": c.promptTokens, "predictedTokens": c.predictedTokens]
            out(String(decoding: try! JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]), as: UTF8.self))
        }
        server.stop()
        return 0
    }

case "corrections":
    guard args.count >= 3 else { fail("usage: murmur-cli corrections diff|apply|rules|eval|export …") }
    let rules = CorrectionFiles.loadRules()
    func auto(_ a: String, _ b: String) -> [CorrectionEdit] { Corrections.diff(original: a, corrected: b).filter { $0.action != .none } }
    func pct(_ e: Int, _ n: Int) -> String { String(format: "%.2f%%", 100 * Double(e) / Double(max(1, n))) }
    switch args[2] {
    case "diff":
        guard args.count >= 5 else { fail("usage: murmur-cli corrections diff \"<inserted>\" \"<corrected>\"") }
        for e in Corrections.diff(original: args[3], corrected: args[4]) {
            out("\(e.kind.rawValue.padding(toLength: 9, withPad: " ", startingAt: 0)) \(e.action.rawValue.padding(toLength: 8, withPad: " ", startingAt: 0)) \(String(format: "%.2f", e.similarity))  \(e.from.isEmpty ? "∅" : e.from) → \(e.to.isEmpty ? "∅" : e.to)")
        }
    case "add":
        // The scripted form of History → Correct: learn the ticked-by-default changes, keep the dictation and its audio.
        guard args.count >= 5, let d = FileManager.default.contents(atPath: args[3]),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let id = (j["id"] as? String).flatMap(UUID.init(uuidString:)), let text = j["text"] as? String else {
            fail("usage: murmur-cli corrections add <history item.json> \"<corrected>\"")
        }
        var all = rules
        let edits = auto(text, args[4])
        let learned = Corrections.learn(edits, into: &all, source: "edit")
        CorrectionFiles.saveRules(all)
        var e = CorrectionEvent(id: id, source: "history", transcript: j["transcript"] as? String ?? "", text: text, corrected: args[4])
        e.appName = j["appName"] as? String; e.bundleID = j["bundleID"] as? String; e.category = j["category"] as? String
        e.language = j["language"] as? String; e.asrModel = j["asrModel"] as? String; e.llmModel = j["llmModel"] as? String
        e.audioSeconds = j["audioSeconds"] as? Double ?? 0
        e.edits = edits
        let audio = (j["audioFile"] as? String).map { URL(fileURLWithPath: args[3]).deletingLastPathComponent().appendingPathComponent($0) }
        CorrectionFiles.save(e, audio: audio)
        out("learned: " + (learned.added.isEmpty ? "nothing" : learned.added.map { "\($0.from) → \($0.to)" }.joined(separator: ", ")))
    case "apply":
        let r = Corrections.apply(rules, to: args.count > 3 ? args[3] : "")
        out(r.text)
        for a in r.applied { out("  \(a.from) → \(a.to)") }
    case "prompt":
        // The speech model's initial prompt for a Settings vocabulary plus what was learned.
        out(Corrections.whisperPrompt(vocabulary: args.count > 3 ? args[3] : "", rules: rules))
    case "rules":
        for r in rules.sorted(by: { $0.lastSeen > $1.lastSeen }) {
            out("\(r.replace ? "replace" : "hint   ") ×\(r.count) applied \(r.applied)  \(r.from) → \(r.to)  [\(r.source)]")
        }
        out("\(rules.count) rules; Whisper prompt adds: \(Corrections.terms(rules).joined(separator: ", "))")
    case "eval":
        // Leave-one-out: each corrected dictation is scored with the rules learned from all the others, so the
        // number says what corrections do for text they have not seen. "own rules" is the upper bound.
        let events = CorrectionFiles.loadEvents()
        guard !events.isEmpty else { fail("no corrections yet in \(Paths.corrections.path)") }
        let asr = args.contains("--asr")
        let vocab = UserDefaults(suiteName: "app.murmur.mac")?.string(forKey: "vocabulary") ?? ""
        let engine = WhisperEngine()
        let model = asr ? installed("asr") : nil
        if asr && model == nil { fail("no speech model installed") }
        var base = 0, loo = 0, own = 0, n = 0, asrBase = 0, asrLoo = 0, asrN = 0, fired = 0
        var all: [CorrectionRule] = []
        for e in events { _ = Corrections.learn(auto(e.text, e.corrected), into: &all, source: "eval") }
        for e in events {
            var others: [CorrectionRule] = []
            for o in events where o.id != e.id { _ = Corrections.learn(auto(o.text, o.corrected), into: &others, source: "eval") }
            let w = Corrections.wordErrors(ref: e.corrected, hyp: e.text)
            let l = Corrections.apply(others, to: e.text)
            base += w.errors; n += w.words
            loo += Corrections.wordErrors(ref: e.corrected, hyp: l.text).errors
            own += Corrections.wordErrors(ref: e.corrected, hyp: Corrections.apply(all, to: e.text).text).errors
            fired += l.applied.isEmpty ? 0 : 1
            if let model, let url = e.audioURL, let samples = try? WAV.read(url) {
                let lang = e.language?.isEmpty == false ? e.language! : "auto"
                let plain = try engine.transcribe(samples, modelPath: model.mainFile.path, language: lang, prompt: vocab.isEmpty ? nil : vocab)
                let prompt = Corrections.whisperPrompt(vocabulary: vocab, rules: others)
                let taught = try engine.transcribe(samples, modelPath: model.mainFile.path, language: lang, prompt: prompt.isEmpty ? nil : prompt)
                asrBase += Corrections.wordErrors(ref: e.corrected, hyp: plain.text).errors
                asrLoo += Corrections.wordErrors(ref: e.corrected, hyp: Corrections.apply(others, to: taught.text).text).errors
                asrN += w.words
            }
        }
        out("\(events.count) corrected dictations, \(n) words, \(all.count) rules")
        out("as inserted              WER \(pct(base, n))  (\(base) errors)")
        out("+ rules from the others  WER \(pct(loo, n))  (\(loo) errors; rules fired on \(fired) dictations)")
        out("+ own rules too          WER \(pct(own, n))  (\(own) errors)")
        if asrN > 0 {
            out("re-transcribed, Settings vocabulary only           WER \(pct(asrBase, asrN))  (\(asrBase) errors, \(asrN) words)")
            out("re-transcribed, + terms and rules from the others  WER \(pct(asrLoo, asrN))  (\(asrLoo) errors)")
        }
    case "export":
        guard args.count >= 4 else { fail("usage: murmur-cli corrections export <dir>") }
        let dir = URL(fileURLWithPath: args[3])
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        func line(_ o: [String: Any]) -> String { String(decoding: try! JSONSerialization.data(withJSONObject: o, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self) }
        var asr: [String] = [], sft: [String] = []
        for e in CorrectionFiles.loadEvents() {
            if let a = e.audioURL {
                asr.append(line(["id": e.id.uuidString, "audio": a.path, "text": e.corrected, "hyp": e.transcript,
                                 "language": e.language ?? "", "seconds": e.audioSeconds]))
            }
            // The row format of ml/data (ml/train/render_data.py): transcript -> target under a ctx v2 context.
            sft.append(line(["id": "corr-\(e.id.uuidString.lowercased())", "lang": e.language ?? "", "category": e.category ?? "default",
                             "source": "user_correction", "split": "train", "transcript": e.transcript, "target": e.corrected,
                             "ctx": ["v": 2, "app": ["package": e.bundleID ?? "", "label": e.appName ?? "", "category": e.category ?? "default"],
                                     "language": ["asr": e.language ?? ""], "privacy": ["level": "app_only", "reason": "user_setting"]],
                             "meta": ["origin": e.source, "asr_model": e.asrModel ?? "", "inserted": e.text]]))
        }
        try (asr.joined(separator: "\n") + "\n").write(to: dir.appendingPathComponent("asr.jsonl"), atomically: true, encoding: .utf8)
        try (sft.joined(separator: "\n") + "\n").write(to: dir.appendingPathComponent("cleanup.jsonl"), atomically: true, encoding: .utf8)
        out("\(asr.count) rows with audio -> \(dir.appendingPathComponent("asr.jsonl").path)\n\(sft.count) rows -> \(dir.appendingPathComponent("cleanup.jsonl").path)")
    default:
        fail("unknown corrections command \(args[2])")
    }

default:
    fail("unknown command \(args[1])")
}
