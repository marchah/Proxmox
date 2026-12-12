#!/usr/bin/env python3
"""Speculative decoding for the CT 130 agent-serving test, part 5 (runs/2026-12-09-agent-serving.md).

Runs on the Proxmox host against one llama-server. agent-serving-test.sh calls it so:

    spec.py pass --url http://<ip>:1234 --arm mtp3 --stage scan --rep 1 --corpus corpus.txt --out spec.jsonl
    spec.py next --file spec.jsonl --prefix mtp --max 8     # "continue <best n>" or "stop <best n>"
    spec.py best --file spec.jsonl --prefix mtp --stage time  # the arm with the highest score
    spec.py summarize --run-dir /root/qwen4-runs/<run>      # Markdown tables on stdout

A pass sends, one at a time unless said otherwise, with thinking off (reasoning_effort "off"),
no prompt cache and 512 output tokens:

  c1/<class>/greedy    code, prose and JSON prompts, temperature 0
  c1/<class>/default   the same prompts with the GGUF's own sampling, which agents get
  c2/<class>           two different prompts of a class at once, default sampling
  deep/<depth>         (stage "time" only) about <depth> tokens of repository text, then a
                       question, default sampling; a distinct first line, so no prefix is reused

Each request is one JSONL row with its decode and prefill rates and the server's draft
counts (timings.draft_n, draft_n_accepted). A drafter's score is the mean c1 decode of its
arm; the scan stops once two lengths in a row score under 95% of the best so far.
"""
from __future__ import annotations

import argparse
import concurrent.futures as cf
import glob
import hashlib
import json
import os
import re
import statistics
import sys
import time
import urllib.error
import urllib.request

MAX_TOKENS = 512
OUTSIDE_MIB = 64
FALLEN = 0.95

PROMPTS = {
    "code": "Write a Python module implementing a thread-safe LRU cache with per-entry TTL. "
            "Include type hints, docstrings, and a pytest test file.",
    "prose": "Explain to a new engineer why a memory-bandwidth-bound workload stops getting "
             "faster when you add CPU cores. Use concrete numbers and an analogy.",
    "json": "Produce a JSON array of 12 fictional servers. Each object has hostname, ip, "
            "role, cpu_cores, ram_gb, disks (array of {device, size_gb}), and tags.",
}
# The second stream of each c2 pair, so the two requests never share a prefix.
PROMPTS_B = {
    "code": "Write a Go HTTP middleware that rate-limits per client IP with a token bucket, "
            "plus a table-driven test.",
    "prose": "Describe how a write-ahead log gives a database crash consistency. Walk through "
             "a crash in the middle of a transaction.",
    "json": "Produce a JSON object describing a CI pipeline with 8 jobs, each with name, image, "
            "script (array), needs (array), and artifacts.",
}
DEEP_Q = ("Using the repository files above, write a bash script that checks each Proxmox guest "
          "this repository provisions is running and prints a one-line status per guest. "
          "Explain each check briefly.")
DEPTHS = (16000, 64000)
CHARS_PER_TOKEN = 3.3  # this mix of shell, Python and Markdown


def distinct4(text: str) -> float:
    w = text.split()
    grams = [tuple(w[i:i + 4]) for i in range(len(w) - 3)]
    return round(len(set(grams)) / len(grams), 3) if grams else 1.0


def request(url: str, prompt: str, greedy: bool) -> dict:
    body: dict = {"messages": [{"role": "user", "content": prompt}], "max_tokens": MAX_TOKENS,
                  "cache_prompt": False, "stream": False, "reasoning_effort": "off"}
    if greedy:
        body.update(temperature=0, top_k=1)
    req = urllib.request.Request(url + "/v1/chat/completions", data=json.dumps(body).encode(),
                                 headers={"Content-Type": "application/json"})
    t0 = time.monotonic()
    try:
        with urllib.request.urlopen(req, timeout=1800) as r:
            out = json.load(r)
    except urllib.error.HTTPError as e:
        return {"ok": False, "error": "HTTP %s" % e.code, "wall_s": round(time.monotonic() - t0, 2)}
    except (urllib.error.URLError, TimeoutError, ConnectionError) as e:
        return {"ok": False, "error": repr(e), "wall_s": round(time.monotonic() - t0, 2)}
    wall = time.monotonic() - t0
    choice = out["choices"][0]
    msg = choice.get("message") or {}
    content = msg.get("content") or ""
    t = out.get("timings") or {}
    return {
        "ok": bool(content.strip()) and not (msg.get("reasoning_content") or "").strip(),
        "wall_s": round(wall, 2), "finish": choice.get("finish_reason"),
        "prompt_n": t.get("prompt_n"), "prompt_tps": t.get("prompt_per_second"),
        "predicted_n": t.get("predicted_n"), "decode_tps": t.get("predicted_per_second"),
        "draft_n": t.get("draft_n"), "draft_accepted": t.get("draft_n_accepted"),
        "distinct4": distinct4(content), "content_sha": hashlib.sha256(content.encode()).hexdigest()[:16],
    }


def run_pass(a: argparse.Namespace) -> int:
    url = a.url.rstrip("/")
    rows: list[dict] = []

    def emit(cell: str, r: dict) -> None:
        r.update(arm=a.arm, stage=a.stage, rep=a.rep, cell=cell, ts=time.time())
        rows.append(r)
        acc = ("%s/%s" % (r.get("draft_accepted"), r.get("draft_n"))) if r.get("draft_n") else "-"
        print("  %-8s %-18s %s decode=%-6s prefill=%-7s n=%-4s draft=%s d4=%s" % (
            a.arm, cell, "ok  " if r["ok"] else "FAIL", round(r.get("decode_tps") or 0, 1),
            round(r.get("prompt_tps") or 0, 1), r.get("predicted_n"), acc, r.get("distinct4")), flush=True)

    request(url, "Say hello.", True)  # warm-up: shader compilation
    for cls, p in PROMPTS.items():
        emit("c1/%s/greedy" % cls, request(url, p, True))
        emit("c1/%s/default" % cls, request(url, p, False))
    for cls in PROMPTS:
        t0 = time.monotonic()
        with cf.ThreadPoolExecutor(2) as ex:
            fa = ex.submit(request, url, PROMPTS[cls], False)
            fb = ex.submit(request, url, PROMPTS_B[cls], False)
            ra, rb = fa.result(), fb.result()
        wall = time.monotonic() - t0
        agg = round(((ra.get("predicted_n") or 0) + (rb.get("predicted_n") or 0)) / wall, 2)
        for tag, r in (("a", ra), ("b", rb)):
            r["c2_aggregate_tps"] = agg
            emit("c2/%s/%s" % (cls, tag), r)
    if a.stage == "time":
        corpus = open(a.corpus, encoding="utf-8", errors="replace").read()
        for depth in DEPTHS:
            ctx = corpus[: int(depth * CHARS_PER_TOKEN)]
            head = "[%s rep %s depth %s]\n" % (a.arm, a.rep, depth)
            emit("deep/%d" % depth, request(url, head + ctx + "\n\n" + DEEP_Q, False))
    with open(a.out, "a", encoding="utf-8") as f:
        for r in rows:
            f.write(json.dumps(r) + "\n")
    return 0 if all(r["ok"] for r in rows) else 1


def load(path: str) -> list[dict]:
    return [json.loads(x) for x in open(path, encoding="utf-8") if x.strip()]


def score(rows: list[dict], arm: str, stage: str) -> float | None:
    d = [r["decode_tps"] for r in rows if r["arm"] == arm and r["stage"] == stage
         and r["cell"].startswith("c1/") and r.get("decode_tps")]
    return statistics.mean(d) if d else None


def arm_n(arm: str, prefix: str) -> int | None:
    m = re.fullmatch(re.escape(prefix) + r"(\d+)", arm)
    return int(m.group(1)) if m else None


def scan_next(a: argparse.Namespace) -> int:
    rows = load(a.file)
    scores = {}
    for arm in {r["arm"] for r in rows if r["stage"] == "scan"}:
        n = arm_n(arm, a.prefix)
        s = score(rows, arm, "scan")
        if n is not None and s is not None:
            scores[n] = s
    if not scores:
        print("stop 0")
        return 0
    best = max(scores, key=lambda n: scores[n])
    last = max(scores)
    fallen = [n for n in sorted(scores) if n > best and scores[n] < FALLEN * scores[best]]
    done = last >= a.max or (len(fallen) >= 2 and fallen[-2:] == [last - 1, last])
    print("%s %d" % ("stop" if done else "continue", best))
    return 0


def best_arm(a: argparse.Namespace) -> int:
    rows = load(a.file)
    scored = [(score(rows, arm, a.stage), arm) for arm in {r["arm"] for r in rows if r["stage"] == a.stage}
              if arm_n(arm, a.prefix) is not None]
    scored = [(s, arm) for s, arm in scored if s is not None]
    print(max(scored)[1] if scored else "")
    return 0


def rng(vals: list[float], fmt: str = "%.1f") -> str:
    vals = [v for v in vals if v is not None]
    if not vals:
        return "-"
    lo, hi = min(vals), max(vals)
    return fmt % lo if fmt % lo == fmt % hi else (fmt % lo) + "–" + (fmt % hi)


def outside_vram(run_dir: str, pattern: str) -> list[float]:
    """Largest requested-minus-resident VRAM per card over the files matching pattern."""
    out = []
    for pci in ("0000:03:00.0", "0000:83:00.0"):
        worst = None
        for path in glob.glob(os.path.join(run_dir, "residency-%s-%s.jsonl" % (pattern, pci))):
            for line in open(path):
                try:
                    s = json.loads(line)
                except ValueError:
                    # A sampler cut off by a power loss leaves a broken last line.
                    continue
                for p in s.get("procs", []):
                    if "requested_vram_kib" in p and "resident_vram_kib" in p:
                        v = (p["requested_vram_kib"] - p["resident_vram_kib"]) / 1024
                        worst = v if worst is None else max(worst, v)
        out.append(worst)
    return out


def acceptance(rows: list[dict]) -> str:
    drafted = sum(r.get("draft_n") or 0 for r in rows)
    accepted = sum(r.get("draft_accepted") or 0 for r in rows)
    return "%.0f%%" % (100 * accepted / drafted) if drafted else "-"


def summarize(a: argparse.Namespace) -> int:
    rows = load(os.path.join(a.run_dir, "spec.jsonl"))
    for stage, title in (("scan", "Scan, one rep"), ("time", "Timing, every rep")):
        mine = [r for r in rows if r["stage"] == stage]
        if not mine:
            continue
        arms = []
        for r in mine:
            if r["arm"] not in arms:
                arms.append(r["arm"])
        print("## %s\n" % title)
        print("| Arm | Reps | Failed | c1 greedy code / prose / JSON, t/s | c1 default code / prose / JSON, t/s "
              "| c2 total code / prose / JSON, t/s | Deep 16K / 64K decode, t/s | Deep 16K / 64K prefill, t/s "
              "| Accepted | Min distinct4 | Outside VRAM, MiB, GPU 1 / GPU 2 |")
        print("| --- | ---: | ---: | --- | --- | --- | --- | --- | ---: | ---: | --- |")
        for arm in arms:
            ar = [r for r in mine if r["arm"] == arm]

            def col(cells: list[str], key: str) -> str:
                return " / ".join(rng([r.get(key) for r in ar if r["cell"] == c]) for c in cells)

            c2 = " / ".join(rng([r.get("c2_aggregate_tps") for r in ar if r["cell"] == "c2/%s/a" % c])
                            for c in PROMPTS)
            outside = outside_vram(a.run_dir, "%s-%s-r*" % (stage, arm))
            print("| %s | %d | %d | %s | %s | %s | %s | %s | %s | %s | %s |" % (
                arm, len({r["rep"] for r in ar}), sum(1 for r in ar if not r["ok"]),
                col(["c1/%s/greedy" % c for c in PROMPTS], "decode_tps"),
                col(["c1/%s/default" % c for c in PROMPTS], "decode_tps"), c2,
                col(["deep/%d" % d for d in DEPTHS], "decode_tps"),
                col(["deep/%d" % d for d in DEPTHS], "prompt_tps"),
                acceptance(ar), min((r.get("distinct4", 1.0) for r in ar), default="-"),
                " / ".join("-" if v is None else "%.0f" % v for v in outside)))
        print()
    speed = sorted(glob.glob(os.path.join(a.run_dir, "residency-speed-*-0000:03:00.0.jsonl")))
    if speed:
        print("## Speed cells: outside VRAM, MiB, GPU 1 / GPU 2\n")
        print("| Cell | Outside VRAM |\n| --- | --- |")
        for path in speed:
            cell = os.path.basename(path)[len("residency-speed-"):-len("-0000:03:00.0.jsonl")]
            print("| %s | %s |" % (cell, " / ".join("-" if v is None else "%.0f" % v
                                                for v in outside_vram(a.run_dir, "speed-" + cell))))
        print()
    print("Outside VRAM over %d MiB means part of the server's VRAM request sat in GTT." % OUTSIDE_MIB)
    return 0


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("pass")
    p.add_argument("--url", required=True)
    p.add_argument("--arm", required=True)
    p.add_argument("--stage", choices=["scan", "time"], required=True)
    p.add_argument("--rep", type=int, required=True)
    p.add_argument("--corpus", required=True)
    p.add_argument("--out", required=True)
    n = sub.add_parser("next")
    n.add_argument("--file", required=True)
    n.add_argument("--prefix", required=True)
    n.add_argument("--max", type=int, required=True)
    b = sub.add_parser("best")
    b.add_argument("--file", required=True)
    b.add_argument("--prefix", required=True)
    b.add_argument("--stage", default="time")
    s = sub.add_parser("summarize")
    s.add_argument("--run-dir", required=True)
    a = ap.parse_args()
    return {"pass": run_pass, "next": scan_next, "best": best_arm, "summarize": summarize}[a.cmd](a)


if __name__ == "__main__":
    sys.exit(main())
