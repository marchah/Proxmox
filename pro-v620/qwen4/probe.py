#!/usr/bin/env python3
"""Output probes for the CT 130 agent-serving test (runs/2026-12-09-agent-serving.md).

Runs on the Proxmox host against one llama-server and appends one JSONL row per probe:

    probe.py --url http://<ct-ip>:1234 --config split --rep 1 --out probes.jsonl
    probe.py --summarize probes.jsonl --reference ref-gpu1

Probes, all greedy (temperature 0, top_k 1), no prompt cache, thinking at the model's
default unless the probe says otherwise:

  code      a Python function with tests
  prose     an explanation
  tool      a coding-agent turn with read_file and run_command: must return a parseable call
  image     a screenshot of a pytest failure (fixtures/terminal-failure.png): must name the
            failing test, its file and its line
  nothink   the code prompt with reasoning_effort "off": the answer must come without thinking

A probe fails when its thinking does not end (finish "length"), its answer is empty, the
text holds "////" (llama.cpp #33862), or its check fails. --summarize compares each
configuration's content and reasoning hashes with the reference configuration's first rep.
"""
from __future__ import annotations

import argparse
import base64
import hashlib
import json
import pathlib
import sys
import time
import urllib.error
import urllib.request

HERE = pathlib.Path(__file__).resolve().parent
MAX_TOKENS = 16384

CODE = ("Write a Python function merge_intervals(intervals: list[tuple[int, int]]) -> "
        "list[tuple[int, int]] that merges overlapping or touching closed intervals and returns "
        "them sorted. Include a docstring and three pytest tests, one of them for an empty list.")
PROSE = ("Explain to a new engineer why a memory-bandwidth-bound workload stops getting faster "
         "when you add CPU cores. Use concrete numbers and one analogy, in under 250 words.")
TOOL_PROMPT = ("The test tests/test_ttl_cache.py::test_expiry fails in this repository. Find out "
               "why. Use the tools; do not guess the file contents.")
TOOLS = [
    {"type": "function", "function": {
        "name": "read_file", "description": "Read a file from the repository",
        "parameters": {"type": "object", "properties": {"path": {"type": "string"}},
                       "required": ["path"]}}},
    {"type": "function", "function": {
        "name": "run_command", "description": "Run a shell command in the repository root",
        "parameters": {"type": "object", "properties": {"command": {"type": "string"}},
                       "required": ["command"]}}},
]
IMAGE_PROMPT = ("This is a screenshot of a test run. Which test failed, in which file and at which "
                "line? What size did the cache report, and what was expected? Then give the most "
                "likely bug in TTLCache in one sentence.")
IMAGE_MUST = ("test_expiry", "test_ttl_cache.py", "42")


def post(url: str, body: dict, timeout: int = 3600) -> tuple[dict, float]:
    req = urllib.request.Request(url + "/v1/chat/completions", data=json.dumps(body).encode(),
                                 headers={"Content-Type": "application/json"})
    t0 = time.monotonic()
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            out = json.load(r)
    except urllib.error.HTTPError as e:
        out = {"error": {"status": e.code, "body": e.read().decode(errors="replace")[:2000]}}
    except (urllib.error.URLError, TimeoutError, ConnectionError) as e:
        # The server went away (a crash, or the thermal guard): a failed row, not a dead run.
        out = {"error": {"status": None, "body": repr(e)}}
    return out, time.monotonic() - t0


def sha(text: str) -> str:
    return hashlib.sha256(text.encode()).hexdigest()[:16]


def calls_hash(calls: list) -> str | None:
    """Tool calls by name and arguments; llama.cpp gives each call a random id."""
    if not calls:
        return None
    return sha(json.dumps([[c.get("function", {}).get("name"), c.get("function", {}).get("arguments")]
                           for c in calls]))


def distinct4(text: str) -> float:
    w = text.split()
    grams = [tuple(w[i:i + 4]) for i in range(len(w) - 3)]
    return round(len(set(grams)) / len(grams), 3) if grams else 1.0


def probe(url: str, name: str) -> dict:
    body: dict = {"max_tokens": MAX_TOKENS, "temperature": 0, "top_k": 1, "cache_prompt": False,
                  "stream": False}
    if name == "code":
        body["messages"] = [{"role": "user", "content": CODE}]
    elif name == "nothink":
        body["messages"] = [{"role": "user", "content": CODE}]
        body["reasoning_effort"] = "off"
    elif name == "prose":
        body["messages"] = [{"role": "user", "content": PROSE}]
    elif name == "tool":
        body["messages"] = [{"role": "user", "content": TOOL_PROMPT}]
        body["tools"] = TOOLS
    elif name == "image":
        png = base64.b64encode((HERE / "fixtures" / "terminal-failure.png").read_bytes()).decode()
        body["messages"] = [{"role": "user", "content": [
            {"type": "image_url", "image_url": {"url": "data:image/png;base64," + png}},
            {"type": "text", "text": IMAGE_PROMPT}]}]
    out, wall = post(url, body)
    row: dict = {"probe": name, "wall_s": round(wall, 2)}
    if "error" in out or "choices" not in out:
        row.update(ok=False, why="http error", error=out.get("error", out))
        return row
    choice = out["choices"][0]
    msg = choice.get("message") or {}
    content = msg.get("content") or ""
    reasoning = msg.get("reasoning_content") or ""
    calls = msg.get("tool_calls") or []
    t = out.get("timings") or {}
    row.update(
        finish=choice.get("finish_reason"), prompt_n=t.get("prompt_n"),
        prompt_tps=t.get("prompt_per_second"), predicted_n=t.get("predicted_n"),
        decode_tps=t.get("predicted_per_second"), content_chars=len(content),
        reasoning_chars=len(reasoning), content_sha=sha(content), reasoning_sha=sha(reasoning),
        calls_sha=calls_hash(calls),
        distinct4=distinct4(content), reasoning_distinct4=distinct4(reasoning),
        slashes="////" in content or "////" in reasoning, content=content, reasoning=reasoning,
        tool_calls=calls)
    why = []
    if row["slashes"]:
        why.append("////")
    if name == "tool":
        try:
            ok_calls = bool(calls) and all(
                c["function"]["name"] in ("read_file", "run_command")
                and isinstance(json.loads(c["function"]["arguments"]), dict) for c in calls)
        except (KeyError, TypeError, ValueError):
            ok_calls = False
        if choice.get("finish_reason") != "tool_calls" or not ok_calls:
            why.append("no parseable tool call")
    else:
        if choice.get("finish_reason") != "stop":
            why.append("finish %s" % choice.get("finish_reason"))
        if not content.strip():
            why.append("empty content")
    if name == "image":
        missing = [m for m in IMAGE_MUST if m not in content]
        if missing:
            why.append("image answer lacks " + ", ".join(missing))
    if name == "nothink" and reasoning.strip():
        why.append("thought despite reasoning_effort off")
    row.update(ok=not why, why="; ".join(why) or None)
    return row


def run(a: argparse.Namespace) -> int:
    url = a.url.rstrip("/")
    props = {}
    try:
        with urllib.request.urlopen(url + "/props", timeout=30) as r:
            p = json.load(r)
        props = {"model_path": p.get("model_path"), "total_slots": p.get("total_slots"),
                 "n_ctx": (p.get("default_generation_settings") or {}).get("n_ctx"),
                 "build_info": p.get("build_info")}
    except (urllib.error.URLError, ValueError):
        pass
    post(url, {"messages": [{"role": "user", "content": "Say hello."}], "max_tokens": 64,
               "reasoning_effort": "off"})  # warm-up: shader compilation
    with open(a.out, "a", encoding="utf-8") as f:
        for name in a.probes.split(","):
            row = probe(url, name)
            row.update(config=a.config, rep=a.rep, server=a.server, url=url, props=props,
                       ts=time.time())
            f.write(json.dumps(row) + "\n")
            f.flush()
            print("  %-8s %-6s %-10s n=%-6s decode=%-6s %s" % (
                a.config, name, "ok" if row["ok"] else "FAIL", row.get("predicted_n"),
                round(row.get("decode_tps") or 0, 1), row.get("why") or ""), flush=True)
    return 0


def summarize(a: argparse.Namespace) -> int:
    rows = [json.loads(line) for line in open(a.summarize, encoding="utf-8") if line.strip()]
    for r in rows:  # rows written before calls_hash hashed the random call ids too
        if r.get("tool_calls"):
            r["calls_sha"] = calls_hash(r["tool_calls"])
    ref = {}
    for r in rows:
        if r["config"] == a.reference and r["rep"] == min(
                x["rep"] for x in rows if x["config"] == a.reference):
            ref[r["probe"]] = r
    print("| Config | Server | Rep | Probe | OK | Finish | Tokens | Same text as %s | Note |" % a.reference)
    print("| --- | --- | ---: | --- | --- | --- | ---: | --- | --- |")
    for r in rows:
        base = ref.get(r["probe"])
        if base is None or "content_sha" not in r:
            same = "-"
        else:
            keys = ("content_sha", "reasoning_sha", "calls_sha")
            same = "yes" if all(r.get(k) == base.get(k) for k in keys) else "no"
        print("| %s | %s | %s | %s | %s | %s | %s | %s | %s |" % (
            r["config"], r.get("server") or "", r["rep"], r["probe"], "yes" if r["ok"] else "**no**",
            r.get("finish", "-"), r.get("predicted_n", "-"), same, r.get("why") or ""))
    return 0


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--url")
    ap.add_argument("--config")
    ap.add_argument("--server", default="")
    ap.add_argument("--rep", type=int)
    ap.add_argument("--out")
    ap.add_argument("--probes", default="code,prose,tool,image,nothink")
    ap.add_argument("--summarize", help="probes JSONL to tabulate instead of probing")
    ap.add_argument("--reference", default="ref-gpu1")
    a = ap.parse_args()
    if a.summarize:
        return summarize(a)
    if not (a.url and a.config and a.rep and a.out):
        ap.error("--url, --config, --rep and --out are required to probe")
    return run(a)


if __name__ == "__main__":
    sys.exit(main())
