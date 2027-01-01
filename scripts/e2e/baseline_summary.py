#!/usr/bin/env python3
import argparse
import datetime
import hashlib
import json
import os
import platform
import re
import shlex
import subprocess
import sys
import tempfile
from pathlib import Path

sys.dont_write_bytecode = True
ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tools"))
from summarize_e2e_perf import SUITES, collect_metrics, collect_rows, merge_histograms, throughput
from summarize_e2e_trace_rounds import collect as trace_rows, read_session_plan
from histogram_merge import SIM_FIELDS
from tigon_contract import config_sha256, partition_sha
from trace_contract import ecg, phase_name_for_workload

MICRO = {"small": ["fill", "read"], "uniform": ["fill", "read"],
         "large": ["fill", "update", "read"], "hotread": ["hotread_fill", "hotread_read"]}
YCSB = ["a", "b", "c", "d", "e", "f", "a-uniform", "delete"]
LABEL = {phase_name_for_workload(w): w.upper() for w in YCSB}
LABEL.update(load="Load", delete="Delete", workloada_uniform="A-Uniform")
CHAPTERS = ("microbench", "ycsb", "small_hwcc", "cacheline")
MODULES = ("latency_sim", "cxl_shm_runtime", "cxl_vm_infra", "cxl_kv_bench")
MISSING = "暂未测试"


def read(path):
    return json.loads(path.read_text())


def write(path, data):
    if not isinstance(data, str):
        data = json.dumps(data, ensure_ascii=False, sort_keys=True, indent=2) + "\n"
    with tempfile.NamedTemporaryFile("w", dir=path.parent, delete=False) as f:
        f.write(data)
    os.replace(f.name, path)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def file_sha(path):
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def canonical(value):
    return digest(json.dumps(value, sort_keys=True, separators=(",", ":")).encode())


def check(key, actual, expected):
    if actual != expected or type(actual) is not type(expected):
        raise ValueError(f"identity drift: {key}")


def jobs(micro, ycsb):
    for wl in MICRO:
        for hist in (0, 1):
            yield f"microbench/{wl}_hist{hist}", hist, micro, [wl], False
    for chapter, workloads in (("ycsb", YCSB), ("small_hwcc", ["a"])):
        for hist in (0, 1):
            yield f"{chapter}/hist{hist}", hist, ycsb, workloads, chapter == "small_hwcc"
    yield "cacheline/regular_ace", 0, 1, ["a", "c", "e"], False
    yield "cacheline/small_hwcc_a", 0, 1, ["a"], True


def plan(job):
    name, hist, rounds, workloads, small = job
    micro = name.startswith("microbench/")
    return [dict(round=rnd, hist=hist, reset_pool=True, sample="measured",
                 phases=MICRO[wl] if micro else ["load", phase_name_for_workload(wl)])
            for rnd in range(1, rounds + 1) for wl in workloads]


def git_output(repo, *args):
    return subprocess.check_output(["git", "--no-optional-locks", "-C", repo, *args])


def storage_only(repo, status):
    path = "cloudlab/c6525_100g/experiment_config_1_numa_functional.jsonc"
    if status != f" M {path}\0":
        return False
    before = git_output(repo, "show", "HEAD:" + path).splitlines(keepends=True)
    after = (repo / path).read_bytes().splitlines(keepends=True)
    if len(before) != len(after) or git_output(repo, "diff", "--summary"):
        return False
    changes = [(a, b) for a, b in zip(before, after) if a != b]
    if len(changes) != 1:
        return False
    old, new = changes[0]
    return (re.fullmatch(rb'\s*"storage_source":\s*"/dev/[^"]+"\s*,?\s*', old) is not None
            and re.sub(rb'"/dev/[^"]+"', b'"/dev/nvme0n1p2"', old) == new)


def repository_identity(root, relative="", expected=None):
    repo = root / relative
    if not (repo / ".git").exists():
        raise ValueError(f"uninitialized repository: {repo}")
    commit = git_output(repo, "rev-parse", "HEAD").decode().strip()
    if not re.fullmatch("[0-9a-f]{40}", commit):
        raise ValueError(f"invalid commit: {repo}")
    status = git_output(repo, "status", "--porcelain", "-z", "-uall", "--ignore-submodules=dirty").decode()
    if relative == "thirdparty_libs/cxl_vm_infra" and storage_only(repo, status):
        status = ""
    dirty = bool(status) or expected not in (None, commit)
    changes = []
    if status:
        changes.append(digest(git_output(repo, "diff", "--binary", "HEAD", "--ignore-submodules=dirty")))
        changes.append(digest(git_output(repo, "diff", "--cached", "--binary")))
        for path in git_output(repo, "ls-files", "-z", "--others", "--exclude-standard").decode().split("\0"):
            if path:
                item = repo / path
                if item.is_dir() and not item.is_symlink():
                    changes.append([path, "directory"])
                    continue
                changes.append([path, os.readlink(item) if item.is_symlink() else file_sha(item)])
    modules, children = {}, {}
    links = {}
    for record in git_output(repo, "ls-files", "--stage", "-z").decode().split("\0"):
        if record.startswith("160000 "):
            fields, path = record.split("\t", 1)
            links[path] = fields.split()[1]
    if not relative:
        for module in MODULES:
            links.setdefault("thirdparty_libs/" + module, None)
    for path, sha in links.items():
        child_path = str(Path(relative) / path)
        child = repository_identity(root, child_path, sha)
        modules[child_path.removeprefix("thirdparty_libs/")] = child["repo_commit_sha"]
        modules.update(child["submodule_sha"])
        children[path] = child["source_fingerprint"]
        dirty |= child["repo_dirty"] or sha is None
    return dict(repo_commit_sha=commit, repo_dirty=dirty, submodule_sha=modules,
                source_fingerprint=canonical([commit, status, changes, children]))


def identity(args, runs):
    config = args.config
    cfg, _ = ecg.load_experiment_config(config)
    small, _ = ecg.load_experiment_config(args.small_config)
    mode = os.environ.get("TIGON_MODE") or "original"
    if mode not in ("original", "prism"):
        raise ValueError("invalid tigon_mode")
    nodes = cfg["vm"]["count"]
    counts = dict(cfg["tests"]["e2e_kv_bench"]["production"], hotread=64)
    partitions = {wl: partition_sha(nodes, 32 if wl == "large" else 8, wl, n) for wl, n in counts.items()}
    from trace_contract import load_jsonc
    doc = load_jsonc(ROOT / "tools/trace_config_example.jsonc")
    partitions["trace"] = partition_sha(nodes, doc.get("key_bytes", 32), boundaries=doc.get("partition_boundaries"))
    for layout, size in ((cfg, 1024), (small, 64)):
        shared = layout["shared_memory"]
        check("hwcc_size_mb", shared["hwcc_size_mb"], size)
        check("extra_swcc_size_mb", shared["extra_swcc_size_mb"], 0)
    check("swcc_size_mb", small["shared_memory"]["swcc_size_mb"], cfg["shared_memory"]["swcc_size_mb"])
    source = repository_identity(ROOT)
    targets = {"bench": ["vm0_e2e_kv_bench", "vm1_e2e_kv_bench", "e2e_trace_runner", "cxl_pool_initer"],
               "bench-sim": ["e2e_trace_runner", "cxl_pool_initer"]}
    binaries = {preset: {bin: file_sha(ROOT / "build" / preset / "bin" / bin) for bin in names}
                for preset, names in targets.items()}
    node = os.path.relpath(args.node_config or config, ROOT).removeprefix("thirdparty_libs/cxl_vm_infra/")
    return dict(**source, node_config_rel=node, tigon_mode=mode, partition_boundaries_sha256=partitions,
                regular_config_sha256=config_sha256(config),
                small_hwcc_config_sha256=config_sha256(args.small_config),
                small_hwcc_shared_memory=small["shared_memory"],
                build_presets=list(targets), participant_elf_sha256=binaries,
                trace_config_sha256=file_sha(ROOT / "tools/trace_config_example.jsonc"),
                microbench_record_counts=counts,
                ycsb_record_count=cfg["tests"]["ycsb"]["record_count"],
                ycsb_operation_count=cfg["tests"]["ycsb"]["operation_count"],
                value_size_bytes=32, request_distribution="zipfian", delete_proportion="1.0",
                ycsb_workloads=YCSB, microbench_rounds=args.microbench_rounds,
                ycsb_rounds=args.ycsb_rounds, load_policy="per-workload", warmup_rounds=0,
                canonical_session_plan_sha256=canonical({j[0]: plan(j) for j in runs}),
                effective_fixed_latency="none", vm_count=cfg["vm"]["count"],
                environment={k: cfg[k] for k in ("vm", "host_cpu", "guest_cpu", "shared_memory")})


def command(args, job):
    name, hist, rounds, workloads, small = job
    preset = "bench-sim" if name.startswith("cacheline/") else "bench"
    if name.startswith("microbench/"):
        cmd = ["run_vm_e2e.sh", "--suite", "kv_bench", "--workload", workloads[0]]
    else:
        cmd = ["run_vm_trace.sh", "--load-policy", "per-workload", "--warmup-rounds", "0",
               "--workloads", ",".join(workloads)]
    cmd[0] = str(ROOT / "scripts/e2e" / cmd[0])
    return ["bash", *cmd, "--tigon-mode", os.environ.get("TIGON_MODE", "original"), "--profile", "production", "--preset", preset, "--rounds", str(rounds),
            "--config", str(args.small_config if small else args.config),
            "--out-dir", str(args.out_dir / "chapters" / name), "--execute"]


def verify_run(path, state, job, verify_files=False):
    name, hist, rounds, workloads, small = job
    meta = read(path / "run_meta.json")
    result = read(path / "run_result.json")
    if result["status"] != "CHECK_CLEAN":
        raise ValueError(f"incomplete run: {name}")
    micro = name.startswith("microbench/")
    workload = workloads[0]
    expected = dict(profile="production", build_preset="bench-sim" if name.startswith("cacheline/") else "bench",
                    rounds=rounds, latency_hist=hist, vm_count=state["vm_count"],
                    load_policy="once" if micro else state["load_policy"], warmup_rounds=state["warmup_rounds"],
                    tigon_mode=state["tigon_mode"], fixed_latency_sha256="none",
                    partition_boundaries_sha256=state["partition_boundaries_sha256"][workload if micro else "trace"],
                    config_sha256=state["small_hwcc_config_sha256" if small else "regular_config_sha256"])
    targets = state["participant_elf_sha256"][expected["build_preset"]]
    expected["participant_elf_sha256"] = {k: v for k, v in targets.items()
                                          if k == "cxl_pool_initer" or ("kv_bench" in k) == micro}
    if meta.get("fixed_latency_enabled") not in (False, 0):
        raise ValueError(f"{name} fixed_latency_enabled must be false")
    if micro:
        expected.update(workload=workload, record_count=state["microbench_record_counts"][workload],
                        key_size_bytes=32 if workload == "large" else 8,
                        value_size_bytes=1000 if workload == "large" else 8)
    else:
        expected.update(workloads=workloads, record_count=state["ycsb_record_count"],
                        operation_count=state["ycsb_operation_count"], value_size_bytes=state["value_size_bytes"],
                        request_distribution=state["request_distribution"], delete_proportion=state["delete_proportion"])
    for key, value in expected.items():
        check(f"{name}.{key}", meta.get(key), value)
    events = [json.loads(line) for line in (path / "actual_events.jsonl").read_text().splitlines()]
    sessions = plan(job)
    resets = [e for e in events if e["kind"] == "pool_reset"]
    check(name + ".reset_pool", [(e["status"], e["count"]) for e in resets], [("success", 1)] * len(sessions))
    if any(type(e.get("elapsed_ms")) is not int or e["elapsed_ms"] < 0 for e in resets):
        raise ValueError(f"{name} invalid pool_reset elapsed_ms")
    if not micro:
        phases = [e for e in events if e["kind"] == "trace_phase"]
        check(name + ".reset_pool", [e["kind"] for e in events if e["kind"] in ("pool_reset", "trace_phase")],
              [kind for s in sessions for kind in ["pool_reset", *(["trace_phase"] * len(s["phases"]))]])
        plans = sorted((path / "session_runs").glob("*/plan.tsv"))
        if plans:
            check(name + ".canonical_session_plan_sha256",
                  [[(r["phase"], r["round"], r["sample"]) for r in read_session_plan(p)] for p in plans],
                  [[(phase, s["round"], s["sample"]) for phase in s["phases"]] for s in sessions])
        expected_phases = [(i, k, phase, s["round"], s["sample"], k == 0, 0)
                           for i, s in enumerate(sessions, 1) for k, phase in enumerate(s["phases"])]
        check(name + ".canonical_session_plan_sha256",
              [(e["session_index"], e["phase_index"], e["phase"], e["round"], e["sample"],
                e["reset_pool"], e["exit_code"]) for e in phases], expected_phases)
        for index, session in enumerate(sessions, 1):
            phases_in_session = [e for e in phases if e["session_index"] == index]
            expected_status = "CHECK_CLEAN"
            check(name + ".session_status", [e["status"] for e in phases_in_session],
                  [expected_status] * len(session["phases"]))
        for key in ("trace_manifest_sha256", "phase_worker_sha256"):
            if name in state[key]:
                check(name + "." + key, meta[key], state[key][name])
        if verify_files:
            manifest = Path(meta["trace_manifest"])
            check(name + ".trace_manifest_sha256", file_sha(manifest), meta["trace_manifest_sha256"])
            trace = read(manifest)
            for key in ("workloads", "record_count", "operation_count", "value_size_bytes",
                        "request_distribution", "delete_proportion", "vm_count"):
                check(f"{name}.trace_manifest.{key}", trace.get(key), meta[key])
            check(name + ".source_trace_config_sha256", trace["source_trace_config_sha256"], state["trace_config_sha256"])
            workers = trace["phase_worker_sha256"]
            check(name + ".phase_worker_sha256", set(workers), {"load", *(phase_name_for_workload(w) for w in workloads)})
            check(name + ".phase_worker_sha256", workers, meta["phase_worker_sha256"])
            for phase, hashes in workers.items():
                expected_workers = state["vm_count"] * len(state["environment"]["guest_cpu"]["foreground"])
                check(name + ".phase_worker_sha256." + phase, set(hashes), {f"worker{i}.txt" for i in range(expected_workers)})
                for worker, sha in hashes.items():
                    check(f"{name}.phase_worker_sha256.{phase}.{worker}",
                          file_sha(manifest.parent / phase / worker), sha)
    return meta, result["status"], events


def measurements(path, job, status, events, nodes):
    name, hist, rounds, workloads, small = job
    if name.startswith("microbench/"):
        logs = path / "round_logs"
        data = collect_metrics(logs, "E2E_KV_BENCH", nodes)
        check(name + ".status", data["status"], status)
        rows = collect_rows(logs, SUITES["kv_bench"])
        wl = workloads[0]
        for node in range(nodes):
            for rnd in range(1, rounds + 1):
                check(name + ".phase order", [r["phase"] for r in rows if r["node"] == node and r["round"] == rnd],
                      MICRO[wl])
        for phase in MICRO[wl]:
            yield wl, phase, [r for r in rows if r["phase"] == phase], data
    else:
        for e in events:
            if e["kind"] != "trace_phase":
                continue
            phase = e["phase"]
            index = e["session_index"]
            workload = phase_name_for_workload(workloads[(index - 1) % len(workloads)])
            logs = path / "trace_runs" / Path(e["out_dir"]).name / "round_logs"
            data = collect_metrics(logs, "E2E_TRACE", nodes, session_index=index, session_workload=workload)
            check(name + ".status", data["status"], e["status"])
            rows = trace_rows(logs)[0]
            check(name + ".phase", [(r["phase"], r["round"]) for r in rows], [(phase, e["round"])] * nodes)
            for r in rows:
                r["session_index"] = index
            yield LABEL[phase], phase, rows, data


DELETE_FIELDS = ("delete_requests_total", "delete_succeeded_total", "delete_not_found_total")


def expected_deletes(meta):
    root = Path(meta["trace_manifest"]).parent
    check("delete manifest", file_sha(root / "trace_manifest.json"), meta["trace_manifest_sha256"])

    def keys(phase, op):
        for worker, sha in meta["phase_worker_sha256"][phase].items():
            if not re.fullmatch(r"worker[0-9]+[.]txt", worker):
                raise ValueError("invalid worker name")
            digest = hashlib.sha256()
            with (root / phase / worker).open("rb") as stream:
                for line in stream:
                    digest.update(line)
                    line = line.lstrip()
                    if not line or line.startswith(b"#"):
                        continue
                    kind, size, payload = line.rstrip(b"\r\n").split(None, 2)
                    n = int(size)
                    if kind != op or n <= 0 or n >= len(payload) or not payload[:-n].isdigit():
                        raise ValueError(f"invalid {phase} command in {worker}")
                    if op == b"DELETE" and int(payload[:-n]):
                        raise ValueError("invalid DELETE length")
                    yield payload[-n:]
            check(f"phase_worker_sha256.{phase}.{worker}", digest.hexdigest(), sha)

    remaining = set()
    requests = 0
    for key in keys("delete", b"DELETE"):
        requests += 1
        remaining.add(key)
    distinct = len(remaining)
    for key in keys("load", b"PUT"):
        remaining.discard(key)
    succeeded = distinct - len(remaining)
    if not requests:
        raise ValueError("empty delete workload")
    return dict(zip(DELETE_FIELDS, (requests, succeeded, requests - succeeded)))


def summarize(out, state, runs):
    chapters = {key: dict(throughput=[], latency_ns=[], system_stats=[]) for key in CHAPTERS}
    chapters["cacheline"] = dict(counters=[], system_stats=[])
    loads, deltas, audits, expected = {}, [], [], {}
    times, buckets = {}, {}
    for job in runs:
        name, hist, rounds, workloads, small = job
        path = out / "chapters" / name
        if name not in state["completed"]:
            continue
        check(name + ".completed", archive_sha(path), state["completed"][name])
        meta, status, events = verify_run(path, state, job)
        chapter = name.split("/")[0]
        entry = chapters[chapter]
        layout = "64 MiB" if small else "常规"
        for wl, phase, rows, data in measurements(path, job, status, events, state["vm_count"]):
            stats = [r for r in data["system_stats"] if r["phase"] == phase]
            keys = sorted((r["round"], r["node"]) for r in rows)
            check(name + ".system_stats", sorted((r["round"], r["node"]) for r in stats if r["hist"] == hist), keys)
            check(name + ".nodes", sorted(set(r["node"] for r in rows)), list(range(state["vm_count"])))
            ops = sum(r.get("ops", r.get("op_count")) for r in rows)
            if not ops or not max(r["duration_us"] for r in rows):
                raise ValueError(f"{name}: no operations or duration")
            for row in stats:
                for field in ("tigon_mode", "partition_boundaries_sha256", "extra_swcc_bytes"):
                    check(name + "." + field, row[field], 0 if field == "extra_swcc_bytes" else meta[field])
            if phase == "delete":
                fingerprint = meta["trace_manifest_sha256"]
                if fingerprint not in expected:
                    expected[fingerprint] = expected_deletes(meta)
                observed = {k: sum(row[k] for row in stats) for k in DELETE_FIELDS}
                check(name + ".delete totals", observed, expected[fingerprint])
                audits.append(dict(hist=hist, session_index=stats[0]["session_index"], round=stats[0]["round"],
                                   expected=expected[fingerprint], observed=observed))
            if chapter == "cacheline":
                for row in stats:
                    delta = {k: row["phase_" + k] - row[k] for k in SIM_FIELDS}
                    if min(delta.values()) < 0:
                        raise ValueError(f"{name}: phase_sim counters below sim counters")
                    row["phase_barrier_extra_delta"] = delta
                if phase != "load":
                    for row in stats:
                        entry["system_stats"].append(dict(row, workload=wl, hwcc=layout))
                    entry["counters"].append(dict(hwcc=layout, workload=wl, ops_sum=ops,
                        per_op={field: sum(r["phase_" + field] for r in stats) / ops for field in SIM_FIELDS}))
                continue
            key = chapter, wl, phase
            for row in stats:
                entry["system_stats"].append(dict(row, workload=wl))
                if chapter == "ycsb" and row["session_workload"] == "delete":
                    pair = hist, row["session_index"], row["round"], row["node"]
                    if phase == "load":
                        loads[pair] = row["swcc_free"]
                    elif phase == "delete":
                        if row["swcc_free"] <= loads[pair]:
                            raise ValueError(f"{name}: delete_swcc_free_delta_bytes must be positive")
                        deltas.append(dict(hist=hist, session_index=pair[1], round=pair[2], node=pair[3],
                                           delta_bytes=row["swcc_free"] - loads[pair]))
            histograms = [r for r in data["latency_summary_ns"] if r["phase"] == phase]
            check(name + ".histogram_count", sum(r["count"] for r in histograms), ops if hist else 0)
            if hist:
                buckets.setdefault(key, []).extend(histograms)
            else:
                times.setdefault(key, []).extend(rows)
    for (chapter, wl, phase), rows in times.items():
        totals = throughput(rows)
        chapters[chapter]["throughput"].append(dict(workload=wl, phase=phase,
            rounds=totals["round_throughput"], **totals["throughput"][phase]))
    for (chapter, wl, phase), histograms in buckets.items():
        for row in merge_histograms(histograms):
            del row["bins"]
            chapters[chapter]["latency_ns"].append(dict(row, workload=wl))
    return dict(identity=state, chapters=chapters, delete_audit=audits, delete_swcc_free_delta_bytes=deltas)


def host_info():
    fields = {"model": "/sys/class/dmi/id/product_name", "governor": "/sys/devices/system/cpu/cpu0/cpufreq/scaling_governor",
              "SMT": "/sys/devices/system/cpu/smt/active", "NUMA": "/sys/devices/system/node/online",
              "NUMA balancing": "/proc/sys/kernel/numa_balancing", "THP": "/sys/kernel/mm/transparent_hugepage/enabled",
              "KSM": "/sys/kernel/mm/ksm/run", "ASLR": "/proc/sys/kernel/randomize_va_space",
              "NMI watchdog": "/proc/sys/kernel/nmi_watchdog"}
    result = dict(kernel=platform.release(), RAM=Path("/proc/meminfo").read_text().splitlines()[0].split(":", 1)[1].strip())
    result["CPU"] = next((line.split(":", 1)[1].strip() for line in Path("/proc/cpuinfo").read_text().splitlines()
                          if line.startswith("model name")), MISSING)
    for key, path in fields.items():
        try:
            result[key] = Path(path).read_text().strip()
        except OSError:
            result[key] = MISSING
    return result


def table_row(values):
    return "| " + " | ".join(str(v).replace("|", "\\|") for v in values) + " |"


def stats_row(r):
    wl = r["workload"]
    if wl == "Load":
        wl += f' ({LABEL[r["session_workload"]]})'
    reserved = {"workload", "suite", "phase", "hist", "round", "node", "vm_rss_bytes", "hwcc_used_bytes",
                "hwcc_bytes", "swcc_used_bytes", "swcc_bytes", "extra_swcc_bytes", "swcc_free"}
    return [wl, r["phase"] if wl in MICRO else ("load" if r["phase"] == "load" else "run"),
            f'{r["hist"]} / {r["round"]} / {r["node"]}', r["vm_rss_bytes"],
            f'{r["hwcc_used_bytes"]} / {r["hwcc_bytes"]}', f'{r["swcc_used_bytes"]} / {r["swcc_bytes"]}',
            r["extra_swcc_bytes"], r["swcc_free"], " ".join(f"{k}={r[k]}" for k in sorted(r.keys() - reserved))]


def markdown(data):
    state = data["identity"]
    chapters = data["chapters"]
    completed = state["completed"]
    version = {
        "当前状态": ("已完成" if len(completed) == 14 else "部分完成") if completed else MISSING,
        "节点类型与配置 overlay": state["node_config_rel"],
        "常规 / 64 MiB 的 `config_sha256`": state["regular_config_sha256"] + " / " + state["small_hwcc_config_sha256"],
        "实测代码完整 40 位 commit SHA": state["repo_commit_sha"] + (" (dirty)" if state["repo_dirty"] else ""),
        "`latency_sim` SHA": state["submodule_sha"]["latency_sim"],
        "`cxl_shm_runtime` SHA": state["submodule_sha"]["cxl_shm_runtime"],
        "`cxl_vm_infra` SHA": state["submodule_sha"]["cxl_vm_infra"],
        "阶段 2 起 `cxl_kv_bench` SHA": state["submodule_sha"]["cxl_kv_bench"],
        "实测日期、时区、统计口径与轮次": f'{state["measured_utc"]} · microbench {state["microbench_rounds"]} 轮 · YCSB {state["ycsb_rounds"]} 轮 · cacheline 1 轮',
        "构建预设、编译选项、源码与二进制指纹": f'bench / bench-sim · RelWithDebInfo -O3 NDEBUG LTO · {state["source_fingerprint"]} · {json.dumps(state["participant_elf_sha256"], sort_keys=True)}',
        "负载参数、策略、分片清单与 trace 指纹、归档路径": (
            f'per-workload · {state["ycsb_record_count"]} / {state["ycsb_operation_count"]} · 32 B · zipfian · Delete 1.0 · '
            f'{json.dumps(state["microbench_record_counts"], sort_keys=True)} · tigon_mode={state["tigon_mode"]} · '
            '[分片清单与会话指纹](baseline_state.json) · [归档](chapters/)'
        ),
    }
    template = (ROOT / "基线性能/示例.md").read_text()
    lines = [f'# Tigon-{state["tigon_mode"].capitalize()} · tigon_mode={state["tigon_mode"]}', "",
             "partition_boundaries_sha256 · " + json.dumps(state["partition_boundaries_sha256"], sort_keys=True), ""]
    chapter = None
    section = ""
    for line in template[template.index("## 代码版本"):].splitlines():
        if line.startswith("## "):
            section = line
            if match := re.match(r"## ([1-4])[.]", line):
                chapter = CHAPTERS[int(match[1]) - 1]
                entry = chapters[chapter]
        elif line.startswith("### "):
            section = line
        if line.startswith("- 记录"):
            continue
        if line == "## 运行环境":
            lines.extend([line, "", "- " + json.dumps(state["host"], ensure_ascii=False, sort_keys=True),
                          "- " + json.dumps(state["environment"], ensure_ascii=False, sort_keys=True),
                          "- 64 MiB HWCC · " + json.dumps(state["small_hwcc_shared_memory"], sort_keys=True),
                          "- 客户机内核、驱动、MTRR/PAT 与 WB 实测暂未测试。"])
            continue
        if not line.startswith("|"):
            lines.append(line)
            continue
        cells = [v.strip() for v in line.strip("|").split("|")]
        if not chapter:
            if cells[0] in version:
                lines.append(table_row([cells[0], version[cells[0]]]))
            else:
                lines.append(line)
            continue
        if MISSING not in line:
            lines.append(line)
            continue
        wl, phase = cells[:2]
        if chapter == "cacheline":
            domain = {"kHwcc": "hwcc", "kSwcc": "swcc", "kOwnerPrivateSwcc": "priv"}[cells[2]]
            result = next((r for r in entry["counters"] if r["hwcc"] == wl and "YCSB-" + r["workload"] == phase), None)
            if result:
                cells[3:] = [f'{result["per_op"][k]:.6f}' for k in SIM_FIELDS if k.startswith("sim_" + domain + "_")]
        elif "E2E_SYSTEM_STATS" in section:
            rows = [r for r in entry["system_stats"] if r["workload"] == wl and (wl not in MICRO or r["phase"] == phase)]
            if rows:
                lines.extend(table_row(stats_row(r)) for r in rows)
                continue
        elif "HIST=0" in section:
            for r in entry["throughput"]:
                if r["workload"] == wl and (wl not in MICRO or r["phase"] == phase):
                    cells[2:] = [r["ops_sum"], f'{r["duration_us_sum"]/1e6:.6f}', f'{r["cluster_throughput_ops_s"]:.3f}']
        else:
            for r in entry["latency_ns"]:
                if r["workload"] == wl and (wl not in MICRO or r["phase"] == phase) and r["op"].upper() == cells[2]:
                    cells[3:] = [r[k] for k in ("count", "p50", "p99", "p999", "p9999", "max")]
        lines.append(table_row(cells))
    lines.extend(["", "### TIGON E2E_SYSTEM_STATS", ""])
    fields = ("hwcc", "workload", "node", "tigon_mode", "extra_swcc_bytes", "migration_rpc_count",
              "move_out_count", "scc_clwb_count", "scc_clflush_count", "phase_start_sync_us", "vm_rss_bytes")
    rows = chapters["cacheline"]["system_stats"]
    if rows:
        lines.extend([table_row(fields), table_row(["---"] * len(fields))])
        lines.extend(table_row([r[k] for k in fields]) for r in rows)
    else:
        lines.append(MISSING)
    if data["delete_audit"]:
        lines.extend(["", "### Delete 核验", "", "| HIST | 轮次 | 请求 | 成功 | 未命中 | 最小 SWCC 回升 B |",
                      "|---|---|---|---|---|---|"])
        for audit in data["delete_audit"]:
            gains = [r["delta_bytes"] for r in data["delete_swcc_free_delta_bytes"]
                     if (r["hist"], r["session_index"]) == (audit["hist"], audit["session_index"])]
            lines.append(table_row([audit["hist"], audit["round"],
                                    *(audit["observed"][k] for k in DELETE_FIELDS), min(gains)]))
    return "\n".join(lines) + "\n"


def run(args, state_path):
    runs = list(jobs(args.microbench_rounds, args.ycsb_rounds))
    current = identity(args, runs)
    state = dict(current, trace_manifest_sha256={}, phase_worker_sha256={}, completed={},
                 host=host_info(), measured_utc=MISSING)
    if state_path.exists():
        state = read(state_path)
        check("completed", set(state["completed"]) - {j[0] for j in runs}, set())
        for key, value in current.items():
            check(key, state.get(key), value)
        traced = set(state["completed"]) - {j[0] for j in runs if j[0].startswith("microbench/")}
        for key in ("trace_manifest_sha256", "phase_worker_sha256"):
            check(key, set(state[key]), traced)
        for job in runs:
            name = job[0]
            if name in state["completed"]:
                path = args.out_dir / "chapters" / name
                verify_run(path, state, job, True)
                check(name + ".completed", state["completed"][name], archive_sha(path))
    elif (args.out_dir / "chapters").exists():
        raise ValueError("missing baseline_state.json for existing chapters")
    if not args.preview and not state_path.exists():
        args.out_dir.mkdir(parents=True, exist_ok=True)
        write(state_path, state)
    selected = args.only.replace("small-hwcc", "small_hwcc").split(",")
    for job in runs:
        name, hist, rounds, workloads, small = job
        if name.split("/")[0] not in selected or name in state["completed"]:
            continue
        path = args.out_dir / "chapters" / name
        cmd = command(args, job)
        print(f"HIST={hist} {shlex.join(cmd)}", flush=True)
        if args.dry_run and not (path / "run_result.json").exists():
            continue
        if not args.dry_run and (not (path / "run_result.json").exists() or
                                 read(path / "run_result.json")["status"] == "HARNESS_INVALID"):
            if path.exists():
                failed = args.out_dir / "incomplete" / name
                failed.parent.mkdir(parents=True, exist_ok=True)
                path.rename(failed.with_name(failed.name + "." + str(path.stat().st_mtime_ns)))
            env = dict(os.environ, CXL_KV_BENCH_LATENCY_HIST=str(hist),
                       CXLKV_E2E_KV_BENCH_LATENCY_HIST=str(hist), CXLKV_E2E_TRACE_LATENCY_HIST=str(hist))
            fds = (int(env["SHARED_VM_LOCK_FD"]),) if env.get("SHARED_VM_LOCK_HELD") == "1" else ()
            subprocess.run(cmd, check=True, env=env, pass_fds=fds)
        meta, status, events = verify_run(path, state, job, True)
        if not name.startswith("microbench/"):
            for other in runs:
                if other[3] == workloads and other[0] in state["trace_manifest_sha256"]:
                    for key in ("trace_manifest_sha256", "phase_worker_sha256"):
                        check(f"{name}.{key}", meta[key], state[key][other[0]])
            state["trace_manifest_sha256"][name] = meta["trace_manifest_sha256"]
            state["phase_worker_sha256"][name] = meta["phase_worker_sha256"]
        state["completed"][name] = archive_sha(path)
        state["measured_utc"] = min(datetime.datetime.fromtimestamp(
            (args.out_dir / "chapters" / key / "run_result.json").stat().st_mtime,
            datetime.timezone.utc).isoformat() for key in state["completed"])
        summarize(args.out_dir, state, [job])
        write(state_path, state)
    return state


def archive_sha(path):
    return canonical({str(p.relative_to(path)): file_sha(p)
                      for pattern in ("run_meta.json", "run_result.json", "actual_events.jsonl",
                                      "**/round_logs/run_*_node*.log", "session_runs/*/plan.tsv")
                      for p in path.glob(pattern)})


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--out-dir", required=True, type=Path)
    parser.add_argument("--state", type=Path)
    parser.add_argument("--only")
    parser.add_argument("--config", type=Path)
    parser.add_argument("--small-config", type=Path)
    parser.add_argument("--node-config", type=Path)
    parser.add_argument("--microbench-rounds", type=int, default=3)
    parser.add_argument("--ycsb-rounds", type=int, default=1)
    parser.add_argument("--dry-run", action="store_true")
    parser.add_argument("--preview", action="store_true")
    args = parser.parse_args()
    out = args.out_dir = args.out_dir.resolve()
    state_path = args.state or out / "baseline_state.json"
    state = run(args, state_path) if args.only else read(state_path)
    if args.preview:
        return
    runs = list(jobs(state["microbench_rounds"], state["ycsb_rounds"]))
    check("canonical_session_plan_sha256", state["canonical_session_plan_sha256"],
          canonical({j[0]: plan(j) for j in runs}))
    check("effective_fixed_latency", state["effective_fixed_latency"], "none")
    data = summarize(out, state, runs)
    write(out / "baseline_summary.json", data)
    write(out / "baseline_summary.md", markdown(data))


if __name__ == "__main__":
    try:
        main()
    except (ValueError, KeyError, OSError, subprocess.CalledProcessError) as exc:
        raise SystemExit(f"baseline: {exc}")
