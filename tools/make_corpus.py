#!/usr/bin/env python3
"""Build the selftest corpus (corpus.jsonl) from the live journal + synthetic edge cases.
Stdlib only. Usage: python3 tools/make_corpus.py [out_path]
"""
import glob
import json
import os
import random
import sqlite3
import sys


def main():
    bionic = os.environ.get(
        "TOKEN_MONITOR_BIONIC_ROOT", os.path.expanduser("~/.lmstudio/apps/bionic"))
    repo = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    out = sys.argv[1] if len(sys.argv) > 1 else os.path.join(repo, "corpus.jsonl")

    dbs = sorted(glob.glob(os.path.join(bionic, "projects", "*", ".internal",
                                        "ng-sessions.sqlite")))
    texts, kinds = [], []
    for db in dbs:
        con = sqlite3.connect("file:%s?mode=ro" % db, uri=True)
        rows = con.execute("""
            SELECT entry_json FROM chat_entries
            WHERE json_extract(entry_json,'$.type')='message'
              AND json_extract(entry_json,'$.message.role')='assistant'""").fetchall()
        con.close()
        for (ej,) in rows:
            try:
                j = json.loads(ej)
            except Exception:
                continue
            for p in (j.get("message") or {}).get("parts") or []:
                t = p.get("type")
                if t in ("text", "reasoning") and p.get("text"):
                    texts.append(p["text"])
                    kinds.append(t)
                elif t == "toolCallRequest":
                    # Must mirror the Swift side: name + compact JSON, sorted keys, non-ASCII kept.
                    texts.append((p.get("name") or "") + json.dumps(
                        p.get("parameters") or {},
                        separators=(",", ":"), ensure_ascii=False, sort_keys=True))
                    kinds.append("toolcall")

    random.seed(42)
    random.shuffle(texts)
    picked, pk = [], []
    for t, k in zip(texts, kinds):
        if any(x == t for x in picked):
            continue
        if len(t) > 30000:
            t = t[:30000]
        picked.append(t)
        pk.append(k)
        if len(picked) >= 50:
            break

    edge = [
        "a", "  leading spaces", "tabs\there", "crlf\r\nline",
        "it's a 'tis 're 've m 'll 'd",
        "https://example.com/a?b=c&d=e", "café naïve", "emoji 🎉🚀 done", "1234567890",
        "a" * 300, "x " * 100, "multi\nline\ntext", "  \n\n  ",
        "special <tools> [ ] { } | \\ /",
        "json " + json.dumps({"a": [1, 2, {"b": "c"}]}),
        "日本語のテストです。こんにちは。", "混 mix ed 文本 and english 🎯",
        "  \t\r\n  ", "NBSP\xa0here", "soft\xadhyphen", "DEL\x7fchar", "nul\0byte",
        "ü ö ä ß € £ ¥", "line1  double-space  line2",
        "\u0100\u0120\u0143",  # byte-alphabet characters themselves
    ]

    with open(out, "w", encoding="utf-8") as f:
        for t, k in list(zip(picked, pk)) + list(zip(edge, ["edge"] * len(edge))):
            f.write(json.dumps({"kind": k, "text": t}, ensure_ascii=False) + "\n")
    print("wrote %d samples -> %s" % (len(picked) + len(edge), out))


if __name__ == "__main__":
    main()
