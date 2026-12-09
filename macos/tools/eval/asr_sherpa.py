"""Offline transducer ASR (GigaAM v3, Parakeet TDT v3) through sherpa-onnx over a list of 16 kHz mono WAVs.

usage: python asr_sherpa.py <model dir with encoder*/decoder*/joiner*/tokens.txt> <wavs.txt> > out.jsonl
Prints one JSON line per file: {file, text, seconds}. Same output shape as `murmur-cli asr-batch`.
Long recordings are cut into <= 25 s windows at the quietest 100 ms frame near the end of each window
(the encoders are trained on short utterances; the Android app cuts in pauses the same way).
"""
import glob, json, os, sys, time, wave

import numpy as np
import sherpa_onnx


def pick(d, stem):
    return sorted(glob.glob(os.path.join(d, stem + "*.onnx")))[0]


def read(path):
    with wave.open(path) as w:
        assert w.getframerate() == 16000 and w.getnchannels() == 1, path
        a = np.frombuffer(w.readframes(w.getnframes()), dtype=np.int16 if w.getsampwidth() == 2 else np.float32)
    return a.astype(np.float32) / 32768.0 if a.dtype == np.int16 else a


def windows(a, sr=16000, max_s=25.0, search_s=6.0):
    out, start = [], 0
    while len(a) - start > max_s * sr:
        lo, hi = start + int((max_s - search_s) * sr), start + int(max_s * sr)
        frames = a[lo:hi][: (hi - lo) // 1600 * 1600].reshape(-1, 1600)
        cut = lo + int(np.argmin((frames ** 2).mean(axis=1))) * 1600 + 800
        out.append(a[start:cut]); start = cut
    out.append(a[start:])
    return out


def main():
    d, lst = sys.argv[1], sys.argv[2]
    rec = sherpa_onnx.OfflineRecognizer.from_transducer(
        encoder=pick(d, "encoder"), decoder=pick(d, "decoder"), joiner=pick(d, "joiner"),
        tokens=os.path.join(d, "tokens.txt"), num_threads=8, decoding_method="greedy_search",
        model_type="nemo_transducer")
    for path in [l.strip() for l in open(lst) if l.strip()]:
        t = time.time()
        parts = []
        for w in windows(read(path)):
            s = rec.create_stream(); s.accept_waveform(16000, w); rec.decode_stream(s)
            parts.append(s.result.text.strip())
        print(json.dumps({"file": path, "text": " ".join(p for p in parts if p), "seconds": time.time() - t},
                         ensure_ascii=False), flush=True)


if __name__ == "__main__":
    main()
