#!/usr/bin/env python3
"""Tabulate part 3 (speed) of the CT 130 agent-serving test (runs/2026-12-09-agent-serving.md).

agent-serving-test.sh copies each cell's CT 200 run into <run dir>/results/<run id>-<config>-r<rep>
(with -<server> appended for `pair`, one run per server). This reads the agent sessions'
per-turn rows and the concurrency sweep's curve.json from each and prints Markdown:

  speed.py --run-dir /root/qwen4-runs/<run id> --run-id <run id>

The `pair` rows add both servers: their turns, and for the sweep their throughput at each
point, which the two sweeps reach at about the same time (the total concurrency is twice the
point).
"""
import argparse
import json
import re
import statistics
from pathlib import Path

BANDS = [(0, 32768, "0-32k"), (32768, 65536, "32-64k"), (65536, 98304, "64-96k"), (98304, 1 << 30, "96k+")]


def rate(tokens, ms):
    total_ms = sum(m or 0 for m in ms)
    return sum(t or 0 for t in tokens) / (total_ms / 1000) if total_ms else None


def fmt(value, digits=1):
    if value is None:
        return "n/a"
    if isinstance(value, float):
        return f"{value:,.{digits}f}"
    return f"{value:,}"


def span(values, digits=1):
    values = [v for v in values if v is not None]
    if not values:
        return "n/a"
    low, high = min(values), max(values)
    return fmt(low, digits) if round(low, digits) == round(high, digits) else f"{fmt(low, digits)}–{fmt(high, digits)}"


def load(run_dir: Path, run_id: str):
    """{(config, rep): {"rows": [...], "sweeps": [curve, ...], "servers": [...]}}"""
    cells = {}
    pattern = re.compile(re.escape(run_id) + r"-(?P<cfg>[a-z0-9]+)-r(?P<rep>\d+)(?:-(?P<server>[a-z0-9]+))?$")
    for d in sorted((run_dir / "results").iterdir()):
        m = pattern.match(d.name)
        if not m:
            continue
        cell = cells.setdefault((m["cfg"], int(m["rep"])), {"rows": [], "sweeps": [], "servers": []})
        cell["servers"].append(m["server"] or m["cfg"])
        requests = d / "agent-sessions" / "agent-requests.jsonl"
        if requests.exists():
            for line in requests.read_text(encoding="utf-8").splitlines():
                if line.strip():
                    row = json.loads(line)
                    row["server"] = m["server"] or m["cfg"]
                    cell["rows"].append(row)
        curve = d / "sweep-concurrency" / "curve.json"
        if curve.exists():
            cell["sweeps"].append(json.loads(curve.read_text(encoding="utf-8")))
    return cells


def session_stats(rows):
    ok = [r for r in rows if r.get("status") == "ok"]
    warm = [r for r in ok if r["turn"] > 1 and not r.get("cache_miss")]
    first = [r for r in ok if r["turn"] == 1]
    wall = (max(r["t_end"] for r in rows) - min(r["t_start"] for r in rows)) if rows else None
    out_tokens = sum(r.get("predicted_n") or 0 for r in ok)
    stats = {
        "sessions": len({(r["server"], r["session"]) for r in rows}),
        "turns": len(ok),
        "errors": len(rows) - len(ok),
        "cache_misses": sum(1 for r in ok if r.get("cache_miss")),
        "cut": sum(1 for r in ok if r.get("finish") == "length"),
        "depth": max((r.get("depth_after") or 0 for r in ok), default=0),
        "wall": wall,
        "output_tps": out_tokens / wall if wall else None,
        "decode_median": statistics.median([r["decode_tps"] for r in ok if r.get("decode_tps")]) if ok else None,
        "warm_prefill": rate([r["prompt_n"] for r in warm], [r["prompt_ms"] for r in warm]),
        "first_prefill": statistics.median([r["prompt_tps"] for r in first if r.get("prompt_tps")]) if first else None,
    }
    for low, high, label in BANDS:
        band = [r for r in warm if low <= (r.get("depth_before") or 0) < high]
        stats["decode " + label] = rate([r["predicted_n"] for r in band], [r["predicted_ms"] for r in band])
    return stats


def sweep_points(sweeps):
    """{total concurrency: {throughput, decode p50 (mean over servers), ttft p50 (max), ok, total}}"""
    points = {}
    for curve in sweeps:
        for p in curve.get("points", []):
            total = p["concurrency"] * len(sweeps)
            agg = points.setdefault(total, {"throughput": 0.0, "decode": [], "ttft": [], "ok": 0, "total": 0})
            agg["throughput"] += p.get("throughput_tok_s") or 0
            agg["decode"].append(p.get("decode_p50_tok_s"))
            agg["ttft"].append(p.get("ttft_p50_s"))
            agg["ok"] += p.get("ok") or 0
            agg["total"] += p.get("total") or 0
    return points


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--run-dir", required=True, type=Path)
    ap.add_argument("--run-id", required=True)
    a = ap.parse_args()
    cells = load(a.run_dir, a.run_id)
    order = ["pair", "split4", "split8", "tensor4", "split4q8", "split8q8", "split16q8"]
    configs = sorted({c for c, _ in cells}, key=lambda c: (order.index(c) if c in order else 99, c))

    print("## Agent sessions (coding preset, one session per slot)\n")
    band_cols = [label for _, _, label in BANDS]
    print("| Config | Rep | Sessions | Turns ok / errors | Cache misses | Cut at cap | Deepest | Wall, s | "
          "Output, all sessions, t/s | Decode per turn, median, t/s | "
          + " | ".join(f"Decode {b}, t/s" for b in band_cols)
          + " | Prefill, warm turns, t/s | Prefill, first turn, median, t/s |")
    print("| --- | ---: | ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: | "
          + " | ".join("---:" for _ in band_cols) + " | ---: | ---: |")
    per_cfg = {}
    for cfg in configs:
        for rep in sorted(r for c, r in cells if c == cfg):
            st = session_stats(cells[(cfg, rep)]["rows"])
            per_cfg.setdefault(cfg, []).append(st)
            print(f"| {cfg} | {rep} | {st['sessions']} | {st['turns']} / {st['errors']} | {st['cache_misses']} | "
                  f"{st['cut']} | {fmt(st['depth'])} | {fmt(st['wall'], 0)} | {fmt(st['output_tps'])} | "
                  f"{fmt(st['decode_median'])} | "
                  + " | ".join(fmt(st['decode ' + b]) for b in band_cols)
                  + f" | {fmt(st['warm_prefill'])} | {fmt(st['first_prefill'])} |")

    print("\n### Over the reps\n")
    print("| Config | Reps | Errors | Cache misses | Wall, s | Output, all sessions, t/s | "
          "Decode per turn, median, t/s | Decode 96k+, t/s | Prefill, warm turns, t/s |")
    print("| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |")
    for cfg in configs:
        sts = per_cfg.get(cfg, [])
        print(f"| {cfg} | {len(sts)} | {sum(s['errors'] for s in sts)} | {sum(s['cache_misses'] for s in sts)} | "
              f"{span([s['wall'] for s in sts], 0)} | {span([s['output_tps'] for s in sts])} | "
              f"{span([s['decode_median'] for s in sts])} | {span([s['decode 96k+'] for s in sts])} | "
              f"{span([s['warm_prefill'] for s in sts])} |")

    print("\n## Concurrency sweep (512-token prompts, 128-token replies, 16 requests a point)\n")
    print("| Config | Rep | Concurrency | OK | Output, all requests, t/s | Decode p50, t/s | TTFT p50, s |")
    print("| --- | ---: | ---: | --- | ---: | ---: | ---: |")
    for cfg in configs:
        for rep in sorted(r for c, r in cells if c == cfg):
            for total, p in sorted(sweep_points(cells[(cfg, rep)]["sweeps"]).items()):
                decode = [d for d in p["decode"] if d is not None]
                ttft = [t for t in p["ttft"] if t is not None]
                print(f"| {cfg} | {rep} | {total} | {p['ok']}/{p['total']} | {fmt(p['throughput'])} | "
                      f"{fmt(statistics.mean(decode)) if decode else 'n/a'} | {fmt(max(ttft), 2) if ttft else 'n/a'} |")
    print("\n`pair`: both servers' sweeps at once, so its concurrency is twice each sweep's point; decode is "
          "the mean of the two servers' medians and TTFT the larger.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
