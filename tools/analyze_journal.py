#!/usr/bin/env python3
"""Independent python reference baseline for a journal (snapshot).

Mirrors the app's rules exactly (BUILD-PROMPT 3.1/3.3):
  - primary sessions only, processed in updated_timestamp desc order
  - redirect-aware chain walk (emit `to`, continue from `to`.prev, skip dead `from`)
  - gap = entry ts - nearest EARLIER entry WITH a createdTimestamp (messages only)
  - per-entry dedup; per-model attribution
  - toolCallRequest = name + compact JSON (sorted keys, non-ASCII kept)

Run with the venv python (needs `tokenizers`):
    TOKEN_MONITOR_BIONIC_ROOT=<snapshot root> python3 tools/analyze_journal.py [out.json]
"""
import glob
import json
import os
import sqlite3
import sys

MAX_GAP = 1800.0


def norm(s):
    return "".join(c for c in s.lower() if c.isalnum() or c == ".")


def main():
    bionic = os.environ.get(
        "TOKEN_MONITOR_BIONIC_ROOT", os.path.expanduser("~/.lmstudio/apps/bionic"))
    models_root = os.environ.get(
        "TOKEN_MONITOR_MODELS_ROOT", os.path.expanduser("~/.lmstudio/models"))
    out_path = sys.argv[1] if len(sys.argv) > 1 else None

    from tokenizers import Tokenizer

    toks = {}

    def get_tok(model_id):
        if model_id in toks:
            return toks[model_id]
        name = model_id.rsplit("/", 1)[-1]
        best = None
        for d in sorted(glob.glob(os.path.join(models_root, "*", "*"))):
            tj = os.path.join(d, "tokenizer.json")
            if os.path.exists(tj) and norm(name) in norm(os.path.basename(d)):
                best = tj
                break
        t = Tokenizer.from_file(best) if best else None
        toks[model_id] = t
        return t

    def model_of(sj):
        try:
            d = json.loads(sj or "{}")
        except Exception:
            return None
        ms = d.get("modelSpecifier")
        if isinstance(ms, dict):
            return ms.get("indexedModelIdentifier") or ms.get("identifier") or ms.get("id")
        if isinstance(ms, str):
            return ms
        return None

    by_model = {}
    seen = set()

    for db in sorted(glob.glob(os.path.join(bionic, "projects", "*", ".internal",
                                            "ng-sessions.sqlite"))):
        con = sqlite3.connect("file:%s?mode=ro" % db, uri=True)
        sessions = {
            r[0]: dict(head=r[1], updated=r[2], parent=r[3] or "", model=model_of(r[4]))
            for r in con.execute("""
                SELECT session_id, committed_head_entry_id, updated_timestamp,
                       parent_session_id, session_json FROM sessions""")
        }
        entries = {}
        for eid, pid, rid, ej in con.execute(
                "SELECT id, previous_id, redirect_to_id, entry_json FROM chat_entries"):
            try:
                j = json.loads(ej)
            except Exception:
                j = {}
            entries[eid] = dict(prev=pid, redir=rid or None, j=j)
        con.close()

        primary = [s for s in sessions.values() if not s["parent"]]
        primary.sort(key=lambda s: -s["updated"])

        for s in primary:
            head = s["head"]
            if not head:
                continue
            # redirect-aware walk (reverse-chronological)
            chain, cur, seen_local = [], head, set()
            while cur and cur in entries and cur not in seen_local:
                seen_local.add(cur)
                e = entries[cur]
                if e["j"].get("type") == "redirect" and e["redir"]:
                    t = e["redir"]
                    hops = 0
                    while (t in entries and entries[t]["j"].get("type") == "redirect"
                           and entries[t]["redir"] and hops < 8):
                        t = entries[t]["redir"]
                        hops += 1
                    if t not in seen_local:
                        chain.append(t)
                        seen_local.add(t)
                    cur = entries[t]["prev"] if t in entries else None
                else:
                    chain.append(cur)
                    cur = e["prev"]
            chain.reverse()  # chronological

            last_ts = None
            for eid in chain:
                if eid in seen:
                    continue
                e = entries[eid]
                j = e["j"]
                ts = j.get("createdTimestamp")
                prev_ts = last_ts
                if ts is not None:
                    last_ts = ts
                if j.get("type") != "message" or \
                        (j.get("message") or {}).get("role") != "assistant" or ts is None:
                    continue
                seen.add(eid)
                model = s["model"] or "unknown"
                tok = get_tok(model)
                parts = (j.get("message") or {}).get("parts") or []
                n = 0
                for p in parts:
                    t = p.get("type")
                    if t in ("text", "reasoning"):
                        txt = p.get("text") or ""
                        n += (len(tok.encode(txt, add_special_tokens=False).ids)
                              if tok else int(len(txt) / 3.5 + 0.5))
                    elif t == "toolCallRequest":
                        s2 = (p.get("name") or "") + json.dumps(
                            p.get("parameters") or {},
                            separators=(",", ":"), ensure_ascii=False, sort_keys=True)
                        n += (len(tok.encode(s2, add_special_tokens=False).ids)
                              if tok else int(len(s2) / 3.5 + 0.5))
                gap = (ts - prev_ts) / 1000.0 if prev_ts is not None else -1.0
                m = by_model.setdefault(model, dict(calls=0, tokens=0, gen_s=0.0))
                m["calls"] += 1
                m["tokens"] += n
                if 0 < gap <= MAX_GAP:
                    m["gen_s"] += gap

    total_calls = sum(m["calls"] for m in by_model.values())
    total_tokens = sum(m["tokens"] for m in by_model.values())
    total_gen = sum(m["gen_s"] for m in by_model.values())
    out = {
        "totalCalls": total_calls,
        "totalTokens": total_tokens,
        "totalGenSec": total_gen,
        "avgTps": total_tokens / total_gen if total_gen else 0.0,
        "byModel": {
            k: dict(calls=v["calls"], tokens=v["tokens"], genSec=v["gen_s"],
                    avgTps=v["tokens"] / v["gen_s"] if v["gen_s"] else 0.0)
            for k, v in sorted(by_model.items())
        },
    }
    s = json.dumps(out, indent=2, sort_keys=True)
    print(s)
    if out_path:
        with open(out_path, "w") as f:
            f.write(s + "\n")


if __name__ == "__main__":
    main()
