#!/usr/bin/env python3
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import sys
from decimal import Decimal
from pathlib import Path
from typing import Any, Callable

sys.dont_write_bytecode = True
_LIB = Path(__file__).resolve().parents[2] / "thirdparty_libs/cxl_vm_infra/scripts/lib"
if str(_LIB) not in sys.path:
    sys.path.insert(0, str(_LIB))
from jsonc import load_jsonc as read_jsonc

sys.path.insert(0, str(_LIB.parents[1] / "xz_scripts/fish_utils"))
import experiment_config_get as ecg


DEFAULTS: dict[str, Any] = {
    "value_size_bytes": 32,
    "request_distribution": "zipfian",
    "delete_proportion": "1.0",
    "record_count": 10_000_000,
    "operation_count": 2_000_000,
    "trace_workers_per_vm": 4,
    "workloads": ["a", "b", "c", "d", "e", "f", "a-uniform", "delete"],
    "load_policy": "per-workload",
    "warmup_rounds": 0,
    "rounds": 1,
    "round_timeout_sec": 7_200,
    "total_timeout_sec": 14_400,
    "batch_ops": 4_096,
    "value_seed": 4_851_300_051_586_183_745,
}

ENV_NAMES = {
    "value_size_bytes": "E2E_VALUE_SIZE_BYTES",
    "request_distribution": "E2E_REQUEST_DISTRIBUTION",
    "delete_proportion": "E2E_DELETE_PROPORTION",
    "record_count": "E2E_RECORD_COUNT",
    "operation_count": "E2E_OPERATION_COUNT",
    "trace_workers_per_vm": "E2E_TRACE_WORKERS_PER_VM",
    "workloads": "E2E_WORKLOADS",
    "load_policy": "E2E_LOAD_POLICY",
    "warmup_rounds": "E2E_WARMUP_ROUNDS",
    "rounds": "E2E_ROUNDS",
    "round_timeout_sec": "E2E_ROUND_TIMEOUT_SEC",
    "total_timeout_sec": "E2E_TOTAL_TIMEOUT_SEC",
    "batch_ops": "E2E_BATCH_OPS",
    "value_seed": "E2E_VALUE_SEED",
}

INTEGER_FIELDS = {
    "value_size_bytes",
    "record_count",
    "operation_count",
    "trace_workers_per_vm",
    "warmup_rounds",
    "rounds",
    "round_timeout_sec",
    "total_timeout_sec",
    "batch_ops",
    "value_seed",
}


def load_jsonc(path: Path) -> dict[str, Any]:
    try:
        value = read_jsonc(path, object_pairs_hook=ecg.unique_object)
    except (OSError, json.JSONDecodeError) as exc:
        raise ValueError(f"invalid trace config {path}: {exc}") from exc
    if not isinstance(value, dict):
        raise ValueError("trace config root must be an object")
    return value


def fail(message: str) -> None:
    raise ValueError(message)


def phase_name_for_workload(w: str) -> str:
    if w == "a-uniform":
        return "workloada_uniform"
    if w == "delete":
        return w
    if w in {"a", "b", "c", "d", "e", "f"}:
        return f"workload{w}"
    fail("workloads must contain only lowercase a,b,c,d,e,f,a-uniform,delete")


def parse_workloads(value: Any) -> list[str]:
    if isinstance(value, list):
        parts = value
    elif isinstance(value, str):
        parts = value.split(",")
    else:
        fail("workloads must be a lowercase comma-separated string")
    if not parts or any(not isinstance(item, str) for item in parts):
        fail("workloads must be a lowercase comma-separated string")
    for w in parts:
        phase_name_for_workload(w)
    if len(set(parts)) != len(parts):
        fail("workloads must not contain duplicates")
    return list(parts)


def parse_positive(name: str, value: Any, allow_zero: bool = False) -> int:
    if isinstance(value, bool):
        fail(f"{name} must be an integer")
    if isinstance(value, str):
        if not re.fullmatch(r"[0-9]+", value):
            fail(f"{name} must be an integer")
        value = int(value)
    if not isinstance(value, int):
        fail(f"{name} must be an integer")
    if value < 0 or (value == 0 and not allow_zero):
        fail(f"{name} must be {'non-negative' if allow_zero else 'positive'}")
    return value


def parse_load_policy(value: Any) -> str:
    if not isinstance(value, str) or value not in {"per-workload", "per-round", "once"}:
        fail("load_policy must be per-workload, per-round, or once")
    return value


def experiment_defaults(selector: str | None) -> dict[str, Any]:
    selector = selector or os.environ.get(ecg.SELECTOR_ENV, "")
    if not selector:
        return {}
    try:
        experiment, _ = ecg.load_experiment_config(selector)
    except ecg.ConfigError as exc:
        raise ValueError(str(exc)) from exc
    return {
        **experiment.get("tests", {}).get("ycsb", {}),
        "vm_count": experiment["vm"]["count"],
        "trace_workers_per_vm": len(experiment["guest_cpu"]["foreground"]),
    }


def resolve_value(
    name: str,
    args: argparse.Namespace,
    document: dict[str, Any],
    defaults: dict[str, Any],
    converter: Callable[[Any], Any],
) -> tuple[Any, str]:
    cli_value = getattr(args, name)
    if cli_value is not None:
        return converter(cli_value), "cli"
    env_name = ENV_NAMES[name]
    if env_name in os.environ:
        return converter(os.environ[env_name]), "env"
    if name in document:
        return converter(document[name]), "trace_config"
    if name in defaults:
        return converter(defaults[name]), "experiment_config"
    return converter(DEFAULTS[name]), "default"


def validate_phase(phase: str) -> None:
    if not isinstance(phase, str) or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]*", phase):
        fail(f"invalid phase: {phase!r}")


def distribution(value: str) -> str:
    if value not in ("zipfian", "uniform"):
        fail("request_distribution must be zipfian or uniform")
    return value


def proportion(value: Any) -> str:
    text = str(value)
    if not re.fullmatch(r"(?:[0-9]+(?:[.][0-9]*)?|[.][0-9]+)", text) or not 0 < Decimal(text) <= 1:
        fail("delete_proportion must be a decimal in (0, 1]")
    return "1.0" if Decimal(text) == 1 else format(Decimal(text), "f").rstrip("0")


def scan_workers(paths):
    count = 0
    kinds = set()
    hashes = {}
    for path in paths:
        digest = hashlib.sha256()
        with path.open("rb") as stream:
            for line in stream:
                digest.update(line)
                line = line.lstrip()
                if not line or line.startswith(b"#"):
                    continue
                op = line.split(None, 1)[0]
                if op not in (b"GET", b"PUT", b"DELETE", b"SCAN"):
                    fail(f"unknown operation in {path}: {op!r}")
                kinds.add(op)
                count += 1
        hashes[path.name] = digest.hexdigest()
    return count, sorted(op.decode() for op in kinds), hashes


def resolve(args: argparse.Namespace) -> dict[str, Any]:
    trace_config = Path(args.trace_config).resolve()
    document = load_jsonc(trace_config)
    defaults = experiment_defaults(args.experiment_config)
    resolved: dict[str, Any] = {}
    sources: dict[str, str] = {}
    converters: dict[str, Callable[[Any], Any]] = {
        name: (lambda value, field=name: parse_positive(field, value, field in {"warmup_rounds", "value_seed"}))
        for name in INTEGER_FIELDS
    }
    converters["request_distribution"] = distribution
    converters["delete_proportion"] = proportion
    converters["workloads"] = parse_workloads
    converters["load_policy"] = parse_load_policy
    if args.phases is not None and not args.skip_ycsb_gen:
        fail("--phases requires --skip-ycsb-gen")
    for name in DEFAULTS:
        if name == "workloads" and args.skip_ycsb_gen and args.workloads is None:
            resolved[name], sources[name] = [], "phases"
            continue
        resolved[name], sources[name] = resolve_value(
            name, args, document, defaults, converters[name]
        )
    if sources["request_distribution"] in ("cli", "env"):
        delete_distribution = resolved["request_distribution"]
    else:
        delete_distribution = distribution(document.get("delete_distribution", "uniform"))
    workers = resolved["trace_workers_per_vm"]
    available = defaults.get("trace_workers_per_vm")
    nodes = checked_nodes(document, workers, available)
    if not args.skip_ycsb_gen:
        for index, entry in enumerate(nodes):
            if directory := _text(entry, "trace_dir"):
                _check_raw_path(directory, f"nodes[{index}].trace_dir")
    phases = document.get("phases")
    if not isinstance(phases, dict) or not phases:
        fail("trace config requires a nonempty phases object")
    for phase in phases:
        validate_phase(phase)
    if "phase" in document:
        validate_phase(document["phase"])
    if args.skip_ycsb_gen and args.workloads is None:
        selected = list(phases) if args.phases is None else args.phases.split(",")
    else:
        selected = ["load", *(phase_name_for_workload(w) for w in resolved["workloads"])]
    if len(set(selected)) != len(selected):
        fail("phases must not contain duplicates")
    has_load_first = selected[0] == "load" and len(selected) > 1
    phase_paths = {}
    plans = {}
    counts, kinds, hashes = {}, {}, {}
    vm_count = args.vm_count if args.vm_count is not None else defaults.get("vm_count")
    if vm_count is None:
        vm_count = 1 + max((_uint(node, "node_id", True) for node in nodes), default=0)
    width = document.get("key_bytes", 32)
    if type(width) is not int or width not in (8, 16, 32):
        fail("invalid key_bytes")
    width = parse_positive("key_bytes", os.getenv("CXL_KV_BENCH_KEY_BYTES") or width, False)
    if width not in (8, 16, 32):
        fail("invalid key_bytes")
    if "partition_boundaries" in document:
        bounds = document["partition_boundaries"]
        if (not isinstance(bounds, list) or not bounds or len(bounds) != vm_count-1 or
                any(not isinstance(b, str) or not b or len(b.encode()) > width for b in bounds)
                or bounds != sorted(set(bounds))):
            fail("invalid partition_boundaries")
    for phase in selected:
        validate_phase(phase)
        entry = phases.get(phase)
        if not isinstance(entry, dict) or not (raw := _text(entry, "trace_dir")):
            fail(f"trace config is missing phases.{phase}.trace_dir")
        if not args.skip_ycsb_gen:
            _check_raw_path(raw, f"phases.{phase}.trace_dir")
        phase_paths[phase] = str((trace_config.parent / raw).resolve())
        if args.skip_ycsb_gen:
            rows = worker_plan(trace_config, document, phase, vm_count, None, workers, available)
            plans[phase] = rows
            counts[phase], kinds[phase], hashes[phase] = scan_workers(
                Path(directory) / f"worker{i}.txt"
                for _, first, count, directory in rows for i in range(first, first + count)
            )
    result = {
        "schema_version": 1,
        "trace_config": str(trace_config),
        "trace_config_sha256": hashlib.sha256(trace_config.read_bytes()).hexdigest(),
        "profile": args.profile,
        "values": resolved,
        "delete_distribution": delete_distribution,
        "sources": sources,
        "phase_trace_dirs": phase_paths,
        "selected_phases": selected,
        "has_load_first": has_load_first,
        "skip_ycsb_gen": args.skip_ycsb_gen,
        "workload_phases": selected[1:] if has_load_first else selected,
    }
    if args.skip_ycsb_gen:
        total = sum(counts.values())
        load = counts.get("load", 0)
        result.update(
            phase_worker_plans=plans,
            phase_op_kinds=kinds,
            phase_worker_sha256=hashes,
            phase_physical_command_counts=counts,
            load_physical_command_count=load,
            physical_operation_count=total - load,
            physical_trace_command_count=total,
        )
        for name, count in (("record_count", load or total), ("operation_count", total - load)):
            if sources[name] != "cli":
                resolved[name], sources[name] = count, "physical_trace"
    return result


UINT32_MAX = 0xFFFF_FFFF


def _uint(obj: dict[str, Any], key: str, required: bool) -> int | None:
    if key not in obj or obj[key] is None:
        if required:
            fail(f"missing required key: {key}")
        return None
    value = obj[key]
    if isinstance(value, bool) or not isinstance(value, int):
        fail(f"key '{key}' must be integer, got {type(value).__name__}")
    if value < 0:
        fail(f"key '{key}' must be non-negative, got {value}")
    if value > UINT32_MAX:
        fail(f"key '{key}' exceeds UINT32_MAX: {value}")
    return value


def checked_nodes(document: dict[str, Any], workers: int, available: int | None) -> list[dict[str, Any]]:
    if available is not None and workers > available:
        fail(f"trace_workers_per_vm exceeds guest_cpu.foreground count {available}")
    nodes = document.get("nodes")
    if nodes is None:
        return []
    if not isinstance(nodes, list):
        fail("'nodes' must be an array")
    for index, entry in enumerate(nodes):
        if not isinstance(entry, dict):
            fail("nodes[] entries must be objects")
        count = _uint(entry, "trace_workers", False)
        if available is not None and count is not None and count > available:
            fail(f"nodes[{index}].trace_workers exceeds guest_cpu.foreground count {available}")
    return nodes


def _text(obj: dict[str, Any], key: str) -> str | None:
    if key not in obj or obj[key] is None:
        return None
    value = obj[key]
    if not isinstance(value, str):
        fail(f"key '{key}' must be string, got {type(value).__name__}")
    return value


def _check_raw_path(value: str, label: str) -> None:
    if any(ch in " \t\n\r" for ch in value):
        fail(f"{label} must not contain whitespace: {value!r}")
    if ".." in Path(value).parts:
        fail(f"{label} must not contain '..': {value}")


def _inside_repo(path: Path, repo_root: Path, label: str) -> Path:
    resolved = path.resolve()
    repo = repo_root.resolve()
    if resolved != repo and repo not in resolved.parents:
        fail(f"{label} must be inside the repository root: {resolved}")
    return resolved


def _resolve_trace_dir(raw: str, config_path: Path, repo_root: Path | None, label: str) -> Path:
    if not raw:
        fail(f"{label} is missing or empty")
    if repo_root is None:
        return (config_path.parent / raw).resolve()
    _check_raw_path(raw, label)
    path = Path(raw)
    if not path.is_absolute():
        path = config_path.parent / path
    return _inside_repo(path, repo_root, label)


def phase_plan(
    config_path: Path, phase: str, vm_count: int, repo_root: Path,
    experiment_config: str | None = None,
) -> list[tuple[int, int, int, str]]:
    _inside_repo(config_path, repo_root, "trace config")
    document = load_jsonc(config_path)
    available = experiment_defaults(experiment_config).get("trace_workers_per_vm")
    if "trace_workers_per_vm" not in document and available is not None:
        workers = available
    else:
        workers = _uint(document, "trace_workers_per_vm", True)
    return worker_plan(config_path, document, phase, vm_count, repo_root, workers, available)


def worker_plan(
    config_path: Path, document: dict[str, Any], phase: str, vm_count: int,
    repo_root: Path | None, workers: int, available: int | None,
) -> list[tuple[int, int, int, str]]:
    if vm_count < 1:
        fail(f"invalid vm.count={vm_count}")
    validate_phase(phase)
    phases = document.get("phases")
    if not isinstance(phases, dict):
        fail("missing or invalid 'phases' object")
    phase_obj = phases.get(phase)
    if not isinstance(phase_obj, dict):
        fail(f"phase '{phase}' not found in phases")
    raw_dir = _text(phase_obj, "trace_dir")
    if not raw_dir:
        fail(f"phases.{phase}.trace_dir is missing or empty")
    phase_dir = _resolve_trace_dir(
        raw_dir, config_path, repo_root, f"phases.{phase}.trace_dir"
    )
    if workers < 1:
        fail("trace_workers_per_vm must be >= 1")
    overrides: dict[int, dict[str, Any]] = {}
    for entry in checked_nodes(document, workers, available):
        node_id = _uint(entry, "node_id", True)
        if node_id in overrides:
            fail(f"duplicate node_id={node_id}")
        if node_id >= vm_count:
            fail(f"nodes entry has invalid node_id={node_id}")
        trace_first = _uint(entry, "trace_first", False)
        trace_workers = entry.get("trace_workers")
        if trace_workers is not None and trace_workers < 1:
            fail(f"nodes entry node_id={node_id} has invalid trace_workers={trace_workers}")
        raw_node_dir = _text(entry, "trace_dir")
        node_dir = None
        if raw_node_dir is not None:
            node_dir = _resolve_trace_dir(
                raw_node_dir, config_path, repo_root, f"nodes[{node_id}].trace_dir"
            )
        overrides[node_id] = {
            "trace_first": trace_first,
            "trace_workers": trace_workers,
            "trace_dir": node_dir,
        }
    rows: list[tuple[int, int, int, str]] = []
    used: dict[int, int] = {}
    for node in range(vm_count):
        first = node * workers
        count = workers
        directory = phase_dir
        override = overrides.get(node)
        if override:
            if override["trace_first"] is not None:
                first = override["trace_first"]
            if override["trace_workers"] is not None:
                count = override["trace_workers"]
            if override["trace_dir"] is not None:
                directory = override["trace_dir"]
        if first > UINT32_MAX - count + 1:
            fail(f"node {node}: trace range overflow (first={first} workers={count})")
        last = first + count - 1
        for trace_no in range(first, last + 1):
            trace_file = directory / f"worker{trace_no}.txt"
            if not trace_file.is_file():
                fail(f"node {node}: missing trace file: {trace_file}")
            if repo_root is not None:
                _inside_repo(trace_file, repo_root, "trace file")
            owner = used.get(trace_no)
            if owner is not None:
                fail(
                    f"trace number {trace_no} is assigned to both node {owner} and node {node}"
                )
            used[trace_no] = node
        rows.append((node, first, count, str(directory)))
    return rows


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    resolve_parser = sub.add_parser("resolve")
    resolve_parser.add_argument("--experiment-config")
    resolve_parser.add_argument("--trace-config", required=True)
    resolve_parser.add_argument(
        "--profile",
        choices=["production", "fixed-latency"],
        default="fixed-latency",
    )
    resolve_parser.add_argument("--skip-ycsb-gen", action="store_true")
    resolve_parser.add_argument("--vm-count", type=int)
    selection = resolve_parser.add_mutually_exclusive_group()
    selection.add_argument("--phases")
    for name in DEFAULTS:
        group = selection if name == "workloads" else resolve_parser
        group.add_argument("--" + name.replace("_", "-"), dest=name, default=None)
    phase_parser = sub.add_parser("phase")
    phase_parser.add_argument("--experiment-config")
    phase_parser.add_argument("--trace-config", required=True)
    phase_parser.add_argument("--phase", required=True)
    phase_parser.add_argument("--vm-count", required=True, type=int)
    phase_parser.add_argument("--repo-root", required=True)
    args = parser.parse_args()
    try:
        if args.command == "resolve":
            print(json.dumps(resolve(args), sort_keys=True, separators=(",", ":")))
        else:
            rows = phase_plan(
                Path(args.trace_config),
                args.phase,
                args.vm_count,
                Path(args.repo_root),
                args.experiment_config,
            )
            for node, first, count, directory in rows:
                print(f"{node}\t{first}\t{count}\t{directory}")
    except (ValueError, OSError) as exc:
        print(f"trace contract: {exc}", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
