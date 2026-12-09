"""Side-by-side accuracy report for speech and cleanup variants over the dictation history.

usage: python report.py <eval dir> > report.html      (also prints a summary table to stderr)

<eval dir> holds:
  dataset.jsonl            one row per recording: id, wav, transcript (app ASR), text (app output), appName, ...
  refs.jsonl               {id, ref, ref_clean}: verbatim reference (scores ASR) and the edited text a good cleanup
                           should produce (scores cleanup and the app output); punctuation-insensitive
  out/asr_<name>.jsonl     {file, text, seconds}: `murmur-cli asr-batch` or `asr_sherpa.py`
  out/clean_<name>.jsonl   {id, text, action, reason, seconds}: `murmur-cli clean-batch`
WER is on words after lowercasing, ё→е, hyphens to spaces and dropping punctuation, so a wrong ending counts as a
wrong word. The page recomputes every score in the browser when a reference is edited, and exports the edits.
"""
import glob, html, json, os, re, sys


def norm(s):
    s = s.lower().replace("ё", "е").replace("-", " ")
    return re.findall(r"[\w%]+", s)


def align(r, h):
    """Word alignment -> (substitutions, deletions, insertions, form errors). A form error is a substitution
    of a word by another form of it (same first 4 letters, both >= 4 letters): wrong ending, case, person."""
    n, m = len(r), len(h)
    d = [[0] * (m + 1) for _ in range(n + 1)]
    for i in range(n + 1): d[i][0] = i
    for j in range(m + 1): d[0][j] = j
    for i in range(1, n + 1):
        for j in range(1, m + 1):
            d[i][j] = min(d[i - 1][j] + 1, d[i][j - 1] + 1, d[i - 1][j - 1] + (r[i - 1] != h[j - 1]))
    S = D = I = F = 0
    i, j = n, m
    while i > 0 or j > 0:
        if i > 0 and j > 0 and d[i][j] == d[i - 1][j - 1] + (r[i - 1] != h[j - 1]):
            if r[i - 1] != h[j - 1]:
                S += 1
                F += len(r[i - 1]) >= 4 and len(h[j - 1]) >= 4 and r[i - 1][:4] == h[j - 1][:4]
            i, j = i - 1, j - 1
        elif i > 0 and d[i][j] == d[i - 1][j] + 1:
            D += 1; i -= 1
        else:
            I += 1; j -= 1
    return S, D, I, F


def edits(r, h):
    return sum(align(r, h)[:3])


def main():
    E = sys.argv[1]
    data = [json.loads(l) for l in open(os.path.join(E, "dataset.jsonl"))]
    by_file = {x["wav"]: x["id"] for x in data}
    refs = {}
    if os.path.exists(os.path.join(E, "refs.jsonl")):
        refs = {j["id"]: j for j in map(json.loads, open(os.path.join(E, "refs.jsonl")))}
    systems = [{"name": "app (turbo q5 + 2B)", "kind": "app", "out": {x["id"]: x["text"] for x in data},
                "sec": {x["id"]: (x.get("asrSeconds") or 0) + (x.get("llmSeconds") or 0) for x in data}}]
    for f in sorted(glob.glob(os.path.join(E, "out", "*.jsonl"))):
        name = os.path.basename(f)[:-6]
        rows = [json.loads(l) for l in open(f) if l.strip()]
        out, sec = {}, {}
        for r in rows:
            i = r.get("id") or by_file.get(r.get("file"))
            out[i] = r.get("text", ""); sec[i] = r.get("seconds", 0)
        systems.append({"name": name, "kind": name.split("_")[0], "out": out, "sec": sec})
    ids = [x["id"] for x in data if x["id"] in refs]
    print(f"{'system':24} {'WER%':>6} {'WERcl%':>7} {'sub':>5} {'form':>5} {'del':>5} {'ins':>5} {'s/clip':>7}"
          f"  ({len(ids)} clips; WER vs the verbatim ref for ASR, vs ref_clean otherwise; WERcl always vs ref_clean)",
          file=sys.stderr)
    for s in systems:
        key = "ref" if s["kind"] == "asr" else "ref_clean"
        tot = [0, 0, 0, 0]
        for i in ids:
            for k, v in enumerate(align(norm(refs[i][key]), norm(s["out"].get(i, "")))): tot[k] += v
        n = sum(len(norm(refs[i][key])) for i in ids)
        ncl = sum(len(norm(refs[i]["ref_clean"])) for i in ids)
        ecl = sum(edits(norm(refs[i]["ref_clean"]), norm(s["out"].get(i, ""))) for i in ids)
        t = sum(s["sec"].get(i, 0) for i in ids) / max(1, len(ids))
        print(f"{s['name']:24} {100 * sum(tot[:3]) / max(1, n):6.2f} {100 * ecl / max(1, ncl):7.2f} {tot[0]:5} {tot[3]:5} "
              f"{tot[1]:5} {tot[2]:5} {t:7.2f}", file=sys.stderr)
    payload = {"clips": [{"id": x["id"], "wav": x["wav"], "app": x.get("appName"), "sec": x.get("audioSeconds"),
                          "ref": refs.get(x["id"], {}).get("ref", ""), "ref_clean": refs.get(x["id"], {}).get("ref_clean", ""),
                          "unsure": refs.get(x["id"], {}).get("unsure", False)} for x in data],
               "systems": systems}
    print(PAGE.replace("__DATA__", json.dumps(payload, ensure_ascii=False).replace("</", "<\\/")))


PAGE = r"""<!DOCTYPE html><html lang="ru"><head><meta charset="utf-8"><title>Murmur: точность распознавания</title>
<style>
body{font:14px/1.45 -apple-system,system-ui,sans-serif;margin:24px;color:#1d1d1f;background:#fff}
@media(prefers-color-scheme:dark){body{background:#1c1c1e;color:#f2f2f7}.clip{border-color:#3a3a3c!important}td,th{border-color:#3a3a3c!important}}
h1{font-size:20px;margin:0 0 4px}p.note{color:#86868b;margin:0 0 16px;max-width:900px}
table.sum{border-collapse:collapse;margin-bottom:24px}table.sum td,table.sum th{border-bottom:1px solid #e5e5ea;padding:4px 12px;text-align:right}
table.sum td:first-child,table.sum th:first-child{text-align:left}tr.best td{font-weight:600}
.bar{display:inline-block;height:8px;background:#0a84ff;border-radius:4px;vertical-align:middle}
.controls{margin:8px 0 16px;display:flex;gap:12px;align-items:center;flex-wrap:wrap}
.clip{border:1px solid #e5e5ea;border-radius:10px;padding:12px 14px;margin:10px 0}
.meta{color:#86868b;font-size:12px;margin-bottom:6px}
.ref{border:1px dashed #a1a1a6;border-radius:6px;padding:6px 8px;margin:6px 0;min-height:1.4em}
.ref:focus{outline:2px solid #0a84ff;border-color:transparent}
.row{display:grid;grid-template-columns:200px 60px 1fr;gap:8px;padding:2px 0}.row .n{color:#86868b;font-size:12px}
.row .w{font-variant-numeric:tabular-nums;text-align:right;font-size:12px}
del{background:#ffd5d2;color:#a50e0e;text-decoration:line-through}ins{background:#c8f0d0;color:#0b6b23;text-decoration:none}
@media(prefers-color-scheme:dark){del{background:#5c1f1b;color:#ffb4ab}ins{background:#163d22;color:#a6f0b5}}
button{font:inherit;padding:4px 10px;border-radius:6px;border:1px solid #a1a1a6;background:transparent;color:inherit;cursor:pointer}
</style></head><body>
<h1>Murmur: точность распознавания и чистки</h1>
<p class="note">WER считается по словам: регистр и пунктуация не важны, неверное окончание = ошибка слова. Эталон (пунктирная рамка) можно исправить
прямо здесь: все цифры пересчитаются. «Экспорт эталонов» сохраняет правки в JSONL для повторного прогона. Красным: что система написала не так
(зачёркнуто — слово эталона, которого нет), зелёным — лишнее/неверное у системы.</p>
<table class="sum" id="sum"></table>
<div class="controls"><label>Показать: <select id="filter"><option value="all">все записи</option><option value="diff">где системы расходятся</option></select></label>
<label>Системы: <select id="kind"><option value="asr">только распознавание</option><option value="clean">только чистка</option><option value="all">все</option></select></label>
<button id="export">Экспорт эталонов</button></div>
<div id="clips"></div>
<script>
const D=__DATA__;
const norm=s=>(s||"").toLowerCase().replace(/ё/g,"е").replace(/-/g," ").match(/[\p{L}\p{N}_%]+/gu)||[];
function align(r,h){const n=r.length,m=h.length,d=[...Array(n+1)].map(()=>new Array(m+1).fill(0));
 for(let i=0;i<=n;i++)d[i][0]=i;for(let j=0;j<=m;j++)d[0][j]=j;
 for(let i=1;i<=n;i++)for(let j=1;j<=m;j++)d[i][j]=Math.min(d[i-1][j]+1,d[i][j-1]+1,d[i-1][j-1]+(r[i-1]!==h[j-1]));
 const ops=[];let i=n,j=m;while(i>0||j>0){if(i>0&&j>0&&d[i][j]===d[i-1][j-1]+(r[i-1]!==h[j-1])){ops.push(r[i-1]===h[j-1]?["=",h[j-1]]:["s",r[i-1],h[j-1]]);i--;j--}
 else if(i>0&&d[i][j]===d[i-1][j]+1){ops.push(["d",r[i-1]]);i--}else{ops.push(["i",h[j-1]]);j--}}
 return {e:d[n][m],ops:ops.reverse()}}
const esc=s=>s.replace(/[&<>]/g,c=>({"&":"&amp;","<":"&lt;",">":"&gt;"})[c]);
function diffHtml(ops){return ops.map(o=>o[0]==="="?esc(o[1]):o[0]==="s"?`<del>${esc(o[1])}</del> <ins>${esc(o[2])}</ins>`:o[0]==="d"?`<del>${esc(o[1])}</del>`:`<ins>${esc(o[1])}</ins>`).join(" ")}
const kindOk=(s,k)=>k==="all"||(k==="asr"?(s.kind==="asr"||s.kind==="app"):(s.kind==="clean"||s.kind==="app"));
function render(){const k=document.getElementById("kind").value,f=document.getElementById("filter").value;
 const sys=D.systems.filter(s=>kindOk(s,k));const tot=sys.map(()=>({e:0,n:0,t:0,c:0}));
 const box=document.getElementById("clips");box.innerHTML="";
 for(const c of D.clips){if(!norm(c.ref).length)continue;
  const refOf=s=>norm(s.kind==="asr"?c.ref:(c.ref_clean||c.ref));
  const res=sys.map(s=>align(refOf(s),norm(s.out[c.id])));res.forEach((a,i)=>{tot[i].e+=a.e;tot[i].n+=refOf(sys[i]).length;tot[i].t+=sys[i].sec[c.id]||0;tot[i].c++});
  const differ=new Set(sys.map(s=>norm(s.out[c.id]).join(" "))).size>1;if(f==="diff"&&!differ)continue;
  const el=document.createElement("div");el.className="clip";
  el.innerHTML=`<div class="meta">${esc(c.app||"")} · ${(c.sec||0).toFixed(1)} с · <audio controls preload="none" src="file://${encodeURI(c.wav)}" style="height:22px;vertical-align:middle"></audio></div>
  <div class="meta">Дословно (для распознавания)${c.unsure?" · эталон под вопросом":""}:</div><div class="ref" data-k="ref" contenteditable="true" spellcheck="false">${esc(c.ref)}</div>
  <div class="meta">После хорошей чистки (для чистки и приложения):</div><div class="ref" data-k="ref_clean" contenteditable="true" spellcheck="false">${esc(c.ref_clean||"")}</div>`+
  sys.map((s,i)=>`<div class="row"><span class="n">${esc(s.name)}</span><span class="w">${res[i].e?res[i].e+" ош.":"✓"}</span><span>${diffHtml(res[i].ops)}</span></div>`).join("");
  el.querySelectorAll(".ref").forEach(x=>x.addEventListener("blur",e=>{c[e.target.dataset.k]=e.target.innerText.trim();render()}));box.appendChild(el)}
 const rows=sys.map((s,i)=>({s,w:100*tot[i].e/Math.max(1,tot[i].n),e:tot[i].e,n:tot[i].n,t:tot[i].t/Math.max(1,tot[i].c)})).sort((a,b)=>a.w-b.w);
 const mx=Math.max(...rows.map(x=>x.w),1);
 document.getElementById("sum").innerHTML=`<tr><th>Система</th><th>WER</th><th></th><th>ошибок</th><th>слов</th><th>с/запись</th></tr>`+
  rows.map((x,i)=>`<tr class="${i===0?"best":""}"><td>${esc(x.s.name)}</td><td>${x.w.toFixed(1)}%</td><td style="text-align:left"><span class="bar" style="width:${(160*x.w/mx).toFixed(0)}px"></span></td><td>${x.e}</td><td>${x.n}</td><td>${x.t.toFixed(2)}</td></tr>`).join("")}
document.getElementById("kind").onchange=render;document.getElementById("filter").onchange=render;
document.getElementById("export").onclick=()=>{const b=new Blob([D.clips.filter(c=>c.ref).map(c=>JSON.stringify({id:c.id,ref:c.ref,ref_clean:c.ref_clean,unsure:c.unsure})).join("\n")+"\n"],{type:"application/jsonl"});
 const a=document.createElement("a");a.href=URL.createObjectURL(b);a.download="refs.jsonl";a.click()};
render();
</script></body></html>"""

if __name__ == "__main__":
    main()
