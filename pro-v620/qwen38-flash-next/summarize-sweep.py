#!/usr/bin/env python3
"""Reduce a placement-sweep output directory to one Markdown table.

Rows are configs: an n_cpu_moe placement, plus a --moe-cache-mib size when the sweep set
one. The point of the table is the trade the sweep exists to settle: VRAM handed back to a
second model versus decode lost. So "free VRAM" sits next to the decode medians, and the
versatility column is decode per GB given up. Cache rows add the decode hit rate, and every
row its hottest DIMM, since the BMC caps memory bandwidth at 66 °C.
"""
import json, pathlib, statistics, sys


def med(xs):
    return round(statistics.median(xs), 1) if xs else None


def contract_failures(contract):
    """Check every response, including older probes without contract_ok."""
    failed = []
    for name, check in contract.items():
        content = check.get("content") or ""
        leaked = check.get("think_leaked_into_content", "<think>" in content or "</think>" in content)
        # Strata honours a caller's effort: those efforts' replies may reason (reasoning_allowed).
        reasoned = check.get("reasoning_chars") and not check.get("reasoning_allowed")
        if not check.get("ok", check.get("harmless", False)) or leaked or reasoned:
            failed.append(name)
    return failed


def main():
    d = pathlib.Path(sys.argv[1])
    manifest, manifest_error = {}, None
    mp = d / "manifest.json"
    if mp.exists():
        try:
            manifest = json.loads(mp.read_text())
        except Exception as e:
            manifest_error = e

    # Group the per-round files by cell: its label, or for sweeps that predate labels its
    # placement plus cache spec.
    by, prompt_tokens = {}, {}
    for f in sorted(d.glob("*-r*.json")):
        try:
            j = json.loads(f.read_text())
        except Exception:
            continue
        pl = j.get("placement") or {}
        if pl.get("label"):
            key = pl["label"]
        elif pl.get("n_cpu_moe") is not None:
            key = (pl["n_cpu_moe"], pl.get("moe_cache_spec") or "")
        else:
            continue
        g = by.setdefault(key, {"decode": {}, "prefill": {}, "accept": {}, "vram": [], "free": [],
                                "gtt": [], "spill": False, "degen": False,
                                "disagree": False, "errors": 0, "cache_mib": [],
                                "hit": [], "dimm": [], "capped": 0, "cache_inactive": 0,
                                "shas": {}, "load_failed": 0, "load_s": [], "gpus": None,
                                "cell": pl.get("cell"), "conc": [], "turns": [], "mem": [], "util": [],
                                "contracts": [], "loaded_passes": 0,
                                "engine_faults": 0, "residency_missing": 0})
        if pl.get("load_failed"):
            g["load_failed"] += 1
            continue
        g["loaded_passes"] += 1
        # Legacy probes keep exceptions only in rows; new probes also count them.
        # Count once, and do not let an all-failed request set look like an output pass.
        g["errors"] += max(sum(bool(r.get("error")) for r in j.get("rows", [])),
                           j.get("failed_requests") or 0, int(bool(j.get("error"))))
        if not j.get("summary") and not j.get("error") and not j.get("rows"):
            g["errors"] += 1
        if pl.get("load_s") is not None:
            g["load_s"].append(pl["load_s"])
        g["gpus"] = pl.get("gpus", g["gpus"])
        if pl.get("active_card"):
            g.setdefault("cards", set()).add(pl["active_card"])
        if pl.get("utilization"):
            g["util"].append(pl["utilization"])
        if pl.get("ct_mem_mib"):
            g["mem"].append((pl["ct_mem_mib"], pl["ct_anon_mib"], pl["ct_file_mib"]))
        if pl.get("concurrency"):
            g["conc"].append(pl["concurrency"])
        if pl.get("turns"):
            g["turns"].append(pl["turns"])
        g["vram"].append(pl.get("vram_total_mib") or 0)
        g["free"].append(pl.get("vram_free_for_a_guest_mib") or 0)
        g["gtt"].append(max(pl.get("gpu1_gtt_mib") or 0, pl.get("gpu2_gtt_mib") or 0))
        g["spill"] |= bool(pl.get("possible_gtt_spill"))
        # Strata cells only: engine stall or non-finite lines, and cards whose VRAM residency was
        # not read. Both leave the measurements in place and the run unusable.
        g["engine_faults"] += bool(pl.get("engine_faults"))
        g["residency_missing"] += bool(pl.get("residency_missing"))
        g["degen"] |= bool(j.get("any_degenerate"))
        g["disagree"] |= (j.get("all_reps_agree") is False)
        if pl.get("moe_cache_spec"):
            mc = pl.get("moe_cache") or {}
            g["cache_mib"].append(pl.get("moe_cache_mib") or 0)
            if (mc.get("small") or {}).get("hit_rate_pct") is not None:
                g["hit"].append(mc["small"]["hit_rate_pct"])
            # The size line is printed only when the cache is allocated.
            if (pl.get("moe_cache_mib") or 0) > 0 and "size_mib" not in mc:
                g["cache_inactive"] += 1
        if pl.get("dimm_max_c"):
            g["dimm"].append(pl["dimm_max_c"])
        g["capped"] += pl.get("dimm_samples_at_cap") or 0
        for k, v in (j.get("summary") or {}).items():
            if v.get("prompt_n"):
                prompt_tokens.setdefault(k.split("/")[0], []).append(v["prompt_n"])
            # Each pass is one rep; the reps of a cell are its passes.
            if v.get("sha"):
                g["shas"].setdefault(k, set()).add(v["sha"])
            if v.get("decode_tps_median"):
                g["decode"].setdefault(k, []).append(v["decode_tps_median"])
            if v.get("prefill_tps_median"):
                g["prefill"].setdefault(k, []).append(v["prefill_tps_median"])
            if v.get("accept_pct_median") is not None:
                g["accept"].setdefault(k, []).append(v["accept_pct_median"])
        if j.get("contract"):
            g["contracts"].append((f.name, contract_failures(j["contract"])))

    if not by:
        print("No parsable sweep results in %s" % d)
        return

    order = [c["label"] for c in manifest.get("cells") or []]
    def sort_key(key):
        if isinstance(key, str):
            return (0, order.index(key) if key in order else len(order), key)
        return (1, key)
    keys = sorted(by, key=sort_key)
    # By depth as a number, then class: as text, d165000 sorts before d44000.
    cells = sorted({k for g in by.values() for k in g["decode"]},
                   key=lambda c: (int(c.split("/")[0].lstrip("d")), c))
    depths = sorted({c.split("/")[0] for c in cells},
                    key=lambda s: int(s.lstrip("d")))

    # Sweeps from before the manifest named its model were all Flash-Next. The notes below
    # that explain a mechanism print only for the model that has it.
    flash_next = manifest.get("model") in (None, "qwen3.8-flash-next")
    print("# %s placement sweep\n" % (manifest.get("model") or "Qwen3.8-Flash-Next"))
    if manifest_error:
        print("⚠️ `manifest.json` is unreadable (%s), so the run header is missing.\n" % manifest_error)
    if manifest:
        engine = manifest.get("engine") or "llama.cpp `%s`" % str(manifest.get("llamacpp_dir", "")).rsplit("/", 1)[-1]
        print("`ctx %s` · `parallel %s` · `%s reps` · `n_predict %s` · depths `%s` · "
              "%s · %s GiB host RAM · %s\n" % (
                  manifest.get("ctx"), manifest.get("parallel"), manifest.get("reps"),
                  manifest.get("n_predict"), manifest.get("depths"),
                  ("%d cells" % len(manifest["cells"])) if manifest.get("cells")
                  else ("ONE GPU" if manifest.get("one_gpu") else "two GPUs"),
                  manifest.get("host_ram_gib"), engine))
        if manifest.get("drop_caches"):
            print("Every load was cold: the host page cache was dropped before each one.\n")
        if manifest.get("probe_classes"):
            print("Prompt classes: `%s` only.\n" % manifest["probe_classes"])
        if manifest.get("probe_chat"):
            print("Requests went through the chat template (`/v1/chat/completions`), not raw "
                  "`/completion`: compare only with other chat-mode sweeps.\n")
    # A depth label is the probe's target; the filler tokenizes at about 5.5 characters per
    # token, so d8000 is a ~5,800-token prompt. Quote the measured size, not the label.
    if any(dep != "d0" for dep in prompt_tokens):
        print("Measured prompt tokens per depth label, median: " + " · ".join(
            "%s = %d" % (dep, statistics.median(prompt_tokens[dep]))
            for dep in depths if dep in prompt_tokens) + "\n")

    def label(key):
        if isinstance(key, str):
            mib = med(by[key]["cache_mib"])
            return key + (" (cache %d MiB)" % mib if mib else "")
        n, spec = key
        if not spec:
            return "%d" % n
        mib = med(by[key]["cache_mib"])
        how = {"auto": " (auto)"}.get(spec, " (leaves %s MiB free)" % spec[5:] if spec.startswith("leave") else "")
        return "%d + cache %s MiB%s" % (n, "%d" % mib if mib is not None else "?", how)

    # --- the cells ----------------------------------------------------------------
    if any(isinstance(k, str) for k in keys):
        print("Load time to `/health`; container memory after load, median GiB: total "
              "(anonymous / page cache).\n")
        print("| cell | settings | GPUs | load, s | container memory, GiB |")
        print("|---|---|---:|---:|---:|")
        for key in keys:
            g = by[key]
            settings = " ".join("%s=%s" % kv for kv in (g["cell"] or {}).items())
            mem = "—"
            if g["mem"]:
                cur, anon, fil = (med([m[i] / 1024 for m in g["mem"]]) for i in range(3))
                mem = "%.1f (%.1f / %.1f)" % (cur, anon, fil)
            gpus = "%s" % g["gpus"] if g["gpus"] is not None else "—"
            if g.get("cards"):
                gpus += " (%s)" % ", ".join("`%s`" % c[5:] for c in sorted(g["cards"]))
            print("| %s | `%s` | %s | %s | %s |" % (key, settings or "-", gpus,
                                                  "%.0f" % med(g["load_s"]) if g["load_s"] else "—", mem))
        print()

    # --- the decision table -------------------------------------------------------
    hdr = (["config", "VRAM used", "free for a guest", "max GTT", "decode hit rate",
            "hottest DIMM"] + ["decode " + c for c in cells] + ["flags"])
    print("| " + " | ".join(hdr) + " |")
    print("|" + "|".join(["---"] * len(hdr)) + "|")

    base_free = None
    rows_for_tradeoff = []
    for key in keys:
        g = by[key]
        vram = med(g["vram"]) or 0
        free = med(g["free"]) or 0
        flags = []
        if g["spill"]:
            flags.append("⚠️ GTT spill")
        if g["degen"]:
            flags.append("🔴 degenerate output")
        if g["engine_faults"]:
            flags.append("🔴 engine stall or non-finite logits in %d run(s)" % g["engine_faults"])
        if g["residency_missing"]:
            flags.append("⚠️ VRAM residency not measured in %d run(s)" % g["residency_missing"])
        split = sorted(k for k, s in g["shas"].items() if len(s) > 1)
        if g["disagree"] or split:
            flags.append("⚠️ reps disagree" + (" (%s)" % ", ".join(split) if split else ""))
        if g["errors"]:
            flags.append("🔴 %d probe error(s)" % g["errors"])
        contract_failed = sum(bool(failed) for _, failed in g["contracts"])
        if contract_failed:
            flags.append("🔴 chat contract failed in %d pass(es)" % contract_failed)
        if len(g["contracts"]) < g["loaded_passes"]:
            flags.append("⚠️ chat contract not checked in %d pass(es)" % (
                g["loaded_passes"] - len(g["contracts"])))
        if g["load_failed"]:
            flags.append("🔴 load failed in %d run(s)" % g["load_failed"])
        if g["cache_inactive"]:
            flags.append("🔴 cache not active in %d run(s)" % g["cache_inactive"])
        if g["capped"]:
            flags.append("🔴 DIMM at 66 °C in %d sample(s): bandwidth capped, row invalid" % g["capped"])
        cellvals = [med(g["decode"].get(c, [])) for c in cells]
        hit = med(g["hit"])
        print("| %s | %.1f GiB | **%.1f GiB** | %d MiB | %s | %s | %s | %s |" % (
            label(key), vram / 1024, free / 1024, med(g["gtt"]) or 0,
            ("%.1f%%" % hit) if hit is not None else "—",
            ("%d °C" % max(g["dimm"])) if g["dimm"] else "—",
            " | ".join("%.1f" % v if v else "—" for v in cellvals),
            ", ".join(flags) or "ok"))
        overall = [v for v in cellvals if v]
        # Keep failed/invalid measurements visible above, but do not choose one as
        # the fastest reference or quote its performance trade as a usable option.
        invalid = (g["errors"] or g["load_failed"] or g["spill"] or g["degen"]
                   or g["disagree"] or split or g["capped"] or g["cache_inactive"] or contract_failed
                   or g["engine_faults"] or g["residency_missing"])
        if overall and not invalid:
            rows_for_tradeoff.append((label(key), free / 1024, med(overall)))

    # --- what it decides ----------------------------------------------------------
    if len(rows_for_tradeoff) >= 2:
        # the fastest placement is the reference; everything else trades decode for VRAM
        ref = max(rows_for_tradeoff, key=lambda r: r[2])
        print("\n## The trade, against the fastest placement\n")
        print("Reference: `%s` at **%.1f t/s** with %.1f GiB free.\n"
              % (ref[0], ref[2], ref[1]))
        print("| config | decode | vs fastest | extra VRAM freed | cost per GB freed |")
        print("|---|---:|---:|---:|---:|")
        for n, free, dec in rows_for_tradeoff:
            dgb = free - ref[1]
            loss = dec - ref[2]
            per = ("%.2f t/s per GiB" % (abs(loss) / dgb)) if dgb > 0.05 else "—"
            print("| %s | %.1f t/s | %+.1f%% | %+.1f GiB | %s |" % (
                n, dec, 100.0 * loss / ref[2] if ref[2] else 0, dgb, per))

    # --- depth effect -------------------------------------------------------------
    if len(depths) > 1:
        print("\n## Decode versus context depth\n")
        if flash_next:
            print("The QSA indexer rescored block summaries over the whole cached context "
                  "every token until llama.cpp #28699 (an open draft), so depth is a real "
                  "axis here — a short-prompt number is not this model's throughput.\n")
        else:
            print("Decode per depth: a short-prompt number is not the throughput at depth.\n")
        print("| config | " + " | ".join(depths) + " |")
        print("|" + "|".join(["---"] * (len(depths) + 1)) + "|")
        for key in keys:
            g = by[key]
            vals = []
            for dep in depths:
                xs = [v for c, vv in g["decode"].items() if c.startswith(dep + "/") for v in vv]
                vals.append("%.1f" % med(xs) if xs else "—")
            print("| %s | %s |" % (label(key), " | ".join(vals)))

    # --- prefill ------------------------------------------------------------------
    deep = [dep for dep in depths if dep != "d0"]
    if deep:
        print("\n## Prefill versus context depth\n")
        if flash_next:
            print("Prefill is this model's binding constraint. The MoE cache serves only "
                  "batches of up to 32 tokens, so a cache row's prefill shows what its extra "
                  "CPU layers cost.\n")
        print("| config | " + " | ".join("prefill " + dep for dep in deep) + " |")
        print("|" + "|".join(["---"] * (len(deep) + 1)) + "|")
        for key in keys:
            g = by[key]
            vals = []
            for dep in deep:
                xs = [v for c, vv in g["prefill"].items() if c.startswith(dep + "/") for v in vv]
                vals.append("%.1f" % med(xs) if xs else "—")
            print("| %s | %s |" % (label(key), " | ".join(vals)))

    # --- concurrency --------------------------------------------------------------
    if any(by[k]["conc"] for k in keys):
        print("\n## Concurrency\n")
        print("Medians across passes, conditional on every stream completing with valid output. "
              "Per-stream is what one user sees; wall aggregate includes the slowest stream's "
              "tail. Failed rounds remain in the flags; these rates do not establish serving "
              "reliability.\n")
        print("| cell | streams | slots | ctx/slot | per-stream t/s | aggregate t/s | wall aggregate t/s | flags |")
        print("|---|---:|---:|---:|---:|---:|---:|---|")
        for key in keys:
            c = [x for x in by[key]["conc"] if "error" not in x]
            failed = len(by[key]["conc"]) - len(c)
            if not by[key]["conc"]:
                continue
            if not c:
                print("| %s | | | | | | | 🔴 probe failed in %d pass(es) |" % (label(key), failed))
                continue
            f = ["🔴 probe failed in %d pass(es)" % failed] if failed else []
            if any(x.get("any_degenerate") for x in c):
                f.append("🔴 degenerate")
            if any(x.get("total_failed") for x in c):
                rounds = sum(x.get("reps") or 1 for x in c)
                whole = sum(x["complete_rounds"] for x in c if x.get("complete_rounds") is not None)
                f.append("🔴 failed requests" if not any("complete_rounds" in x for x in c) else
                         "🔴 failed requests: %d of %d rounds complete" % (whole, rounds))
            if any((x.get("total_slots") or 0) < (x.get("streams") or 0) for x in c):
                f.append("⚠️ fewer slots than streams")
            print("| %s | %s | %s | %s | %s | %s | %s | %s |" % (
                label(key), c[0].get("streams"), c[0].get("total_slots"), c[0].get("n_ctx_per_slot"),
                med([x["per_stream_tps"] for x in c if x.get("per_stream_tps")]),
                med([x["aggregate_tps"] for x in c if x.get("aggregate_tps")]),
                med([x["wall_aggregate_tps"] for x in c if x.get("wall_aggregate_tps")]),
                ", ".join(f) or "ok"))

    # --- turns --------------------------------------------------------------------------
    if any(by[k]["turns"] for k in keys):
        sizes = sorted({int(z) for k in keys for t in by[k]["turns"] for z in (t.get("summary") or {})})
        print("\n## Turns\n")
        print("Prefill of new text appended to a cached context (turn-probe.py), the cost one "
              "agent turn pays. Per size, the median prompt time in seconds across passes; the "
              "fit is prompt_s = fixed + per_token × new tokens over every row of a pass. A "
              "pass with a failed or uncached request is flagged and left out.\n")
        hdr = ["cell", "context tokens"] + ["%d new" % z for z in sizes] + ["fixed, s", "per token, ms", "flags"]
        print("| " + " | ".join(hdr) + " |")
        print("|" + "|".join(["---"] + ["---:"] * (len(hdr) - 2) + ["---"]) + "|")
        for key in keys:
            ts_ = by[key]["turns"]
            if not ts_:
                continue
            # A failed pass still summarizes its good rows; those are a subset, not the cell.
            good = [t for t in ts_ if t.get("summary") and not t.get("error")
                    and not t.get("failed_requests")]
            flags = []
            failed = sum(t.get("failed_requests") or 0 for t in ts_)
            if failed:
                flags.append("🔴 %d failed or uncached request(s)" % failed)
            if len(good) < len(ts_):
                flags.append("🔴 %d pass(es) left out" % (len(ts_) - len(good)))
            vals = []
            for z in sizes:
                xs = [t["summary"][str(z)]["prompt_s_median"] for t in good if str(z) in t["summary"]]
                vals.append("%.2f" % med(xs) if xs else "—")
            fixed = [t["fit"]["fixed_s"] for t in good if t.get("fit")]
            slope = [t["fit"]["per_token_ms"] for t in good if t.get("fit")]
            ctx = [t["context_tokens"] for t in good if t.get("context_tokens")]
            print("| %s | %s | %s | %s | %s | %s |" % (
                label(key), med(ctx) if ctx else "—", " | ".join(vals),
                "%.2f" % med(fixed) if fixed else "—", "%.2f" % med(slope) if slope else "—",
                ", ".join(flags) or "ok"))

    # --- draft acceptance ------------------------------------------------------------
    if any(by[k]["accept"] for k in keys):
        conc_any = any(x.get("accept_pct") is not None for k in keys for x in by[k]["conc"])
        print("\n## Draft acceptance\n")
        print("Accepted draft tokens as a percentage of drafted ones, median across passes. "
              "Judge a speculative cell by acceptance as well as speed: the same acceptance "
              "at a different speed means the workload moved, not the drafter. Cells "
              "without speculation are the controls.\n")
        hdr = ["config"] + cells + (["streams"] if conc_any else [])
        print("| " + " | ".join(hdr) + " |")
        print("|" + "|".join(["---"] * len(hdr)) + "|")
        for key in keys:
            g = by[key]
            vals = ["%.1f%%" % med(g["accept"][c]) if g["accept"].get(c) else "—" for c in cells]
            if conc_any:
                xs = [x["accept_pct"] for x in g["conc"] if x.get("accept_pct") is not None]
                vals.append("%.1f%%" % med(xs) if xs else "—")
            print("| %s | %s |" % (label(key), " | ".join(vals)))

    # --- utilization -------------------------------------------------------------
    if any(by[k]["util"] for k in keys):
        print("\n## Utilization\n")
        print("Medians of 1 s samples across passes, per phase: prefill is the deep requests' "
              "prompt time, decode their generation, streams the concurrency probe, turns the "
              "turn probe. "
              "`gpu_busy_percent` counts any queued work, so it reads high at a fraction of the "
              "250 W power cap; power and sclk show how hard a card works. Two-card cells list "
              "each card. CPU is cores in use by the container.\n")
        print("| cell | phase | GPU busy % | power, W | sclk, MHz | VRAM busy % | max junction, °C | CPU cores |")
        print("|---|---|---:|---:|---:|---:|---:|---:|")
        for key in keys:
            us = by[key]["util"]
            for phase in ("prefill", "decode", "streams", "turns"):
                ps = [u[phase] for u in us if u.get(phase)]
                if not ps:
                    continue
                cards = sorted({c for p_ in ps for c in p_ if c.startswith("0000:")})
                def col(field, agg=statistics.median):
                    vals = []
                    for c in cards:
                        xs = [p_[c][field] for p_ in ps if c in p_ and p_[c][field] is not None]
                        vals.append("%d" % agg(xs) if xs else "—")
                    return " / ".join(vals)
                cores = [p_["cpu_cores"] for p_ in ps if p_.get("cpu_cores") is not None]
                print("| %s | %s | %s | %s | %s | %s | %s | %s |" % (
                    label(key), phase, col("busy_pct"), col("power_w"), col("sclk_mhz"),
                    col("mem_busy_pct"), col("junction_max_c", max),
                    "%.1f" % statistics.median(cores) if cores else "—"))

    # --- the template contract ----------------------------------------------------
    print("\n## Template contract\n")
    print("Coverage is per cell and loaded pass. A pass succeeds only when bare chat and "
          "every effort return non-empty, clean content with no reasoning block, except for the "
          "efforts a Strata sweep lets reason, and any tool call parses. Older "
          "sweeps checked only their first loaded cell; untested cells remain unverified.\n")
    print("| cell | loaded passes checked | passed | failures |")
    print("|---|---:|---:|---|")
    for key in keys:
        g = by[key]
        checked = len(g["contracts"])
        passed = sum(not failed for _, failed in g["contracts"])
        failures = "; ".join("`%s`: %s" % (name, ", ".join(failed))
                             for name, failed in g["contracts"] if failed)
        print("| %s | %d/%d | %d | %s |" % (
            label(key), checked, g["loaded_passes"], passed,
            failures or ("none" if checked else "not checked")))

    print("\n---\n*Generated by `summarize-sweep.py` from `%s`.*" % d)


if __name__ == "__main__":
    main()
