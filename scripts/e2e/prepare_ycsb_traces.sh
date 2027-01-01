#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$script_dir/../.." && pwd)"
ycsb="$root/thirdparty_libs/YCSB-cpp"
generator="$ycsb/scripts/generate_cxlkv_trace.sh"
ycsb_build="$root/build-ycsb"

out="$root/exp_data/ycsb_traces"
publish_dir=""
trace_config="$root/tools/trace_config_example.jsonc"
export PYTHONPATH="$script_dir" PYTHONDONTWRITEBYTECODE=1
records=""
operations=""
workers=""
workloads=""
contract_args=()
batch_ops=4096
value_seed=4851300051586183745

usage() {
  cat <<'USAGE'
Usage: scripts/e2e/prepare_ycsb_traces.sh [options]
  --out-dir DIR
  --publish-dir DIR
  --trace-config PATH
  --record-count N
  --operation-count N
  --workers N
  --workloads a,b,c,d,e,f,a-uniform,delete
  --value-size-bytes N
  --request-distribution zipfian|uniform
  --delete-proportion P
  --batch-ops N
  --value-seed N
USAGE
}

need_value() {
  (($# >= 2)) || { echo "missing value for $1" >&2; exit 2; }
}

while (($#)); do
  case "$1" in
    --publish-dir) need_value "$@"; publish_dir=$2; shift 2 ;;
    --out-dir) need_value "$@"; out=$2; shift 2 ;;
    --trace-config) need_value "$@"; trace_config=$2; shift 2 ;;
    --record-count) need_value "$@"; records=$2; shift 2 ;;
    --operation-count) need_value "$@"; operations=$2; shift 2 ;;
    --workers) need_value "$@"; workers=$2; shift 2 ;;
    --workloads) need_value "$@"; workloads=$2; shift 2 ;;
    --batch-ops) need_value "$@"; batch_ops=$2; shift 2 ;;
    --value-size-bytes|--request-distribution|--delete-proportion) need_value "$@"; contract_args+=("$1" "$2"); shift 2 ;;
    --value-seed) need_value "$@"; value_seed=$2; shift 2 ;;
    --help|-h) usage; exit 0 ;;
    *) echo "unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

config_get() {
  python3 "$root/xz_scripts/fish_utils/experiment_config_get.py" "${CXLKV_EXPERIMENT_CONFIG_JSONC:-}" "$1"
}
records=${records:-$(config_get tests.ycsb.record_count)}
operations=${operations:-$(config_get tests.ycsb.operation_count)}
workloads=${workloads:-$(config_get tests.ycsb.workloads)}
workers=${workers:-$(config_get guest_cpu.foreground | python3 -c 'import json, sys; print(len(json.load(sys.stdin)))')}

trace_config="$(realpath -m "$trace_config")"
[[ -f "$trace_config" ]] || { echo "missing trace config: $trace_config" >&2; exit 2; }
[[ -x "$generator" ]] || { echo "missing YCSB trace generator: $generator" >&2; exit 2; }
[[ "$records" =~ ^[1-9][0-9]*$ && "$operations" =~ ^[1-9][0-9]*$ &&
   "$workers" =~ ^[1-9][0-9]*$ && "$batch_ops" =~ ^[1-9][0-9]*$ &&
   "$value_seed" =~ ^[0-9]+$ ]] || {
  echo "record/operation/worker/batch/seed values must be valid integers" >&2
  exit 2
}
IFS=, read -r -a selected_workloads <<<"$workloads"
nodes="$(config_get vm.count)"
mkdir -p "$out"

contract=$(python3 "$root/scripts/e2e/trace_contract.py" resolve \
  --experiment-config "${CXLKV_EXPERIMENT_CONFIG_JSONC:-}" \
  --trace-config "$trace_config" --profile fixed-latency \
  --record-count "$records" --operation-count "$operations" \
  --trace-workers-per-vm "$workers" --workloads "$workloads" \
  --batch-ops "$batch_ops" --value-seed "$value_seed" "${contract_args[@]}")
read -r value_size_bytes request_distribution delete_proportion delete_distribution < <(
  python3 - "$contract" <<'PY'
import json, sys
contract = json.loads(sys.argv[1])
v = contract["values"]
print(v["value_size_bytes"], v["request_distribution"], v["delete_proportion"], contract["delete_distribution"])
PY
)

python3 - "$out/trace_config.jsonc" "$workers" "$batch_ops" "$value_seed" "$workloads" <<'PY'
import json
import sys
from pathlib import Path

target, workers, batch_ops, value_seed, workloads = sys.argv[1:]
from trace_contract import phase_name_for_workload
phases = {"load": {"trace_dir": "load"}}
for workload in workloads.split(","):
    phase = phase_name_for_workload(workload)
    phases[phase] = {"trace_dir": phase}
doc = {
    "phase": "load",
    "phase_barrier_base_port": 31000,
    "trace_workers_per_vm": int(workers),
    "batch_ops": int(batch_ops),
    "value_seed": int(value_seed),
    "phases": phases,
}
Path(target).write_text(json.dumps(doc, indent=2, sort_keys=True) + "\n")
PY

export CCACHE_DIR="$root/.cxlkv/ccache"
export CCACHE_TEMPDIR="$root/.cxlkv/tmp/ccache"
export CCACHE_MAXSIZE=20G CCACHE_COMPRESS=1 CCACHE_BASEDIR="$root" CCACHE_NOHASHDIR=1
export CCACHE_SLOPPINESS=pch_defines,time_macros
export CMAKE_C_COMPILER_LAUNCHER=ccache CMAKE_CXX_COMPILER_LAUNCHER=ccache
mkdir -p "$CCACHE_DIR" "$CCACHE_TEMPDIR"
if [[ -f "$ycsb_build/CMakeCache.txt" ]]; then
  for lang in C CXX; do
    if ! grep -Eq "^CMAKE_${lang}_COMPILER_LAUNCHER:[^=]*=.*ccache" "$ycsb_build/CMakeCache.txt"; then
      rm -rf -- "$ycsb_build"
      break
    fi
  done
fi

common_args=(
  --output-dir "$out"
  --build-dir "$ycsb_build"
  --nodes "$nodes"
  --threads-per-node "$workers"
  --record-count "$records"
  --operation-count "$operations"
  --field-count 1
  --field-length "$value_size_bytes"
  --key-prefix user
  --zero-padding 28
  --force
)
"$generator" "${common_args[@]}" \
  --workload "$ycsb/workloads/workloadc" --run-name workloadc \
  --phase load --request-distribution "$request_distribution"

for workload in "${selected_workloads[@]}"; do
  file=workload$workload
  phase=$file
  dist=$request_distribution
  extra_args=()
  case $workload in
    a|b|c|e) ;;
    a-uniform) file=workloada; phase=workloada_uniform; dist=uniform ;;
    d) dist=latest ;;
    f) extra_args=(--property writeallfields=true) ;;
    delete)
      file=workload_delete
      phase=delete
      dist=$delete_distribution
      extra_args=(--delete-proportion "$delete_proportion") ;;
    *) exit 2 ;;
  esac
  "$generator" "${common_args[@]}" --workload "$ycsb/workloads/$file" --run-name "$phase" \
    --phase run --request-distribution "$dist" "${extra_args[@]}"
done

python3 - "$out/trace_manifest.json" "$trace_config" "$records" "$operations" \
  "$workers" "$workloads" "$batch_ops" "$value_seed" "$out" "$nodes" "${publish_dir:-$out}" "$contract" <<'PY'
import hashlib
import json
import os
import sys
import tempfile
from pathlib import Path

target, source, records, operations, workers, workloads, batch_ops, value_seed, output_root, nodes, publish_dir, contract = sys.argv[1:]
contract = json.loads(contract)
params = {key: contract["values"][key] for key in ("value_size_bytes", "request_distribution", "delete_proportion")}
params["delete_distribution"] = contract["delete_distribution"]
from trace_contract import scan_workers
from trace_contract import phase_name_for_workload
output_root = Path(output_root)

replay = output_root / "trace_config.jsonc"
config = json.loads(replay.read_text())
from trace_contract import load_jsonc
source_doc = load_jsonc(Path(source))
for field in ("key_bytes", "partition_boundaries", "phase_barrier_base_port"):
    if field in source_doc:
        config[field] = source_doc[field]
config.update(params)
phase_kinds = {}
phase_counts = {}
phase_hashes = {}
names = [f"worker{i}.txt" for i in range(int(nodes) * int(workers))]
for phase in ["load", *(phase_name_for_workload(w) for w in workloads.split(","))]:
    directory = output_root / phase
    if directory.is_symlink() or {p.name for p in directory.glob("worker*.txt")} != set(names):
        raise SystemExit(f"invalid worker file set: {directory}")
    files = [directory / name for name in names]
    if any(worker.is_symlink() or not worker.is_file() for worker in files):
        raise SystemExit(f"invalid worker file: {directory}")
    phase_counts[phase], phase_kinds[phase], phase_hashes[phase] = scan_workers(files)
    config["phases"][phase]["ops"] = phase_kinds[phase]
replay.write_text(json.dumps(config, indent=2, sort_keys=True) + "\n")
manifest = {
    "schema_version": 1,
    "source_trace_config": str(Path(source).resolve()),
    "source_trace_config_sha256": hashlib.sha256(Path(source).read_bytes()).hexdigest(),
    "replay_trace_config": str(Path(publish_dir).absolute() / "trace_config.jsonc"),
    "replay_trace_config_sha256": hashlib.sha256(
        (Path(target).parent / "trace_config.jsonc").read_bytes()
    ).hexdigest(),
    "record_count": int(records),
    "operation_count": int(operations),
    "trace_workers_per_vm": int(workers),
    "vm_count": int(nodes),
    "workloads": workloads.split(","),
    "batch_ops": int(batch_ops),
    "value_seed": int(value_seed),
    "key_size_bytes": 32,
    **params,
    "phase_op_kinds": phase_kinds,
    "generator": "thirdparty_libs/YCSB-cpp/scripts/generate_cxlkv_trace.sh",
    "update_expansion_is_physical_and_is_not_operation_count": False,
    "rmw_expansion_workloads": ["f"] if "f" in workloads.split(",") else [],
    "phase_worker_sha256": phase_hashes,
    "phase_physical_command_counts": phase_counts,
    "load_physical_command_count": phase_counts["load"],
    "physical_operation_count": sum(
        phase_counts[phase_name_for_workload(workload)] for workload in workloads.split(",")
    ),
    "physical_trace_command_count": sum(phase_counts.values()),
}
with tempfile.NamedTemporaryFile("w", dir=output_root, delete=False) as stream:
    json.dump(manifest, stream, indent=2, sort_keys=True)
    stream.write("\n")
os.replace(stream.name, target)
PY
