#!/usr/bin/env python3
import argparse
import csv
import json
import re
import sys
from pathlib import Path
from statistics import mean

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "thirdparty_libs/cxl_kv_bench/scripts"))
from histogram_merge import MergedHistogram, parse_histogram_line, parse_system_stats_line


def unsupported(paths, vm_count=0, exit_code=0):
    flags = []
    for path in paths:
        text = path.read_text(errors="replace")
        flags.append(bool(re.search("^not support:", text, re.M)))
        if flags[-1] and (exit_code or "_exit_" in path.name or re.search(
                r"passed[.]|E2E_SYSTEM_STATS |E2E_BARRIER_TIME_US .*role=leader|"
                r"E2E_TRACE_PHASE_BEGIN|E2E_TRACE_REMOTE_EXIT .*rc=-?[1-9]", text)):
            raise ValueError(f"conflicting not support status: {path}")
    if not any(flags):
        return False
    nodes = {int(re.search(r"_node(\d+)[.]log$", path.name)[1]) for path in paths}
    if not all(flags) or nodes != set(range(vm_count or len(paths))) or len(nodes) != len(paths):
        raise ValueError("partial not support")
    return True


def merge_histograms(rows):
    merged = {}
    for row in rows:
        key = row["phase"], row["op"]
        merged.setdefault(key, MergedHistogram()).merge(
            MergedHistogram(row["bins"], row["count"], row["max_ns"])
        )
    return [dict(phase=phase, op=op, count=h.count, max_ns=h.max_ns,
                 bins=h.bins, **h.summary()) for (phase, op), h in sorted(merged.items()) if h.count]


def collect_metrics(log_dir, tag, vm_count=0, exit_code=0, **session):
    stats, histograms, rounds = [], [], {}
    for path in sorted(log_dir.glob("run_*_node*.log")):
        rnd = parse_round_from_name(path)
        node = int(re.search(r"_node(\d+)[.]log$", path.name)[1])
        rounds.setdefault(rnd, []).append(path)
        for line in path.read_text(errors="replace").splitlines():
            line = ANSI_RE.sub("", line).strip()
            if line.startswith("E2E_SYSTEM_STATS "):
                row = parse_system_stats_line(line)
                for key, value in row.items():
                    if key.startswith("phase_sim_") or key.endswith(("_bytes", "_count", "_hits", "_total", "_locks", "_us")):
                        if not str(value).isdecimal():
                            raise ValueError(f"invalid {key}")
                        row[key] = int(value)
                stats.append(row)
            elif line.startswith(tag + "_OP_LATENCY_HIST "):
                row = parse_histogram_line(line)
                histograms.append(row)
            else:
                continue
            if row["node"] != node:
                raise ValueError(f"node mismatch in {path}")
            row.update(session, round=rnd)
    flags = {unsupported(paths, vm_count, exit_code) for paths in rounds.values()}
    if len(flags) > 1:
        raise ValueError("inconsistent not support across rounds")
    return dict(status="NOT_SUPPORT" if True in flags else "CHECK_CLEAN",
                system_stats=stats, latency_summary_ns=merge_histograms(histograms))


def throughput(rows):
    grouped = {}
    for row in rows:
        if row.get("sample", "measured") != "measured":
            continue
        key = row["phase"], row["round"], row.get("session_index", 0)
        r = grouped.setdefault(key, dict(phase=key[0], round=key[1], session_index=key[2],
                                         ops_sum=0, duration_us_max=0))
        r["ops_sum"] += row.get("ops", row.get("op_count"))
        r["duration_us_max"] = max(r["duration_us_max"], row["duration_us"])
    totals = {}
    for r in grouped.values():
        us = r["duration_us_max"]
        r["cluster_throughput_ops_s"] = r["ops_sum"] * 1e6 / us if us else 0
        t = totals.setdefault(r["phase"], dict(ops_sum=0, duration_us_sum=0))
        t["ops_sum"] += r["ops_sum"]
        t["duration_us_sum"] += us
    for t in totals.values():
        us = t["duration_us_sum"]
        t["cluster_throughput_ops_s"] = t["ops_sum"] * 1e6 / us if us else 0
    return dict(round_throughput=list(grouped.values()), throughput=totals)


def append_metrics(path, data):
    with path.open("a") as stream:
        print("\n##", data["status"], file=stream)
        for name in ("round_throughput", "throughput", "latency_summary_ns", "system_stats"):
            print("\n###", "E2E_SYSTEM_STATS" if name == "system_stats" else name, "\n", file=stream)
            rows = data[name]
            if name == "throughput":
                rows = [dict(phase=k, **v) for k, v in rows.items()]
            for row in rows:
                print("-", " ".join(f"{k}={v}" for k, v in row.items() if k != "bins"), file=stream)


SUITES = {
    name: {"name": f"e2e_{name}", "prefix": f"e2e_{name}", "tag": tag}
    for name, tag in (
        ("kv_bench", "E2E_KV_BENCH"),
        ("latency_canary", "E2E_LATENCY_CANARY"),
    )
}

ANSI_RE = re.compile(r"\x1b\[[0-9;]*m")


def parse_round_from_name(path: Path) -> int:
    matched = re.search(r"run_(\d+)_", path.name)
    if not matched:
        raise ValueError(f"cannot parse round from {path}")
    return int(matched.group(1))


def collect_rows(log_dir: Path, suite):
    phase = re.compile(
        suite["tag"] + r"_PHASE_TIME_US node=(?P<node>\d+) phase=(?P<phase>\w+) "
        r"duration_us=(?P<duration_us>\d+) op_count=(?P<op_count>\d+)"
    )
    rows = []
    for path in sorted(log_dir.glob("run_*_node*.log")):
        rnd = parse_round_from_name(path)
        for match in phase.finditer(ANSI_RE.sub("", path.read_text(errors="replace"))):
            row = {k: v if k == "phase" else int(v) for k, v in match.groupdict().items()}
            if not path.name.endswith(f"_node{row['node']}.log"):
                raise ValueError(f"node mismatch in {path}")
            rows.append(dict(row, round=rnd))
    return rows


def write_csv(path: Path, rows):
    if not rows:
        path.write_text("")
        return
    with path.open("w", newline="") as handle:
        writer = csv.DictWriter(handle, fieldnames=list(rows[0].keys()))
        writer.writeheader()
        for row in rows:
            writer.writerow(
                {
                    key: ("unavailable" if value is None else value)
                    for key, value in row.items()
                }
            )


def summarize(rows, keys, fields):
    grouped = {}
    for row in rows:
        key = tuple(row[k] for k in keys)
        grouped.setdefault(key, []).append(row)
    out = []
    for key, group in sorted(grouped.items()):
        item = {k: v for k, v in zip(keys, key)}
        item["samples"] = len(group)
        for field in fields:
            values = [float(row[field]) for row in group if row.get(field) is not None]
            if not values:
                item[f"{field}_avg"] = "unavailable"
                item[f"{field}_max"] = "unavailable"
            else:
                item[f"{field}_avg"] = ("unavailable" if field.startswith("p") and len(values) > 1
                                        else mean(values))
                item[f"{field}_max"] = max(values)
        out.append(item)
    return out


def mean_round_op_count(phase_rows, phase):
    totals = {}
    for row in phase_rows:
        if row["phase"] != phase:
            continue
        totals[row["round"]] = totals.get(row["round"], 0) + int(row["op_count"])
    if not totals:
        return 0
    value = sum(totals.values()) / len(totals)
    return int(value) if value == int(value) else value


def summarize_round_phase_max(phase_rows, phases):
    counts = {phase: mean_round_op_count(phase_rows, phase) for phase in phases}
    by_round_phase = {}
    for row in phase_rows:
        key = (row["round"], row["phase"])
        by_round_phase[key] = max(by_round_phase.get(key, 0), int(row["duration_us"]))
    rows = []
    for phase in phases:
        op_count = counts[phase]
        values = [
            duration
            for (round_id, phase_name), duration in by_round_phase.items()
            if phase_name == phase and duration > 0
        ]
        if not values:
            continue
        avg_us = mean(values)
        ops_per_sec = 0.0
        if op_count is not None and avg_us > 0:
            ops_per_sec = op_count / (avg_us / 1_000_000.0)
        rows.append(
            {
                "phase": phase,
                "rounds": len(values),
                "round_max_duration_us_avg": avg_us,
                "round_max_duration_us_max": max(values),
                "op_count": op_count or 0,
                "ops_per_sec_from_avg_round_max": ops_per_sec,
            }
        )

    return rows


def artifact(out_dir: Path, suite, name: str) -> Path:
    return out_dir / f"{suite['prefix']}_{name}"


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--suite", required=True, choices=sorted(SUITES))
    parser.add_argument("log_dir", type=Path)
    parser.add_argument("--out-dir", type=Path, required=True)
    args = parser.parse_args()
    suite = SUITES[args.suite]

    phase_rows = collect_rows(args.log_dir, suite)
    meta = json.loads((args.out_dir / "run_meta.json").read_text())
    metrics = collect_metrics(args.log_dir, suite["tag"], meta["vm_count"], meta.get("runner_exit_code"))
    if not phase_rows and metrics["status"] != "NOT_SUPPORT":
        raise ValueError("missing phase timings")
    phase_summary = summarize(phase_rows, ["phase"], ["duration_us", "op_count"])
    rounds = summarize_round_phase_max(phase_rows, tuple(dict.fromkeys(r["phase"] for r in phase_rows)))
    payload = dict(**metrics, **throughput(phase_rows), phase_rows=phase_rows, run_meta=meta,
                   round_count=meta["rounds"], phase_summary=phase_summary, round_phase_max_summary=rounds)
    if meta.get("runner_exit_code"):
        payload["status"] = "HARNESS_INVALID"
    for name, rows in (("phase_rows", phase_rows), ("phase_summary", phase_summary),
                       ("summary", rounds), ("round_phase_max_summary", rounds),
                       ("memory_rows", metrics["system_stats"])):
        write_csv(artifact(args.out_dir, suite, name + ".csv"), rows)
    artifact(args.out_dir, suite, "summary.json").write_text(json.dumps(payload, indent=2) + "\n")
    md = artifact(args.out_dir, suite, "summary.md")
    md.write_text(f"# TIGON {suite['name']}\n")
    append_metrics(md, payload)


if __name__ == "__main__":
    main()
