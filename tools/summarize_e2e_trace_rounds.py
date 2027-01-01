#!/usr/bin/env python3
import argparse
import csv
import json
import re
import sys
from pathlib import Path
from statistics import mean

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
from summarize_e2e_perf import append_metrics, collect_metrics, merge_histograms, throughput, unsupported

TRACE_RE = re.compile(
    r"E2E_TRACE_TIME_US phase=(?P<phase>\S+) node=(?P<node>\d+) "
    r"ops=(?P<ops>\d+) duration_us=(?P<duration_us>\d+) "
    r"trace_first=(?P<trace_first>\d+) trace_workers=(?P<trace_workers>\d+) "
    r"batch_ops=(?P<batch_ops>\d+)"
)
PHASE_BEGIN_RE = re.compile(
    r"E2E_TRACE_PHASE_BEGIN index=(?P<index>\d+) phase=(?P<phase>\S+) "
    r"round=(?P<round>\d+) sample=(?P<sample>\S+) node=(?P<node>\d+)"
)
PHASE_DONE_RE = re.compile(
    r"E2E_TRACE_PHASE_DONE index=(?P<index>\d+) phase=(?P<phase>\S+) "
    r"round=(?P<round>\d+) sample=(?P<sample>\S+) node=(?P<node>\d+) "
    r"elapsed_ms=(?P<elapsed_ms>\d+)"
)


def write_summary(log_dir: Path, out_dir: Path, vm_count=0, exit_code=0, **session):
    out_dir.mkdir(parents=True, exist_ok=True)
    trace_rows, pass_rows = collect(log_dir)
    metrics = collect_metrics(log_dir, "E2E_TRACE", vm_count, exit_code, **session)
    for row in trace_rows:
        row.update(session)
    if not trace_rows and metrics["status"] != "NOT_SUPPORT":
        raise ValueError(f"no E2E_TRACE_TIME_US rows found in {log_dir}")
    trace_summary = summarize_trace(trace_rows)
    round_summary = summarize_rounds(trace_rows, pass_rows)
    write_csv(out_dir / "e2e_trace_rows.csv", trace_rows)
    write_csv(out_dir / "e2e_trace_pass_rows.csv", pass_rows)
    write_csv(out_dir / "e2e_trace_summary.csv", trace_summary)
    write_csv(out_dir / "e2e_trace_round_summary.csv", round_summary)
    data = dict(**metrics, **throughput(trace_rows), trace_rows=trace_rows, pass_rows=pass_rows,
                trace_summary=trace_summary, round_summary=round_summary, **session)
    (out_dir / "e2e_trace_summary.json").write_text(json.dumps(data, indent=2, sort_keys=True) + "\n")
    write_markdown(out_dir / "e2e_trace_summary.md", trace_summary, round_summary)
    append_metrics(out_dir / "e2e_trace_summary.md", data)
    print(f"wrote {out_dir / 'e2e_trace_summary.md'}")
    return trace_rows, pass_rows


def read_session_plan(path: Path):
    phases = []
    for line_number, line in enumerate(path.read_text().splitlines(), 1):
        fields = line.split("\t")
        if len(fields) != 3:
            raise ValueError(f"malformed session plan row {line_number}")
        phase, round_text, sample = fields
        if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]*", phase):
            raise ValueError(f"invalid phase at session plan row {line_number}")
        if not re.fullmatch(r"[1-9][0-9]*", round_text):
            raise ValueError(f"invalid round at session plan row {line_number}")
        if sample not in {"warmup", "measured"}:
            raise ValueError(f"invalid sample at session plan row {line_number}")
        phases.append(
            {
                "index": len(phases),
                "phase": phase,
                "round": int(round_text),
                "sample": sample,
            }
        )
    if not phases:
        raise ValueError("session plan is empty")
    return phases


def parse_session_log(path: Path, node: int, phases):
    segments = {}
    counts = {}
    elapsed = {}
    trace_counts = {}
    pass_counts = {}
    errors = {}
    global_errors = []
    preamble = []
    current_index = None
    current_done = False
    next_index = 0

    def add_error(index, message):
        if 0 <= index < len(phases):
            errors.setdefault(index, []).append(f"node{node}: {message}")
        else:
            global_errors.append(f"node{node}: {message}")

    def check_metadata(marker, index):
        if not 0 <= index < len(phases):
            add_error(index, "marker index outside plan")
            return None
        expected = phases[index]
        valid = not (
            marker["phase"] != expected["phase"]
            or int(marker["round"]) != expected["round"]
            or marker["sample"] != expected["sample"]
            or int(marker["node"]) != node
        )
        if not valid:
            add_error(index, "marker metadata mismatch")
        return valid

    for line in path.read_text(errors="replace").splitlines():
        begin = PHASE_BEGIN_RE.search(line)
        done = PHASE_DONE_RE.search(line)
        if begin:
            marker = begin.groupdict()
            index = int(marker["index"])
            metadata_valid = check_metadata(marker, index)
            if metadata_valid is None:
                break
            order_valid = True
            if current_index is not None and not current_done:
                add_error(current_index, "next begin arrived before done")
                order_valid = False
            if index != next_index:
                add_error(index, "begin marker out of order")
                order_valid = False
            else:
                next_index += 1
            count = counts.setdefault(index, {"begin": 0, "done": 0})
            count["begin"] += 1
            if count["begin"] > 1:
                add_error(index, "duplicate begin marker")
            if index not in segments:
                segments[index] = preamble
            elif preamble:
                segments[index].extend(preamble)
            preamble = []
            segments[index].append(line)
            current_index = index
            current_done = False
            if not metadata_valid or not order_valid:
                break
        elif done:
            marker = done.groupdict()
            index = int(marker["index"])
            metadata_valid = check_metadata(marker, index)
            if metadata_valid is None:
                break
            order_valid = current_index == index and not current_done
            if not order_valid:
                add_error(index, "done marker out of order")
            count = counts.setdefault(index, {"begin": 0, "done": 0})
            count["done"] += 1
            if count["done"] > 1:
                add_error(index, "duplicate done marker")
            elapsed.setdefault(index, []).append(int(marker["elapsed_ms"]))
            if current_index is not None:
                segments[current_index].append(line)
            else:
                segments.setdefault(index, preamble).append(line)
                preamble = []
            current_done = current_index == index
            if not metadata_valid or not order_valid:
                break
        elif "E2E_TRACE_PHASE_BEGIN" in line or "E2E_TRACE_PHASE_DONE" in line:
            add_error(
                current_index if current_index is not None else -1,
                "malformed phase marker",
            )
            if current_index is None:
                preamble.append(line)
            else:
                segments[current_index].append(line)
            break
        elif current_index is None:
            preamble.append(line)
        else:
            segments[current_index].append(line)
            trace = TRACE_RE.search(line)
            if trace:
                trace_counts[current_index] = trace_counts.get(current_index, 0) + 1
                if (
                    trace.group("phase") != phases[current_index]["phase"]
                    or int(trace.group("node")) != node
                ):
                    add_error(current_index, "trace marker metadata mismatch")
            if f"e2e_trace_runner[node{node}]: passed." in line:
                pass_counts[current_index] = pass_counts.get(current_index, 0) + 1

    for index, count in trace_counts.items():
        if count != 1:
            add_error(index, "expected exactly one E2E_TRACE_TIME_US marker")
    for index, count in pass_counts.items():
        if count != 1:
            add_error(index, "expected exactly one pass marker")
    started = {
        index
        for index, count in counts.items()
        if 0 <= index < len(phases) and (count["begin"] > 0 or count["done"] > 0)
    }
    return {
        "segments": segments,
        "counts": counts,
        "elapsed": elapsed,
        "trace_counts": trace_counts,
        "pass_counts": pass_counts,
        "errors": errors,
        "global_errors": global_errors,
        "started": started,
    }


def split_session(args) -> int:
    plan = read_session_plan(Path(args.session_plan))
    log_dir = Path(args.session_log_dir)
    trace_root = Path(args.trace_run_root)
    paths = sorted(log_dir.glob("e2e_trace_session_node*.log"))
    gated = unsupported(paths, args.vm_count, args.session_exit_code)
    workload = ",".join(dict.fromkeys(p["phase"] for p in plan if p["phase"] != "load")) or "load"
    nodes = {
        node: parse_session_log(
            log_dir / f"e2e_trace_session_node{node}.log", node, plan
        )
        for node in range(args.vm_count)
        if (log_dir / f"e2e_trace_session_node{node}.log").is_file()
    }
    started = (
        set().union(*(entry["started"] for entry in nodes.values())) if nodes else set()
    )
    diagnostics = [
        error for entry in nodes.values() for error in entry["global_errors"]
    ]
    if gated:
        print("NOT_SUPPORT")
        started = set(range(len(plan)))
    if started and started != set(range(max(started) + 1)):
        diagnostics.append("started phase markers are not a contiguous plan prefix")
    if args.session_exit_code == 0 and started != set(range(len(plan))):
        diagnostics.append("successful session did not begin every planned phase")

    event_rows = []
    any_phase_error = False
    for index in sorted(started):
        phase = plan[index]
        phase_errors = []
        for node in range(args.vm_count):
            entry = nodes.get(node)
            if entry is None:
                phase_errors.append(f"node{node}: session log missing")
                continue
            if gated:
                continue
            counts = entry["counts"].get(index, {"begin": 0, "done": 0})
            if counts["begin"] != 1:
                phase_errors.append(
                    f"node{node}: phase begin count is {counts['begin']}"
                )
            if counts["done"] != 1:
                phase_errors.append(f"node{node}: phase done count is {counts['done']}")
            phase_errors.extend(entry["errors"].get(index, []))
            if entry["trace_counts"].get(index, 0) != 1:
                phase_errors.append(
                    f"node{node}: phase trace marker count is incomplete"
                )
            if entry["pass_counts"].get(index, 0) != 1:
                phase_errors.append(
                    f"node{node}: phase pass marker count is incomplete"
                )

        phase_out = trace_root / (
            f"session_{args.session_index:03d}_phase_{index:03d}_"
            f"{phase['phase']}_round_{phase['round']:03d}_{phase['sample']}"
        )
        round_logs = phase_out / "round_logs"
        round_logs.mkdir(parents=True, exist_ok=True)
        for node in range(args.vm_count):
            lines = nodes.get(node, {}).get("segments", {}).get(index, [])
            if gated:
                lines = (log_dir / f"e2e_trace_session_node{node}.log").read_text(errors="replace").splitlines()
            (round_logs / f"run_{phase['round']:03d}_node{node}.log").write_text(
                "\n".join(lines) + ("\n" if lines else "")
            )

        if not phase_errors:
            try:
                write_summary(round_logs, phase_out, args.vm_count, args.session_exit_code,
                              session_index=args.session_index, session_workload=workload,
                              sample=phase["sample"], phase_index=index)
            except (OSError, ValueError) as exc:
                phase_errors.append(f"phase summary failed: {exc}")

        phase_exit = 0 if not phase_errors else 1
        any_phase_error = any_phase_error or phase_exit != 0
        elapsed_values = [
            value
            for entry in nodes.values()
            for value in entry["elapsed"].get(index, [])
        ]
        event_rows.append(
            {
                "kind": "trace_phase",
                "session_workload": workload,
                "status": "NOT_SUPPORT" if gated else ("HARNESS_INVALID" if phase_exit else "CHECK_CLEAN"),
                "phase": phase["phase"],
                "round": phase["round"],
                "sample": phase["sample"],
                "session_index": args.session_index,
                "phase_index": index,
                "reset_pool": bool(args.reset_pool and index == 0),
                "exit_code": phase_exit,
                "elapsed_ms": max(elapsed_values, default=0),
                "out_dir": str(phase_out),
            }
        )
        print(
            f"TRACE_SESSION_PHASE session={args.session_index} phase_index={index} "
            f"phase={phase['phase']} round={phase['round']} sample={phase['sample']} "
            f"exit_code={phase_exit} out_dir={phase_out}"
        )
        for diagnostic in phase_errors:
            print(
                f"TRACE_SESSION_PHASE_ERROR session={args.session_index} "
                f"phase_index={index} detail={diagnostic}"
            )

    if args.events:
        with Path(args.events).open("a") as event_file:
            for event in event_rows:
                event_file.write(json.dumps(event, sort_keys=True) + "\n")
    for diagnostic in diagnostics:
        print(f"TRACE_SESSION_ERROR session={args.session_index} detail={diagnostic}")
    return 1 if diagnostics or any_phase_error else 0


def parse_round(path: Path) -> int:
    m = re.search(r"run_(\d+)_", path.name)
    if not m:
        raise ValueError(f"cannot parse round from {path}")
    return int(m.group(1))


def parse_node(path: Path) -> int:
    m = re.search(r"_node(\d+)\.log$", path.name)
    if not m:
        return -1
    return int(m.group(1))


def collect(log_dir: Path):
    trace_rows = []
    pass_rows = []
    for path in sorted(log_dir.glob("run_*_node*.log")):
        round_id = parse_round(path)
        log_node = parse_node(path)
        passed = False
        for line in path.read_text(errors="replace").splitlines():
            m = TRACE_RE.search(line)
            if m:
                trace_rows.append(
                    {
                        "round": round_id,
                        "node": int(m.group("node")),
                        "phase": m.group("phase"),
                        "ops": int(m.group("ops")),
                        "duration_us": int(m.group("duration_us")),
                        "trace_first": int(m.group("trace_first")),
                        "trace_workers": int(m.group("trace_workers")),
                        "batch_ops": int(m.group("batch_ops")),
                        "log": str(path),
                    }
                )
                continue
            if f"e2e_trace_runner[node{log_node}]: passed." in line:
                passed = True
        if log_node >= 0:
            pass_rows.append(
                {
                    "round": round_id,
                    "node": log_node,
                    "passed": int(passed),
                    "log": str(path),
                }
            )
    return trace_rows, pass_rows


def write_csv(path: Path, rows) -> None:
    if not rows:
        path.write_text("")
        return
    with path.open("w", newline="") as f:
        writer = csv.DictWriter(f, fieldnames=list(rows[0].keys()))
        writer.writeheader()
        writer.writerows(rows)


def summarize_trace(trace_rows):
    groups = {}
    for row in trace_rows:
        groups.setdefault((row["phase"], row["node"]), []).append(row)
    out = []
    for (phase, node), rows in sorted(groups.items()):
        out.append(
            {
                "phase": phase,
                "node": node,
                "samples": len(rows),
                "ops_avg": mean(row["ops"] for row in rows),
                "ops_min": min(row["ops"] for row in rows),
                "duration_us_avg": mean(row["duration_us"] for row in rows),
                "duration_us_max": max(row["duration_us"] for row in rows),
                "trace_workers": rows[0]["trace_workers"],
                "batch_ops": rows[0]["batch_ops"],
            }
        )
    return out


def summarize_rounds(trace_rows, pass_rows):
    rounds = sorted(
        {row["round"] for row in trace_rows} | {row["round"] for row in pass_rows}
    )
    out = []
    for round_id in rounds:
        trace = [row for row in trace_rows if row["round"] == round_id]
        passes = [row for row in pass_rows if row["round"] == round_id]
        durations = [row["duration_us"] for row in trace]
        out.append(
            {
                "round": round_id,
                "passed_nodes": sum(row["passed"] for row in passes),
                "node_logs": len(passes),
                "ops_sum": sum(row["ops"] for row in trace),
                "duration_us_avg": mean(durations) if durations else 0.0,
                "duration_us_max": max(durations) if durations else 0,
            }
        )
    return out


def write_markdown(path: Path, trace_summary, round_summary) -> None:
    lines = [
        "# e2e_trace 多轮统计结果",
        "",
        "## Per Node",
        "",
        "| phase | node | samples | ops_avg | duration_us_avg | duration_us_max | trace_workers | batch_ops |",
        "| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |",
    ]
    for row in trace_summary:
        lines.append(
            f"| {row['phase']} | {row['node']} | {row['samples']} | "
            f"{row['ops_avg']:.3f} | {row['duration_us_avg']:.3f} | "
            f"{row['duration_us_max']} | {row['trace_workers']} | "
            f"{row['batch_ops']} |"
        )
    lines.extend(
        [
            "",
            "## Per Round",
            "",
            "| round | passed_nodes | node_logs | ops_sum | duration_us_avg | duration_us_max |",
            "| ---: | ---: | ---: | ---: | ---: | ---: |",
        ]
    )
    for row in round_summary:
        lines.append(
            f"| {row['round']} | {row['passed_nodes']} | {row['node_logs']} | "
            f"{row['ops_sum']} | {row['duration_us_avg']:.3f} | "
            f"{row['duration_us_max']} |"
        )
    lines.append("")
    path.write_text("\n".join(lines))


def aggregate_events(events, out_dir):
    rows, stats, histograms, sessions = [], [], [], []
    for line in events.read_text().splitlines():
        event = json.loads(line)
        if event["kind"] != "trace_phase" or event["sample"] != "measured":
            continue
        if event["exit_code"]:
            raise ValueError("failed trace phase")
        phase = json.loads((Path(event["out_dir"]) / "e2e_trace_summary.json").read_text())
        rows.extend(phase["trace_rows"])
        stats.extend(phase["system_stats"])
        histograms.extend(phase["latency_summary_ns"])
        sessions.append(event)
    if not sessions:
        raise ValueError("no measured phases")
    status = "NOT_SUPPORT" if all(e["status"] == "NOT_SUPPORT" for e in sessions) else "CHECK_CLEAN"
    data = dict(**throughput(rows), trace_rows=rows, system_stats=stats, sessions=sessions,
                latency_summary_ns=merge_histograms(histograms), status=status)
    (out_dir / "e2e_trace_summary.json").write_text(json.dumps(data, indent=2, sort_keys=True) + "\n")
    path = out_dir / "e2e_trace_summary.md"
    path.write_text("# e2e_trace\n")
    append_metrics(path, data)
    print(status)


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--log-dir", default="")
    parser.add_argument("--out-dir", default="")
    parser.add_argument("--session-plan", default="")
    parser.add_argument("--session-log-dir", default="")
    parser.add_argument("--trace-run-root", default="")
    parser.add_argument("--session-index", type=int, default=0)
    parser.add_argument("--vm-count", type=int, default=0)
    parser.add_argument("--session-exit-code", type=int, default=0)
    parser.add_argument("--reset-pool", type=int, default=0)
    parser.add_argument("--events", default="")
    args = parser.parse_args()

    if args.session_plan:
        if not args.session_log_dir or not args.trace_run_root or args.vm_count < 1:
            raise SystemExit(
                "session summary requires logs, trace root, and positive vm count"
            )
        raise SystemExit(split_session(args))

    if args.events and args.out_dir:
        aggregate_events(Path(args.events), Path(args.out_dir))
        return
    if not args.log_dir:
        raise SystemExit("--log-dir is required for single-phase summaries")
    log_dir = Path(args.log_dir)
    out_dir = Path(args.out_dir) if args.out_dir else log_dir
    try:
        write_summary(log_dir, out_dir, args.vm_count, args.session_exit_code)
    except ValueError as exc:
        raise SystemExit(str(exc)) from exc


if __name__ == "__main__":
    main()
