#!/usr/bin/env python3
import argparse
import json
import os
import re
import subprocess
import sys
from bisect import bisect_right
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
INFRA = ROOT / "thirdparty_libs/cxl_vm_infra"
sys.dont_write_bytecode = True
sys.path[:0] = [str(INFRA / "scripts"), str(ROOT / "scripts/e2e")]

from validate_vm_configs import ecg, validate_experiment_overlay
import trace_contract as trace


FORBIDDEN_SOURCE = re.compile(
    r"\b(?:this_thread\s*::\s*yield|sched_yield|pthread_yield|sleep_for|sleep_until|usleep|nanosleep)\b"
)
CPP_TOKEN = re.compile(
    r'//|/\*|(?<!\w)[uUL8]*R"(?P<delimiter>[^\s()\\]{0,16})\('
    r"""|\b[0-9](?:[\w.]|'(?=\w))*|["']"""
)


def strip_cpp_literals_and_comments(source):
    result = list(source)
    pos = 0
    while match := CPP_TOKEN.search(source, pos):
        token = match.group()
        pos = match.end()
        if token[0].isdigit():
            continue
        if token in ('"', "'"):
            while pos < len(source) and source[pos] != "\n":
                ch = source[pos]
                pos += 1
                if ch == "\\":
                    pos += 1
                elif ch == token:
                    break
        else:
            if token == "//":
                terminator = "\n"
            elif token == "/*":
                terminator = "*/"
            else:
                terminator = ")" + match["delimiter"] + '"'
            end = source.find(terminator, pos)
            pos = len(source) if end < 0 else end + len(terminator)
        result[match.start():pos] = re.sub(r"[^\n]", " ", source[match.start():pos])
    return "".join(result)


def validate_forbidden_source_tokens():
    violations = []
    for folder in ("common", "core", "protocol", "kv", "tools", "tests"):
        for path in sorted((ROOT / folder).rglob("*")):
            if path.suffix not in {".h", ".hpp", ".cc", ".cpp"} or not path.is_file():
                continue
            source = path.read_text()
            splices = [m.start() - 2 * i for i, m in enumerate(re.finditer(r"\\\n", source))]
            code = strip_cpp_literals_and_comments(source.replace("\\\n", ""))
            for match in FORBIDDEN_SOURCE.finditer(code):
                line = 1 + code.count("\n", 0, match.start()) + bisect_right(splices, match.start())
                violations.append(f"{path.relative_to(ROOT)}:{line}: {match.group()}")
    if violations:
        raise ValueError("forbidden source tokens:\n" + "\n".join(violations))


def exact_keys(obj, keys, label):
    if not isinstance(obj, dict) or set(obj) != set(keys):
        raise ValueError(f"{label} must contain exactly {', '.join(keys)}")


def positive(value, label):
    if type(value) is not int or value <= 0:
        raise ValueError(f"{label} must be a positive integer")


def validate_tests(base):
    doc = ecg.load_jsonc(base)
    ecg.validate_base(doc, base)
    if doc["shared_memory"]["extra_swcc_size_mb"] != 0:
        raise ValueError("Tigon requires extra_swcc_size_mb=0")
    tests = doc.get("tests")
    exact_keys(tests, ("e2e_kv_bench", "e2e_latency_canary", "ycsb"), f"{base}: tests")
    bench = tests["e2e_kv_bench"]
    exact_keys(bench, ("production", "fixed_latency"), f"{base}: tests.e2e_kv_bench")
    for profile, counts in bench.items():
        exact_keys(counts, ("small", "uniform", "large"), f"{base}: {profile}")
        for workload, count in counts.items():
            positive(count, f"{base}: {profile}.{workload}")
    positive(tests["e2e_latency_canary"], f"{base}: tests.e2e_latency_canary")
    ycsb = tests["ycsb"]
    exact_keys(ycsb, ("record_count", "operation_count", "workloads"), f"{base}: tests.ycsb")
    for key in ("record_count", "operation_count"):
        positive(ycsb[key], f"{base}: tests.ycsb.{key}")
    if not isinstance(ycsb["workloads"], str):
        raise ValueError(f"{base}: tests.ycsb.workloads must be a comma-separated string")
    trace.parse_workloads(ycsb["workloads"])


def validate_trace(path, selector):
    doc = trace.load_jsonc(path)
    required = {"phase", "phase_barrier_base_port", "batch_ops", "value_seed", "phases"}
    unknown = set(doc) - required - set(trace.DEFAULTS) - {"nodes", "key_bytes", "partition_boundaries"}
    if required - doc.keys() or unknown:
        raise ValueError(f"{path}: missing {sorted(required - doc.keys())}, unknown {sorted(unknown)}")
    if not isinstance(doc["phases"], dict) or not doc["phases"]:
        raise ValueError(f"{path}: expected nonempty phases")
    trace.validate_phase(doc["phase"])
    if doc["phase"] not in doc["phases"]:
        raise ValueError(f"{path}: undeclared phase {doc['phase']}")
    for name, phase in doc["phases"].items():
        trace.validate_phase(name)
        if not isinstance(phase, dict) or set(phase) not in ({"trace_dir"}, {"trace_dir", "ops"}):
            raise ValueError(f"{path}: {name} requires trace_dir and accepts optional ops")
        ops = phase.get("ops", [])
        if not isinstance(ops, list) or not all(isinstance(op, str) for op in ops):
            raise ValueError(f"{path}: invalid ops for {name}, expected a list of strings")
        if not isinstance(phase["trace_dir"], str) or not phase["trace_dir"]:
            raise ValueError(f"{path}: invalid trace_dir for {name}")
        trace._resolve_trace_dir(phase["trace_dir"], path, ROOT, name)
    for key in ("phase_barrier_base_port", "batch_ops", "value_seed"):
        positive(doc[key], f"{path}: {key}")
    if doc["phase_barrier_base_port"] > 65526:
        raise ValueError(f"{path}: invalid barrier port")
    subprocess.run([sys.executable, str(ROOT / "scripts/e2e/trace_contract.py"), "resolve",
                    "--trace-config", str(path), "--experiment-config", str(selector)],
                   cwd=ROOT, check=True, stdout=subprocess.DEVNULL)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--config", "--overlay", type=Path)
    args = parser.parse_args()
    os.environ["CXLKV_PROJECT_ROOT"] = str(ROOT)
    try:
        presets = json.loads((ROOT / "CMakePresets.json").read_text())
        names = {"dev", "asan", "coherence", "valgrind", "bench", "bench-sim", "bench-prof"}
        for section in ("configurePresets", "buildPresets", "testPresets"):
            expected = names if section != "testPresets" else {"dev", "asan", "valgrind", "coherence"}
            if {p["name"] for p in presets[section] if not p.get("hidden")} != expected:
                raise ValueError(f"invalid {section}")
        for name in ("cloudlab", "local", "xz_scripts"):
            if (ROOT / name).readlink() != Path("thirdparty_libs/cxl_vm_infra") / name or not (ROOT / name).is_dir():
                raise ValueError(f"invalid link {name}")
        for directory, files in {
            "scripts": "run_full_test_flow.sh run_tigon_latencycheck_test.sh build_tigon_latencycheck.sh restore_thirdparty_deps.fish",
            "scripts/e2e": ("tigon_contract.py tigon_cli_test.py trace_contract.py n_vm_ssh_e2e_common.sh harness_common.sh "
                            "prepare_ycsb_traces.sh run_vm_e2e.sh run_vm_trace.sh run_hwcc_matrix.sh "
                            "run_baseline_perf.sh baseline_summary.py harness_contract_test.sh trace_contract_test.sh test_remote_env.sh"),
            "tools": ("run_e2e_kv_bench.sh run_e2e_latency_canary.sh run_e2e_trace.sh "
                      "summarize_e2e_perf.py summarize_e2e_trace_rounds.py trace_config_example.jsonc"),
        }.items():
            for name in files.split():
                path = ROOT / directory / name
                if not path.is_file() or not path.stat().st_size:
                    raise ValueError(f"missing {path}")
                if name.endswith(".sh"):
                    subprocess.run(["bash", "-n", path], check=True)
                elif name.endswith(".py"):
                    compile(path.read_text(), str(path), "exec")
        validate_forbidden_source_tokens()
        if args.config:
            validate_experiment_overlay(args.config, ROOT)
            validate_tests(ecg.resolve_base_config_path(args.config, ROOT))
            print(f"validated {args.config}")
            return 0
        for base in ecg.HOST_CLASS_BASES.values():
            validate_tests(ROOT / base)
        overlays = ecg.available_node_configs(ROOT)
        if len(overlays) != 14 or sum(path.startswith("cloudlab/") for path in overlays) != 13:
            raise ValueError("expected 13 CloudLab overlays and 1 local overlay")
        for overlay in overlays:
            validate_experiment_overlay(ROOT / overlay, ROOT)
        selector = ecg.resolve_node_config_path(os.environ.get(ecg.SELECTOR_ENV), ROOT)
        traces = sorted(ROOT.glob("tools/trace_config_example.jsonc"))
        if not traces:
            raise ValueError("no trace config found")
        for path in traces:
            validate_trace(path, selector)
    except (ecg.ConfigError, OSError, ValueError, subprocess.CalledProcessError) as exc:
        parser.error(str(exc))
    print(f"TIGON configs validated (2 bases, {len(overlays)} C++/Python overlays, "
          f"{len(traces)} trace config)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
