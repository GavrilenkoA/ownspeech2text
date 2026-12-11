# Murmur for macOS

On-device dictation for the Mac, adapted from the Android Murmur in this repository. Hold a key, speak, release:
Murmur transcribes the speech, cleans it up with a small local LLM (fillers, self-corrections, punctuation,
names spelled as they appear on screen, the tone of the app you are in) and pastes it into the focused field.
No network traffic except model downloads from Hugging Face.

## Use

| Action | Default key |
|---|---|
| Push-to-talk | hold **Right Option ⌥**, release to insert |
| Hands-free | tap Right Option, speak, tap again |
| Cancel | Esc |
| Correct the last dictation | double-tap the key (or fix the text right in the field) |

The key can be changed to Right Command or Fn in Settings. The menu bar icon (waveform) opens History, Dictionary,
Models and Settings; the pill at the bottom of the screen shows the level while recording and can be clicked to stop.

## Learning from your corrections

Fix a misheard word once and Murmur keeps it in mind. Three ways to correct, all feeding the same memory:

- **In the field**, right after the text is pasted: just edit it. Murmur reads the field again through Accessibility
  (`EditWatcher.swift`), finds the dictation in it and learns the fix; the pill says "Learned: тритоне → Triton".
- **Double-tap the hotkey**: a small window with the last dictation; ⌘↩ saves, the corrected text goes to the clipboard.
- **History → Correct…** for any earlier dictation.

`Corrections.diff` aligns the inserted text with the corrected one and classifies every change: *misheard*
("тритоне" → "Triton", "ранер" → "ранкер": sounds alike by the guard's phonetic key), *spelling* ("catboost" →
"CatBoost", "аб тест" → "АБ-тест"), *word form* ("маржа" → "маржу"), *rewording*, sentence capitals. Misheard and
spelling changes become a rule when the target is a term (another script, capitals, not in the system spelling
dictionary) or the source is not a word at all; fixes between ordinary words ("делал" → "сделал") depend on the
sentence and are not generalised. In History and the panel every change is listed with a tick that can be flipped.

A rule then works on every dictation (Dictionary tab: switch per rule, delete, add by hand):

1. its target joins the Settings vocabulary in Whisper's initial prompt (soft bias);
2. the heard form is replaced in the transcript and again in the final text, in any Russian case form ("катбустом"
   taught, "катбуста" fixed; "ранеров" → "ранкеров"), so it works with cleanup off and survives the cleanup model;
3. the target goes to the cleanup prompt as `User's dictionary`, and the guard allows it.

A replacement the user undoes switches itself to "hint only" (1 and 3). A common word fixed inside a name is learned
with the name ("Factor сервис" → "Factor Service"), never alone.

Every corrected dictation is also copied with its audio to `corrections/` in the data folder, outside the history
retention: the material for fine-tuning and the first references that were really checked by the user.

```bash
murmur-cli corrections diff "<inserted>" "<corrected>"   # what a correction teaches
murmur-cli corrections rules | apply "<text>" | prompt "<vocabulary>"
murmur-cli corrections eval [--asr]     # leave-one-out WER: each correction scored with rules from the others
murmur-cli corrections export <dir>     # asr.jsonl (audio, corrected text) + cleanup.jsonl (ml/data rows for SFT)
```

Measured on real dictations from the History (sandbox copy; one dictation per term corrected the way a user would:
катбустом → CatBoost, Тритоне → Triton, Фактор сервис → Factor Service, …; then 7 *other* dictations with those terms):

| Whisper's prompt | term right from Whisper | after the learned rules |
|---|---|---|
| none | 0 / 7 | 7 / 7 |
| only the terms learned from the 5 corrections | 5 / 7 | 6 / 7 (a new variant, "CutBoost", needs its own correction) |
| the hand-written Settings vocabulary | 7 / 7 | 7 / 7 |

Not measured yet: the effect over weeks of real use (`corrections eval` reports it once corrections accumulate), and
fine-tuning itself. The plan for it: Whisper LoRA on `asr.jsonl` and cleanup SFT on `cleanup.jsonl` (`ml/train`) once
there are a few hundred corrected dictations; until then rules and prompts carry the corrections.

## Build and run

Requirements: Apple Silicon, macOS 14+, Command Line Tools (Xcode not needed), Homebrew.

```bash
brew install whisper-cpp llama.cpp
cd macos
make signing-cert # once per Mac: local code-signing certificate, keeps permissions across rebuilds
make app          # build/Murmur.app (release; signed with that certificate, else ad-hoc)
make install      # copies it to /Applications
open /Applications/Murmur.app
```

On first launch the Setup page asks for Microphone, Accessibility (hotkey, reading the field, pasting) and,
optionally, Screen Recording (screen text for names and terms), and downloads the default models
(Whisper Large v3 Turbo Q5_0, 547 MB; Qwen3.5 9B Q4_K_M, 5.7 GB) into `~/Library/Application Support/Murmur/models`.

macOS keys the Accessibility grant to the app's code signature. Ad-hoc signed (no certificate), that is the code
hash, so every rebuild loses the grant while the switch in System Settings may still look on. Symptom: the pill says
"Copied · allow Accessibility to paste" and the text is only on the clipboard. `make signing-cert` creates a
self-signed "Murmur Local Signing" certificate in the login keychain once; `make app` then signs with it and the grant
(keyed to `app.murmur.mac` + that certificate) survives rebuilds. After switching certificates, or on an ad-hoc build:
`make regrant` (drops Murmur's stale entries and opens the pane), add Murmur again and restart it.

Insertion pastes into whatever has keyboard focus whenever Accessibility is granted. It does not try to decide
whether the focus is a text field: web and Electron inputs (Claude, Slack, Notion, browsers) do not report one,
and ⌘V on something that is not editable does nothing. The text is always left on the clipboard as well.

## How it maps to the Android app

| Android (docs/BRIEF.md) | macOS |
|---|---|
| Floating bubble | Global hotkey + non-activating HUD pill (never steals focus) |
| Speech: sherpa-onnx / NPU (Parakeet, GigaAM, Whisper…) | whisper.cpp in process, Metal (`WhisperEngine.swift`) |
| Cleanup: llama.cpp on the phone | `llama-server` child process on 127.0.0.1, started on demand, stopped when idle (`LlamaServer.swift`) |
| Accessibility tree of the target app | AXUIElement: app, field role, placeholder, text before the cursor, field frame (`ContextCapture.swift`) |
| Screenshot + PP-OCR | ScreenCaptureKit window capture + Vision OCR ru/en (`ScreenOCR.swift`), runs while you speak |
| Prompt: `prompts/render.py` (ctx v2, default.v1) | `PromptRenderer.swift`, byte-exact port, checked against `prompts/examples/ctxv2_*` goldens |
| Output guard: `prompts/guard.py` | `Guard.swift`, port of guard.v1.1, checked against `guard.py` on 6,341 cases |
| Insert via accessibility + clipboard | Pasteboard + synthetic ⌘V; the text also stays on the clipboard (optional restore) |
| History (1 week), Dashboard, Model hub with Benchmark, Settings | Same four screens in one window (SwiftUI) + Setup + Dictionary |
| — | Learning from corrections (`Corrections.swift`, `EditWatcher.swift`): rules, Whisper prompt, examples with audio |
| Model catalog (`core/catalog`) | `Resources/catalog.json`: the same pinned LLM GGUFs + whisper.cpp ggml models, sha256-verified |

Shared with the Android app without copies: `prompts/system/*.md` and `prompts/tones/tones.v1.json` are copied into
the resource bundle at build time (`make prompts`), so a prompt release lands in both apps.

Privacy rules carried over from ctx v2: password fields are never read and never reach the LLM; password managers
(1Password, Bitwarden, Keychain Access, Passwords) get app-only context; the user can lower the context level to
"app and field type" or "nothing" and switch screen OCR off.

## Layout

```
macos/
  Package.swift                 SwiftPM, builds with Command Line Tools only
  Makefile                      prompts / build / app / install / selftest / guard-diff
  Sources/CWhisper              module map for Homebrew whisper.cpp + ggml
  Sources/MurmurCore            engines and the prompt pipeline (no UI): Text, Context, PromptRenderer, Guard,
                                Catalog + downloader, WhisperEngine, LlamaServer, Audio, ScreenOCR, Cleaner,
                                Corrections (diff, rules, files)
  Sources/MurmurApp             menu bar app: hotkey, HUD, context capture, insertion, history, views,
                                Dictionary (store + tab), Correction (editor + quick panel), EditWatcher, DevTools
  Sources/murmur-cli            headless checks (see below)
  Support/Info.plist
  tools/guard_diff.py           Swift guard vs prompts/guard.py
```

## Verification

```bash
make selftest     # ctx v2 + full-prompt goldens (qwen3.5, lfm3) byte-exact, guard contract cases, corrections
open -n -g build/Murmur.app --args --ax-probe            # can Murmur read the focused field? -> logs/corrections.log
open -n -g build/Murmur.app --args --render-ui <dir>     # the correction screens as PNG, sample text
make guard-diff   # Swift guard vs prompts/guard.py on every ctx v2 eval row x 17 output perturbations
.build/release/murmur-cli pipeline speech.wav     # whisper + cleanup on a file, with timings
.build/release/murmur-cli clean "…" ../prompts/examples/ctxv2_chat_ru.input.json
.build/release/murmur-cli asr-batch <model.bin> auto "<vocabulary>" wavs.txt > asr.jsonl     # batch bench
MURMUR_PREFILL=1 .build/release/murmur-cli clean-batch qwen3.5-9b@q4_k_m qwen3.5 in.jsonl     # see tools/eval
```

Measured on this machine (M-series, 48 GB) with the default models:

| Check | Result |
|---|---|
| Golden prompts (2 inputs × context + qwen3.5 + lfm3) | 6/6 byte-exact; guard contract 13/13 |
| Guard differential vs guard.py | 6,341/6,341 identical |
| EN, 4.7 s audio | ASR 1.86 s cold (incl. model load); cleanup → "What's the best way to migrate our Postgres database to version 17?" |
| RU, 5.6 s audio | ASR 1.22 s cold; cleanup fixed «гитхап в слаг» → «GitHub в Slack» |
| Cleanup with screen context (golden chat) | 1.49 s cold, 0.23 s warm (prompt prefix cached); «галеев» → «Галиев» from the screen |

Not verified here (needs a person at the Mac): the hotkey, HUD, Accessibility reading and pasting in real apps,
Screen Recording capture, microphone capture in the app, the SwiftUI screens. Of the corrections: learning, rules and
the screens are checked (`selftest`, the table above, `--render-ui`); the Claude desktop input gives its text to
`--ax-probe`; a full pass of the in-field watcher and the double-tap panel with a real dictation is not.

### Accuracy on real dictations (`tools/eval`)

106 real Russian/English dictations from the History (ML engineering speech: Triton, CatBoost, Ready, PR…), each run
through every variant with the app's own code (`murmur-cli asr-batch` / `clean-batch`, `tools/eval/asr_sherpa.py`),
scored with `tools/eval/report.py` against references drafted from all hypotheses (not checked against the audio).
WER on words, so a wrong ending is an error; "clean" = against the text a good editor would produce.

| Pipeline | WER clean | mean s | median s |
|---|---|---|---|
| Turbo Q5 + Qwen3.5 2B (old default) | 12.3 % | 1.98 | 1.83 |
| Turbo Q5 + vocabulary, no cleanup | 10.3 % | 1.19 | 1.08 |
| Turbo Q5 + vocabulary + Qwen3.5 9B (prompt prefilled) | 10.7 % | 2.53 | 2.19 |
| GigaAM v3 (sherpa-onnx) + Qwen3.5 35B-A3B (prefilled) | 10.5 % | 1.20 | 0.96 |

Findings: Whisper Large v3 is not better than Turbo here, and quantisation hardly matters; the vocabulary as Whisper's
initial prompt removes ~10 % of ASR errors; the 2B cleanup made 23 dictations worse and 7 better (wrong person and
endings, "ранкер" → "раннер"), 9B with the vocabulary 16 worse and 24 better; speculative decoding (n-gram or a 0.8B
draft) gives < 10 % on the hybrid Qwen3.5; the prompt prefix (everything before the transcript) is read while the
user speaks (`Cleaner.prefill`), which halves the cleanup time with byte-identical output. Whisper costs ~1 s per
call whatever the length (a fitted `audio_ctx` breaks Turbo: 42 % WER), GigaAM 0.25 s but it cannot do English.

The vocabulary (Settings) goes to Whisper as the initial prompt and to the cleanup prompt as `User's dictionary`
(ctx v2 `user.dictionary`, prompts/render.py `dictionary_v2`); the guard allows new words from it. Recordings with
less than 0.25 s above -45 dBFS are not transcribed ("No speech"): Whisper invents "Thank you." on silence.

## Next steps

1. Streaming: transcribe closed segments during long dictations (whisper.cpp VAD) so the end-of-speech latency
   stays flat for minute-long recordings.
2. Parakeet TDT 0.6B v3 and GigaAM v3 through sherpa-onnx (the Android defaults for ru+en and ru), CoreML/ANE.
3. Murmur fine-tuned cleanup models (`finetuned.v1` prompt is already wired) once published.
4. Bundle `llama-server` and the whisper/ggml dylibs into the app and notarize, to drop the Homebrew dependency.
5. Prefix KV cache per model load (`llama-server` slot save/restore) as on the phone.
