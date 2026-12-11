#!/usr/bin/env python3
"""Fit and heat for the CT 130 agent-serving test, part 2 (runs/2026-12-09-agent-serving.md).

Runs on the Proxmox host. agent-serving-test.sh calls it three ways:

    fit.py fill --url http://<ip>:1234 --slots 8 --config split8 --rep 1 --out fill.jsonl
    fit.py bmc --output bmc-split8-r1.jsonl          # until SIGTERM
    fit.py summarize --run-dir /root/qwen4-runs/<run>  # Markdown table on stdout
    fit.py summarize --run-dir ... --require split16q8  # exit 1 unless every rep of it fits

fill sends --slots concurrent requests to each --url, each a distinct --tokens-long prompt of
repository text (cold: no two share a prefix), so every slot holds a full context, then the
image probe from probe.py. Each request is one JSONL row.

summarize reads fill.jsonl, the residency samples (vram-residency-sampler.py, one file per
card and configuration) and the BMC samples, and per configuration and rep reports: the
fills and image probe, aggregate cold prefill, the largest requested-minus-resident VRAM and
GTT growth per card, peak junction, memory and power per card, and the hottest DIMM. A
configuration fits when every request succeeded and no card's requested VRAM sat outside
VRAM (more than 64 MiB).
"""
from __future__ import annotations

import argparse
import concurrent.futures as cf
import glob
import json
import os
import re
import signal
import subprocess
import sys
import time
import urllib.error
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import probe  # noqa: E402

QUESTION = "\n\nIn one sentence, what does the repository above provision?"
OUTSIDE_MIB = 64
JUNCTION_LIMIT_C = 95
DIMM_LIMIT_C = 66


def call(url: str, path: str, body: dict, timeout: int = 3600) -> dict:
    req = urllib.request.Request(url + path, data=json.dumps(body).encode(),
                                 headers={"Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return json.load(r)
    except urllib.error.HTTPError as e:
        return {"error": {"status": e.code, "body": e.read().decode(errors="replace")[:1000]}}
    except (urllib.error.URLError, TimeoutError, ConnectionError) as e:
        return {"error": {"status": None, "body": repr(e)}}


def n_tokens(url: str, text: str) -> int:
    out = call(url, "/tokenize", {"content": text}, timeout=600)
    if "tokens" not in out:
        raise SystemExit("tokenize failed: %s" % out)
    return len(out["tokens"])


def prompt(url: str, corpus: str, i: int, total: int, target: int) -> str:
    """Repository text rotated to a different start per request, cut to `target` tokens."""
    start = i * len(corpus) // max(total, 1)
    text = corpus[start:] + "\n" + corpus[:start]
    head = "[fill %d of %d]\n" % (i + 1, total)
    budget = target - n_tokens(url, head + QUESTION)
    chars = int(budget * 3.3)
    for _ in range(8):
        n = n_tokens(url, text[:chars])
        if budget - 256 <= n <= budget:
            return head + text[:chars] + QUESTION
        chars = int(chars * (budget - 128) / n)
    raise SystemExit("could not cut request %d to %d tokens (last %d)" % (i, budget, n))


def fill(a: argparse.Namespace) -> int:
    corpus = open(a.corpus, encoding="utf-8").read()
    while len(corpus) < a.tokens * 6:  # room for distinct rotations
        corpus += "\n" + corpus
    jobs = [(url, k) for url in a.url for k in range(a.slots)]
    prompts = [prompt(url, corpus, i, len(jobs), a.tokens) for i, (url, _) in enumerate(jobs)]

    def one(i: int) -> dict:
        url = jobs[i][0]
        body = {"messages": [{"role": "user", "content": prompts[i]}], "max_tokens": 32,
                "temperature": 0, "top_k": 1, "cache_prompt": True, "stream": False}
        t0 = time.time()
        out = call(url, "/v1/chat/completions", body)
        t = out.get("timings") or {}
        return {"kind": "fill", "url": url, "i": i, "start": t0, "end": time.time(),
                "ok": "choices" in out, "error": out.get("error"), "prompt_n": t.get("prompt_n"),
                "prompt_tps": t.get("prompt_per_second"), "predicted_n": t.get("predicted_n"),
                "finish": (out.get("choices") or [{}])[0].get("finish_reason")}

    t0 = time.time()
    with cf.ThreadPoolExecutor(len(jobs)) as ex:
        rows = list(ex.map(one, range(len(jobs))))
    wall = time.time() - t0
    with open(a.out, "a", encoding="utf-8") as f:
        for r in rows:
            r.update(config=a.config, rep=a.rep)
            f.write(json.dumps(r) + "\n")
            print("  %-8s fill %d %s prompt_n=%s prefill=%s t/s" % (
                a.config, r["i"], "ok" if r["ok"] else "FAIL", r["prompt_n"],
                round(r["prompt_tps"] or 0, 1)), flush=True)
        for url in a.url:
            t1 = time.time()
            row = probe.probe(url, "image")
            row.update(kind="image", url=url, start=t1, end=time.time(), config=a.config, rep=a.rep)
            for k in ("content", "reasoning", "tool_calls"):
                row.pop(k, None)
            f.write(json.dumps(row) + "\n")
            print("  %-8s image %s %s" % (a.config, "ok" if row["ok"] else "FAIL", row.get("why") or ""),
                  flush=True)
        tokens = sum(r["prompt_n"] or 0 for r in rows)
        f.write(json.dumps({"kind": "fill-total", "config": a.config, "rep": a.rep, "requests": len(rows),
                            "prompt_tokens": tokens, "wall_s": round(wall, 1),
                            "aggregate_prefill_tps": round(tokens / wall, 1) if wall else None}) + "\n")
    return 0 if all(r["ok"] for r in rows) else 1


def bmc(a: argparse.Namespace) -> int:
    stop = []
    signal.signal(signal.SIGTERM, lambda *_: stop.append(1))
    pat = re.compile(r"^(\S[^|]*?)\s*\|[^|]*\|[^|]*\|[^|]*\|\s*([0-9.]+) degrees C", re.M)
    with open(a.output, "a", buffering=1) as out:
        while not stop:
            t0 = time.time()
            try:
                txt = subprocess.run(["ipmitool", "sdr", "type", "temperature"], capture_output=True,
                                     text=True, timeout=30).stdout
            except (OSError, subprocess.TimeoutExpired):
                txt = ""
            temps = {m.group(1): float(m.group(2)) for m in pat.finditer(txt)}
            out.write(json.dumps({"epoch": round(t0, 1), "temperatures_c": temps}) + "\n")
            while not stop and time.time() - t0 < a.interval:
                time.sleep(0.5)
    return 0


def summarize(a: argparse.Namespace) -> int:
    rows = [json.loads(x) for x in open(os.path.join(a.run_dir, "fill.jsonl")) if x.strip()]
    keys = []
    for r in rows:
        if (r["config"], r["rep"]) not in keys:
            keys.append((r["config"], r["rep"]))
    print("| Config | Rep | Fills ok | Image ok | Prefill t/s (aggregate) | Card | Outside VRAM, MiB | "
          "GTT growth, MiB | Junction / memory, °C | Power, W | Hottest DIMM, °C | Fits |")
    print("| --- | ---: | --- | --- | ---: | --- | ---: | ---: | --- | ---: | ---: | --- |")
    verdicts = {}
    for cfg, rep in keys:
        mine = [r for r in rows if r["config"] == cfg and r["rep"] == rep]
        fills = [r for r in mine if r["kind"] == "fill"]
        images = [r for r in mine if r["kind"] == "image"]
        total = next((r for r in mine if r["kind"] == "fill-total"), {})
        t_start = min(r["start"] for r in fills) if fills else 0
        t_end = max(r["end"] for r in mine if "end" in r) if mine else 0
        fills_ok = all(r["ok"] and (r["prompt_n"] or 0) >= a.min_prompt for r in fills)
        image_ok = all(r["ok"] for r in images)
        dimm = None
        for path in glob.glob(os.path.join(a.run_dir, "bmc-%s-r%s.jsonl" % (cfg, rep))):
            for line in open(path):
                s = json.loads(line)
                if t_start - 5 <= s["epoch"] <= t_end + 5:
                    d = [v for k, v in s["temperatures_c"].items() if "DDR" in k or "DIMM" in k]
                    if d:
                        dimm = max(dimm or 0, max(d))
        fits = fills_ok and image_ok
        cards = sorted(glob.glob(os.path.join(a.run_dir, "residency-%s-r%s-*.jsonl" % (cfg, rep))))
        for n, path in enumerate(cards):
            samples = [json.loads(x) for x in open(path) if x.strip()]
            before = [s for s in samples if s["t"] < t_start]
            during = [s for s in samples if t_start <= s["t"] <= t_end]
            outside = 0.0
            gtt_base = gtt_max = None
            for s in before[-3:]:
                g = sum(p.get("resident_gtt_kib", 0) for p in s["procs"]) / 1024
                gtt_base = g if gtt_base is None else min(gtt_base, g)
            for s in during:
                for p in s["procs"]:
                    if "requested_vram_kib" in p and "resident_vram_kib" in p:
                        outside = max(outside, (p["requested_vram_kib"] - p["resident_vram_kib"]) / 1024)
                g = sum(p.get("resident_gtt_kib", 0) for p in s["procs"]) / 1024
                gtt_max = g if gtt_max is None else max(gtt_max, g)
            jmax = max((s["card"].get("junction_c") or 0 for s in during), default=None)
            mmax = max((s["card"].get("mem_c") or 0 for s in during), default=None)
            pmax = max((s["card"].get("power_w") or 0 for s in during), default=None)
            growth = (gtt_max - gtt_base) if gtt_max is not None and gtt_base is not None else None
            card_fits = outside <= OUTSIDE_MIB
            fits = fits and card_fits
            pci = re.search(r"(0000:[0-9a-f]{2}:00\.0)", path)
            first = n == 0
            print("| %s | %s | %s | %s | %s | %s | %.0f | %s | %s / %s | %s | %s | %s |" % (
                cfg if first else "", rep if first else "",
                ("yes (%d)" % len(fills) if fills_ok else "**no**") if first else "",
                ("yes" if image_ok else "**no**") if first else "",
                total.get("aggregate_prefill_tps", "") if first else "",
                pci.group(1) if pci else path, outside,
                "%.0f" % growth if growth is not None else "-", jmax, mmax, pmax,
                ("%.0f" % dimm if dimm is not None else "-") if first else "",
                ("yes" if fits else "**no**") if n == len(cards) - 1 else ""))
        verdicts[(cfg, rep)] = fits
    print("\nLimits: junction %d °C and DIMM %d °C (the record's heat bar); outside VRAM over %d MiB fails."
          % (JUNCTION_LIMIT_C, DIMM_LIMIT_C, OUTSIDE_MIB))
    if a.require:
        mine = [ok for (cfg, _), ok in verdicts.items() if cfg == a.require]
        return 0 if mine and all(mine) else 1
    return 0


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    f = sub.add_parser("fill")
    f.add_argument("--url", action="append", required=True)
    f.add_argument("--slots", type=int, required=True, help="concurrent requests per --url")
    f.add_argument("--tokens", type=int, default=130000)
    f.add_argument("--corpus", required=True, help="text to cut the prompts from")
    f.add_argument("--config", required=True)
    f.add_argument("--rep", type=int, required=True)
    f.add_argument("--out", required=True)
    b = sub.add_parser("bmc")
    b.add_argument("--output", required=True)
    b.add_argument("--interval", type=float, default=10.0)
    s = sub.add_parser("summarize")
    s.add_argument("--run-dir", required=True)
    s.add_argument("--min-prompt", type=int, default=125000)
    s.add_argument("--require", help="exit 1 unless every rep of this configuration fits")
    a = ap.parse_args()
    return {"fill": fill, "bmc": bmc, "summarize": summarize}[a.cmd](a)


if __name__ == "__main__":
    sys.exit(main())
