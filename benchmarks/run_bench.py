#!/usr/bin/env python3
"""Reproducible OVP micro-benchmark (stdlib only).

Usage::
    python3 benchmarks/run_bench.py            # 15 runs, live screen, cold path
    python3 benchmarks/run_bench.py --n 30 --bin ./bin/ovp --warm

Measures what the README claims, on this machine, with no secret data:
  * capture → state latency (ms): percentile summary
  * output size: characters and an estimated token count
    (CJK codepoints count 1 token each, everything else ÷4 — same rule as `ovp demo`)
  * state shape: ui elements / ax nodes / whether AX was empty / escalation flag

Writes benchmarks/latest.json and prints a table. Nothing is uploaded.
"""

from __future__ import annotations

import argparse
import json
import re
import statistics
import subprocess
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
HEADLINE_RE = re.compile(r"^HEADLINE:\s*(.*)$", re.M)
ESC_RE = re.compile(r"^ESCALATE:\s*(.*)$", re.M)


def estimate_tokens(text: str) -> int:
    cjk = sum(1 for ch in text if "\u4e00" <= ch <= "\u9fff" or "\u3000" <= ch <= "\u303f")
    return cjk + (len(text) - cjk + 3) // 4


def percentiles(values):
    if not values:
        return {}
    ordered = sorted(values)

    def at(p):
        idx = min(len(ordered) - 1, int(round((len(ordered) - 1) * p)))
        return ordered[idx]

    return {"min": ordered[0], "p50": at(0.50), "p95": at(0.95), "max": ordered[-1],
            "mean": round(statistics.mean(ordered), 1)}


def parse_text(text: str):
    head = HEADLINE_RE.search(text)
    esc = ESC_RE.search(text)
    fields = {}
    if head:
        for piece in head.group(1).split("|"):
            piece = piece.strip()
            if "=" in piece:
                key, value = piece.split("=", 1)
                fields[key.strip().split()[-1]] = value.strip()
    return {"headline": head.group(1).strip() if head else "",
            "escalation": esc.group(1).strip() if esc else "none",
            "ui": max(0, int(fields.get("ui", "0") or 0)) if fields.get("ui", "").isdigit() else 0,
            "text": max(0, int(fields.get("text", "0") or 0)) if fields.get("text", "").isdigit() else 0}


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--n", type=int, default=15)
    ap.add_argument("--bin", default=str(ROOT / "bin" / "ovp"))
    ap.add_argument("--warm", action="store_true", help="allow the daemon (warm path) instead of --standalone")
    ap.add_argument("--out", default=str(ROOT / "benchmarks" / "latest.json"))
    args = ap.parse_args()

    binary = args.bin
    if not Path(binary).is_file():
        print("missing binary: %s (run `npm run build:engine` first)" % binary)
        return 1

    cmd = [binary, "inspect", "--screen", "--max-chars", "500"]
    if not args.warm:
        cmd.append("--standalone")

    latencies, chars, tokens, headers = [], [], [], []
    for _ in range(args.n):
        started = time.perf_counter()
        proc = subprocess.run(cmd, capture_output=True, text=True)
        latencies.append(round((time.perf_counter() - started) * 1000, 1))
        text = proc.stdout or ""
        chars.append(len(text))
        tokens.append(estimate_tokens(text))
        headers.append(parse_text(text))

    report = {
        "schema": "ovp.benchmark/1",
        "binary": binary,
        "runs": args.n,
        "warm": bool(args.warm),
        "latency_ms": percentiles(latencies),
        "chars": percentiles(chars),
        "tokens_estimate": percentiles(tokens),
        "ui_elements": percentiles([h["ui"] for h in headers]),
        "text_items": percentiles([h["text"] for h in headers]),
        "escalation": sorted({h["escalation"] for h in headers}),
        "sample_headline": headers[-1]["headline"] if headers else "",
        "note": "token estimate: CJK codepoints ×1, other chars ÷4; screen content is never written to disk",
    }
    out_path = Path(args.out)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n")

    lat = report["latency_ms"]
    tok = report["tokens_estimate"]
    print("OVP bench — %d runs, %s path" % (args.n, "warm" if args.warm else "cold"))
    print("  latency  min %s  p50 %s  p95 %s  max %s ms" % (lat["min"], lat["p50"], lat["p95"], lat["max"]))
    print("  tokens   p50 ≈ %s  (chars p50 %s)" % (tok["p50"], report["chars"]["p50"]))
    print("  wrote    %s" % out_path)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
