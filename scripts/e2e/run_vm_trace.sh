#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$script_dir/harness_common.sh"
root=$PROJECT_ROOT

trace_spec_key() {
  python3 - "$@" <<'PY'
import hashlib
import json
import sys

source, records, operations, nodes, workers, workloads, batch, seed, size, dist, proportion, delete_dist = sys.argv[1:]
spec = dict(source_trace_config_sha256=source, record_count=int(records),
            operation_count=int(operations), vm_count=int(nodes), trace_workers=int(workers),
            workloads=workloads.split(","), batch_ops=int(batch), value_seed=int(seed),
            value_size_bytes=int(size), request_distribution=dist,
            delete_proportion=proportion, delete_distribution=delete_dist)
print(hashlib.sha256(json.dumps(spec, sort_keys=True, separators=(",", ":")).encode()).hexdigest())
PY
}

validate_trace_set() {
  TIGON_SOURCE_CONFIG="$source_trace_config" PYTHONPATH="$script_dir" python3 - "$1" "$2" "$3" "${trace_spec[@]}" <<'PY'
import hashlib
import json
import os
import sys
import tempfile
from pathlib import Path

mode, config_path, destination, source, records, operations, nodes, workers, workloads, batch, seed, size, dist, proportion, delete_dist = sys.argv[1:]
config_path = Path(config_path)
root = config_path.parent
manifest_path = root / "trace_manifest.json"
selected = workloads.split(",")
from trace_contract import phase_name_for_workload
phases = ["load", *(phase_name_for_workload(w) for w in selected)]
expected = dict(record_count=int(records), operation_count=int(operations), vm_count=int(nodes),
                trace_workers_per_vm=int(workers), batch_ops=int(batch), value_seed=int(seed),
                value_size_bytes=int(size), request_distribution=dist,
                delete_proportion=proportion, delete_distribution=delete_dist)

def require(ok, reason):
    if not ok:
        raise ValueError(reason)

def sha(path):
    require(path.is_file() and not path.is_symlink(), f"not a regular file: {path}")
    with path.open("rb") as stream:
        digest = hashlib.sha256()
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()

def write_json(path, data):
    with tempfile.NamedTemporaryFile("w", dir=path.parent, delete=False) as stream:
        json.dump(data, stream, indent=2, sort_keys=True)
        stream.write("\n")
    os.replace(stream.name, path)

def validate():
    require(root.resolve() == root and manifest_path.is_file() and not manifest_path.is_symlink(),
            f"invalid manifest: {manifest_path}")
    manifest = json.loads(manifest_path.read_text())
    require(sha(config_path) == manifest.get("replay_trace_config_sha256"), "replay_trace_config_sha256 mismatch")
    config = json.loads(config_path.read_text())
    for key, value in expected.items():
        require(manifest.get(key) == value, f"{key} mismatch")
    for key in ("trace_workers_per_vm", "batch_ops", "value_seed", "value_size_bytes",
                "request_distribution", "delete_proportion", "delete_distribution"):
        require(config.get(key) == expected[key], f"replay {key} mismatch")
    require(not any(node.get("trace_dir") for node in config.get("nodes", [])), "unexpected node trace_dir")
    if mode == "import":
        require(manifest["workloads"] == selected and set(config["phases"]) == set(phases), "workloads mismatch")
        require(set(manifest["phase_worker_sha256"]) == set(phases), "unexpected phase hashes")
    elif mode == "cache":
        require(manifest.get("source_trace_config_sha256") == source, "source_trace_config_sha256 mismatch")
        require(manifest.get("replay_trace_config") == str(Path(destination) / "trace_config.jsonc"),
                "replay_trace_config path mismatch")
        require(manifest["workloads"] == selected and set(config["phases"]) == set(phases), "workloads mismatch")
    else:
        require(set(selected) <= set(manifest["workloads"]), "missing selected workload")
    hashes = manifest.get("phase_worker_sha256")
    require(isinstance(hashes, dict), "missing phase_worker_sha256")
    names = {f"worker{i}.txt" for i in range(int(nodes) * int(workers))}
    counts = {}
    for phase in phases:
        raw = Path(config["phases"][phase]["trace_dir"])
        directory = root / raw
        require(raw.parts and not raw.is_absolute() and ".." not in raw.parts and not any(c.isspace() for c in str(raw)) and
                directory.resolve() == directory and directory.is_dir(), f"unsafe phase directory: {raw}")
        require(set(hashes.get(phase, {})) == names, f"incomplete phase_worker_sha256 phase={phase}")
        require({p.name for p in directory.glob("worker*.txt")} == names, f"worker-file-set phase={phase}")
        for name in sorted(names):
            require(sha(directory / name) == hashes[phase][name], f"phase_worker_sha256 mismatch phase={phase} file={name}")
        require(manifest["phase_op_kinds"][phase] == config["phases"][phase]["ops"],
                f"phase_op_kinds mismatch phase={phase}")
        count = manifest["phase_physical_command_counts"][phase]
        require(type(count) is int and count >= 0, f"invalid command count phase={phase}")
        counts[phase] = count
    totals = dict(load_physical_command_count=counts["load"],
                  physical_operation_count=sum(counts[p] for p in phases[1:]),
                  physical_trace_command_count=sum(counts.values()))
    if mode in ("cache", "import"):
        for key, value in totals.items():
            require(manifest.get(key) == value, f"{key} mismatch")
        if mode == "cache":
            return
    target = Path(destination)
    target.mkdir(parents=True, exist_ok=True)
    replay = target / "trace_config.jsonc"
    config["phases"] = {p: config["phases"][p] for p in phases}
    if "workloads" in config:
        config["workloads"] = selected
    if mode == "import":
        import shutil
        from trace_contract import load_jsonc
        template = Path(os.environ["TIGON_SOURCE_CONFIG"])
        source_config = load_jsonc(template)
        for field in ("key_bytes", "partition_boundaries", "nodes", "phase_barrier_base_port"):
            config.pop(field, None)
            if field in source_config:
                config[field] = source_config[field]
        for phase in phases:
            directory = root / config["phases"][phase]["trace_dir"]
            config["phases"][phase]["trace_dir"] = phase
            (target / phase).mkdir()
            for name in sorted(names):
                dest = target / phase / name
                shutil.copyfile(directory / name, dest)
                require(sha(dest) == hashes[phase][name], "imported worker SHA256 mismatch")
        manifest.update(source_trace_config=str(template), source_trace_config_sha256=source,
                        trace_source_cache=dict(path=str(root), manifest_sha256=sha(manifest_path),
                                                replay_sha256=sha(config_path)))
        replay_path = Path(os.environ["TIGON_CACHE_DEST"]) / replay.name
    else:
        replay_path = replay
    write_json(replay, config)
    manifest.update(totals, workloads=selected, phase_physical_command_counts=counts,
                    phase_op_kinds={p: manifest["phase_op_kinds"][p] for p in phases},
                    phase_worker_sha256={p: hashes[p] for p in phases},
                    replay_trace_config=str(replay_path), replay_trace_config_sha256=sha(replay))
    write_json(target / "trace_manifest.json", manifest)

try:
    validate()
except (ValueError, TypeError, KeyError, AttributeError, OSError, RuntimeError) as exc:
    raise SystemExit(f"trace-generation-reuse-invalid mode={mode}: {exc}")
PY
}

publish_trace_cache() (
  local tmp_cache_dir="$cache_root/.tmp.$spec_key.$$" stale="$cache_dir.stale.$$"
  mkdir -p "$cache_root" || exit 1
  [[ ! -e $stale && ! -L $stale ]] || exit 1
  mkdir "$tmp_cache_dir" || exit 1
  trap 'rm -rf -- "$tmp_cache_dir"' EXIT
  local -a distribution_args=()
  if [[ $request_distribution == "$delete_distribution" ]]; then
    distribution_args=(--request-distribution "$request_distribution")
  fi
  if [[ -n ${import_config:-} ]]; then
    TIGON_CACHE_DEST=$cache_dir validate_trace_set import "$import_config" "$tmp_cache_dir" || exit 1
  else
    bash "$(project_path "$TRACE_PREPARE_SCRIPT")" \
    --out-dir "$tmp_cache_dir" --publish-dir "$cache_dir" --trace-config "$source_trace_config" \
    --record-count "$record_count" --operation-count "$operation_count" \
    --workers "$trace_workers" --workloads "$workloads" \
    --value-size-bytes "$value_size_bytes" --delete-proportion "$delete_proportion" "${distribution_args[@]}" \
    --batch-ops "$batch_ops" --value-seed "$value_seed" || exit 1
  fi
  validate_trace_set cache "$tmp_cache_dir/trace_config.jsonc" "$cache_dir" || exit 1
  if [[ -e $cache_dir || -L $cache_dir ]]; then
    mv -T -- "$cache_dir" "$stale" || exit 1
  fi
  if ! mv -T -- "$tmp_cache_dir" "$cache_dir"; then
    if [[ -e $stale || -L $stale ]]; then mv -T -- "$stale" "$cache_dir"; fi
    exit 1
  fi
  rm -rf -- "$stale"
)

matching_source() {
  python3 - "$TIGON_TRACE_SOURCE_CACHE" "${trace_spec[@]}" <<'PY'
import json
import sys
from pathlib import Path

base, _, records, ops, nodes, workers, workloads, batch, seed, size, dist, prop, delete_dist = sys.argv[1:]
expected = dict(record_count=int(records), operation_count=int(ops), vm_count=int(nodes),
                trace_workers_per_vm=int(workers), workloads=workloads.split(","), batch_ops=int(batch),
                value_seed=int(seed), value_size_bytes=int(size), request_distribution=dist,
                delete_proportion=prop, delete_distribution=delete_dist)
base = Path(base).resolve()
for path in [base / "trace_manifest.json", *sorted(base.glob("*/trace_manifest.json"))]:
    if not path.is_file() or path.resolve() != path:
        continue
    try:
        doc = json.loads(path.read_text())
    except (ValueError, OSError):
        continue
    if isinstance(doc, dict) and all(doc.get(k) == v for k, v in expected.items()):
        print(path.with_name("trace_config.jsonc"))
        break
PY
}

prepare_trace_set() {
  local source_trace_manifest="${source_trace_config%/*}/trace_manifest.json"
  local cache_root="$runtime/e2e/trace_cache" spec_key cache_dir
  local -a trace_spec
  local source_sha import_config=
  source_sha="$(harness_hash_file "$source_trace_config")" || return 1
  trace_spec=("$source_sha" "$record_count" "$operation_count" "$vm_count" "$trace_workers"
              "$workloads" "$batch_ops" "$value_seed" "$value_size_bytes" "$request_distribution"
              "$delete_proportion" "$delete_distribution")
  if [[ -n ${TIGON_TRACE_SOURCE_CACHE:-} ]]; then
    import_config=$(matching_source) || return 1
  fi
  if [[ -z $import_config ]] && [[ -e $source_trace_manifest || -L $source_trace_manifest ]] &&
      validate_trace_set external "$source_trace_config" "$run_runtime/trace_meta"; then
    trace_generation_mode=reused
    trace_source_root="${source_trace_config%/*}"
    trace_config="$run_runtime/trace_meta/trace_config.jsonc"
    echo "TRACE_GENERATION_REUSED source=$source_trace_config"
  else
    spec_key=$(trace_spec_key "${trace_spec[@]}") || return 1
    if [[ -n $import_config ]]; then
      local manifest_sha
      manifest_sha=$(harness_hash_file "${import_config%/*}/trace_manifest.json") || return 1
      spec_key=$(printf '%s\n' "$spec_key" "$import_config" "$manifest_sha" | sha256sum | cut -d' ' -f1)
    fi
    cache_dir="$cache_root/$spec_key"
    trace_source_root="$cache_dir"
    trace_config="$cache_dir/trace_config.jsonc"
    if [[ -d $cache_dir && ! -L $cache_dir ]] && validate_trace_set cache "$trace_config" "$cache_dir"; then
      trace_generation_mode=reused
      echo "TRACE_CACHE_HIT key=$spec_key"
    else
      echo "TRACE_CACHE_MISS key=$spec_key"
      publish_trace_cache || return 1
      if [[ -n $import_config ]]; then
        trace_generation_mode=imported
        echo "TRACE_CACHE_IMPORTED source=$import_config manifest_sha256=$manifest_sha"
      else
        trace_generation_mode=generated
      fi
    fi
  fi
  trace_manifest="${trace_config%/*}/trace_manifest.json"
}

stage_trace_payload() {
  PYTHONPATH="$script_dir" python3 - "$1" "$2" "$3" "$vm_count" "$trace_workers" "$trace_contract_json" <<'PY'
import errno
import json
import os
import shutil
import sys
from pathlib import Path
from trace_contract import load_jsonc, scan_workers

root, config_path, payload = map(Path, sys.argv[1:4])
vm_count, workers = map(int, sys.argv[4:6])
contract = json.loads(sys.argv[6])
external = contract["skip_ycsb_gen"]
values = contract["values"]
config = load_jsonc(config_path)
if payload.resolve() != payload or root.resolve() != root or root == payload or payload in root.parents:
    raise SystemExit("unsafe trace payload or source root")
phases = {}
wanted = {}
for index, phase in enumerate(contract["selected_phases"]):
    directory = f"phase_{index:03d}"
    phases[phase] = {"trace_dir": directory}
    if external:
        rows = contract["phase_worker_plans"][phase]
    else:
        raw = Path(config["phases"][phase]["trace_dir"])
        if not raw.parts or raw.is_absolute() or ".." in raw.parts:
            raise SystemExit(f"unsafe phase path: {raw}")
        rows = [(0, 0, vm_count * workers, root / raw)]
    for node, first, count, source in rows:
        for worker in range(first, first + count):
            name = f"worker{worker}.txt"
            src = Path(source) / name
            dest = payload / directory / name
            if not src.is_file() or (not external and src.resolve() != src) or payload in src.resolve().parents:
                raise SystemExit(f"unsafe trace source: {src}")
            if dest.resolve() != dest or dest in wanted:
                raise SystemExit(f"unsafe trace destination: {dest}")
            wanted[dest] = src
config = {k: config[k] for k in ("nodes", "key_bytes", "partition_boundaries", "phase_barrier_base_port") if k in config}
config.update({k: values[k] for k in ("value_size_bytes", "request_distribution", "delete_proportion")})
config["phase"] = contract["selected_phases"][0]
config["phases"] = phases
config["nodes"] = [
    {key: node[key] for key in ("node_id", "trace_first", "trace_workers") if node.get(key) is not None}
    for node in config.get("nodes") or []
]
config.update(trace_workers_per_vm=workers, batch_ops=values["batch_ops"], value_seed=values["value_seed"])
config.setdefault("phase_barrier_base_port", 31000)
payload.mkdir(parents=True, exist_ok=True)
for path in sorted(payload.rglob("*"), reverse=True):
    if path.is_symlink():
        path.unlink()
    elif path.is_dir():
        if not any(path.iterdir()):
            path.rmdir()
    elif path not in wanted:
        path.unlink()
for dest, src in wanted.items():
    dest.parent.mkdir(parents=True, exist_ok=True)
    if dest.exists():
        if dest.samefile(src):
            continue
        dest.unlink()
    if external:
        shutil.copyfile(src, dest)
        continue
    try:
        os.link(src, dest)
    except OSError as exc:
        if exc.errno != errno.EXDEV:
            raise
        shutil.copyfile(src, dest)
expected = contract if external else json.loads(config_path.with_name("trace_manifest.json").read_text())
for phase, info in phases.items():
    count, info["ops"], hashes = scan_workers(sorted((payload / info["trace_dir"]).glob("worker*.txt")))
    if (hashes != expected["phase_worker_sha256"][phase] or
            count != expected["phase_physical_command_counts"][phase] or
            info["ops"] != expected["phase_op_kinds"][phase]):
        raise SystemExit(f"trace changed during staging: {phase}")
(payload / "trace_config.jsonc").write_text(json.dumps(config, indent=2) + "\n")
PY
}

write_session_env() {
  local dest=$1 session_dir=$2 remaining=$3
  local name clear_default=0
  if [[ $profile == production ]]; then clear_default=1; fi
  {
    printf 'CXLKV_N_VM_E2E_CLEAR_CACHES=%q\n' "${CXLKV_N_VM_E2E_CLEAR_CACHES-$clear_default}"
    printf 'PHASE=%q\n' "$(head -n 1 "$session_plan" | cut -f1)"
    printf 'TRACE_CONFIG=%q\n' "$deploy_trace_config"
    printf 'TIMEOUT_SEC=%q\n' "$remaining"
    printf 'PHASE_TIMEOUT_SEC=%q\n' "$round_timeout"
    printf 'RESET_POOL=1\n'
    printf 'SESSION_PLAN=%q\n' "$session_dir/plan.tsv"
    printf 'LOG_DIR=%q\n' "$session_dir/guest_logs"
    printf 'RUN_ID=%q\n' "$run_id"
    printf 'POOL_RESET_EVENTS=%q\n' "$out_dir/actual_events.jsonl"
    printf 'BUILD_PRESET=%q\n' "$build_preset"
    printf 'CXLKV_N_VM_E2E_BUILD_BIN_REL=%q\n' "$build_bin_rel"
    if ((fixed_latency_enabled)); then
      printf 'export CXL_FIXED_LATENCY_JSONC=%q\n' "$fixed_latency_remote_path"
    else
      printf 'unset CXL_FIXED_LATENCY_JSONC\n'
    fi
    printf 'CXLKV_PROJECT_ROOT=%q\n' "$root"
    printf 'CXLKV_VM_PROJECT_ROOT=%q\n' "$remote_root"
    printf 'CXLKV_EXPERIMENT_CONFIG_JSONC=%q\n' "$config"
    printf 'CXLKV_N_VM_E2E_SSH_CONTROL_PATH=%q\n' "$ssh_control_path"
    printf 'CXLKV_RUNTIME_DIR=%q\n' "${CXLKV_RUNTIME_DIR:-$root/.cxlkv}"
    for name in "${N_VM_E2E_TRACE_OPTIONAL_ENV[@]}" CXLKV_N_VM_E2E_CLEAR_CACHES_SCRIPT \
      CXLKV_N_VM_E2E_CLEAR_CPU_WORKERS CXLKV_N_VM_E2E_CLEAR_CPU_SWEEP_MB; do
      if [[ -n "${!name:-}" ]]; then
        printf '%s=%q\n' "$name" "${!name}"
      fi
    done
  } >"$dest"
}

session_pending=0
session_index=0
session_dir=""
session_plan=""
flush_trace_session() {
  ((session_pending)) || return 0
  local remaining session_start_ms session_status helper_status
  remaining=$((total_timeout - (SECONDS - run_start_seconds)))
  if ((remaining < 1)); then
    printf 'TRACE_SESSION_FAIL session=%03d reason=total-timeout\n' "$session_index" >>"$out_dir/logs/runner.log"
    session_pending=0
    return 124
  fi
  session_start_ms=$(harness_now_ms)
  printf 'TRACE_SESSION_START session=%03d reset=1 out_dir=%s\n' \
    "$session_index" "$session_dir" >>"$out_dir/logs/runner.log"
  write_session_env "$session_dir/session.env" "$session_dir" "$remaining"
  timeout --kill-after=20s "$remaining" \
    "$(project_path "$TRACE_RUNNER_SCRIPT")" --env-file "$session_dir/session.env" \
    >"$session_dir/runner.log" 2>&1
  session_status=$?
  python3 "$(project_path "$TRACE_SUMMARIZER_SCRIPT")" \
    --session-plan "$session_plan" --session-log-dir "$session_dir/guest_logs" \
    --trace-run-root "$trace_run_root" --session-index "$session_index" \
    --vm-count "$vm_count" --session-exit-code "$session_status" \
    --reset-pool 1 --events "$out_dir/actual_events.jsonl" \
    >>"$session_dir/runner.log" 2>&1
  helper_status=$?
  if ((helper_status != 0 && session_status == 0)); then
    session_status=1
  fi
  harness_mark_timing "$out_dir/run_meta.json" "session_$(printf '%03d' "$session_index")_ms" "$session_start_ms"
  printf 'TRACE_SESSION_END session=%03d status=%s\n' "$session_index" "$session_status" >>"$out_dir/logs/runner.log"
  session_pending=0
  return "$session_status"
}

start_trace_session() {
  if ((session_pending)); then
    flush_trace_session || return $?
  fi
  session_index=$((session_index + 1))
  session_dir="$out_dir/session_runs/$(printf '%03d' "$session_index")"
  session_plan="$session_dir/plan.tsv"
  mkdir -p "$session_dir/guest_logs"
  : >"$session_plan"
  session_pending=1
}

queue_trace_phase() {
  local phase=$1 round_number=$2 sample=$3 reset_pool=$4
  if [[ "$reset_pool" == 1 ]]; then
    start_trace_session || return $?
  elif ((!session_pending)); then
    printf 'TRACE_SESSION_FAIL phase=%s round=%s reason=missing-reset-boundary\n' \
      "$phase" "$round_number" >>"$out_dir/logs/runner.log"
    return 1
  fi
  printf '%s\t%s\t%s\n' "$phase" "$round_number" "$sample" >>"$session_plan"
  printf 'TRACE_PHASE_QUEUE session=%03d phase=%s round=%s sample=%s\n' \
    "$session_index" "$phase" "$round_number" "$sample" >>"$out_dir/logs/runner.log"
}

run_trace_sequence() {
  local sample round_number count phase reset started=0
  for sample in warmup measured; do
    if [[ $sample == warmup ]]; then count=$warmup_rounds; else count=$rounds; fi
    for ((round_number=1; round_number<=count; ++round_number)); do
      if [[ ${selected_phases[0]} == load && ${#selected_phases[@]} -gt 1 ]]; then
        if [[ $load_policy == per-workload ]]; then
          for phase in "${selected_phases[@]:1}"; do
            queue_trace_phase load "$round_number" "$sample" 1 || return $?
            queue_trace_phase "$phase" "$round_number" "$sample" 0 || return $?
          done
        else
          if [[ $sample == warmup || $load_policy == per-round || $started == 0 ]]; then
            queue_trace_phase load "$round_number" "$sample" 1 || return $?
          fi
          for phase in "${selected_phases[@]:1}"; do
            queue_trace_phase "$phase" "$round_number" "$sample" 0 || return $?
          done
        fi
      else
        reset=1
        if [[ $load_policy == once && $started == 1 ]]; then reset=0; fi
        for phase in "${selected_phases[@]}"; do
          queue_trace_phase "$phase" "$round_number" "$sample" "$reset" || return $?
          reset=0
        done
      fi
      started=1
    done
  done
  flush_trace_session
}

if [[ ${BASH_SOURCE[0]} != "$0" ]]; then return 0; fi

execute=0
preset_override=""
prepare_only=0
dry_run=0
profile=fixed-latency
config="${CXLKV_EXPERIMENT_CONFIG_JSONC:-}"
trace_config="$TRACE_DEFAULT_CONFIG"
skip_ycsb_gen=0
phases=""
record_count=""
operation_count=""
trace_workers=""
vms=""
workloads=""
load_policy=""
warmup_rounds=""
rounds=""
round_timeout=""
total_timeout=""
batch_ops=""
value_seed=""
requested_out=""
trace_options=()

usage() {
  cat <<'USAGE'
Usage: scripts/e2e/run_vm_trace.sh [options]
  --execute
  --preset dev|bench|bench-sim|bench-prof|asan
  --dry-run
  --prepare-only
  --profile production|fixed-latency
  --config PATH
  --trace-config PATH
  --skip-ycsb-gen
  --phases PHASE[,PHASE...]
  --record-count N
  --operation-count N
  --vms N
  --workers N
  --workloads a,b,c,d,e,f,a-uniform,delete
  --value-size-bytes N
  --request-distribution zipfian|uniform
  --delete-proportion P
  --load-policy per-workload|per-round|once
  --warmup-rounds N
  --rounds N
  --round-timeout SEC
  --total-timeout SEC
  --batch-ops N
  --value-seed N
  --out-dir DIR
  --tigon-mode original|prism
  --trace-source-cache DIR
  --help
VM count is at least 2 and not above the running VMs.
USAGE
}

while (($#)); do
  case "$1" in
    --preset) harness_need_value "$@"; [[ -n $2 ]] || exit 2; preset_override=$2; shift 2 ;;
    --tigon-mode) harness_need_value "$@"; export TIGON_MODE=$2; shift 2; continue ;;
    --trace-source-cache) harness_need_value "$@"; export TIGON_TRACE_SOURCE_CACHE=$2; shift 2; continue ;;
    --execute) execute=1; shift ;;
    --dry-run) dry_run=1; shift ;;
    --prepare-only) prepare_only=1; shift ;;
    --profile) harness_need_value "$@"; profile=$2; shift 2 ;;
    --config) harness_need_value "$@"; config=$2; shift 2 ;;
    --trace-config) harness_need_value "$@"; trace_config=$2; shift 2 ;;
    --records|--record-count) harness_need_value "$@"; record_count=$2; shift 2 ;;
    --operations|--operation-count) harness_need_value "$@"; operation_count=$2; shift 2 ;;
    --vms) harness_need_value "$@"; vms=$2; shift 2 ;;
    --workers) harness_need_value "$@"; trace_workers=$2; shift 2 ;;
    --skip-ycsb-gen) skip_ycsb_gen=1; shift ;;
    --phases) harness_need_value "$@"; [[ -n $2 ]] || exit 2; phases=$2; shift 2 ;;
    --workloads) harness_need_value "$@"; [[ -n $2 ]] || exit 2; workloads=$2; shift 2 ;;
    --load-policy) harness_need_value "$@"; load_policy=$2; shift 2 ;;
    --warmup-rounds) harness_need_value "$@"; warmup_rounds=$2; shift 2 ;;
    --rounds) harness_need_value "$@"; rounds=$2; shift 2 ;;
    --round-timeout) harness_need_value "$@"; round_timeout=$2; shift 2 ;;
    --total-timeout) harness_need_value "$@"; total_timeout=$2; shift 2 ;;
    --batch-ops) harness_need_value "$@"; batch_ops=$2; shift 2 ;;
    --value-size-bytes|--request-distribution|--delete-proportion) harness_need_value "$@"; trace_options+=("$1" "$2"); shift 2 ;;
    --value-seed) harness_need_value "$@"; value_seed=$2; shift 2 ;;
    --out-dir) harness_need_value "$@"; requested_out=$2; shift 2 ;;
    --help|-h) usage; exit 0 ;;
    *) echo "unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done
harness_validate_mode

if ((execute && dry_run)); then echo "conflicting run modes" >&2; exit 2; fi
harness_require_prepare_execute
harness_require_profile "$profile" || exit 2

harness_resolve_experiment_config "$config" || exit 2
trace_config="$(harness_resolve_cli_path "$root" "$trace_config")"
[[ -f "$trace_config" ]] || { echo "missing trace config: $trace_config" >&2; exit 2; }
[[ -z $vms ]] || harness_require_positive vms "$vms"
cli_workers=$trace_workers
read -r trace_workers max_workers total_workers key_bytes < <(
  PYTHONPATH="$script_dir" python3 - "$trace_config" "$config" "$vms" "$trace_workers" <<'PY'
import os, sys
from pathlib import Path
from trace_contract import ecg, load_jsonc, parse_positive
doc = load_jsonc(Path(sys.argv[1]))
cfg, _ = ecg.load_experiment_config(sys.argv[2])
count = int(sys.argv[3] or cfg["vm"]["count"])
default = doc.get("trace_workers_per_vm", len(cfg["guest_cpu"]["foreground"]))
workers = parse_positive("workers", sys.argv[4] or os.getenv("E2E_TRACE_WORKERS_PER_VM") or default, False)
key = parse_positive("key_bytes", os.getenv("CXL_KV_BENCH_KEY_BYTES") or doc.get("key_bytes", 32), False)
overrides = {n["node_id"]: parse_positive("trace_workers", n.get("trace_workers", workers), False)
             for n in doc.get("nodes") or []}
counts = [overrides.get(i, workers) for i in range(min(count, 16))]
print(workers, max(counts), sum(counts), key)
PY
)
if ((max_workers > 63)); then harness_not_supported "workers per host exceed 63"; fi
if ((total_workers > 512)); then harness_not_supported "total workers exceed 512"; fi
export CXL_KV_BENCH_KEY_BYTES=$key_bytes
harness_require_positive workers "$trace_workers"
harness_prepare_scope
harness_select_vm_config "$vms" "$trace_workers"
harness_load_vm_layout "$config" 0
trace_workers=$(harness_foreground_count "$config")
if [[ -n ${CXL_KV_BENCH_VALUE_BYTES:-} ]]; then export E2E_VALUE_SIZE_BYTES=$CXL_KV_BENCH_VALUE_BYTES; fi
contract_args=(resolve --experiment-config "$config" --trace-config "$trace_config" --profile "$profile" "${trace_options[@]}")
if ((skip_ycsb_gen)); then contract_args+=(--skip-ycsb-gen --vm-count "$vm_count"); fi
if [[ -n $phases ]]; then contract_args+=("--phases=$phases"); fi
for pair in \
  "record-count:$record_count" "operation-count:$operation_count" \
  "trace-workers-per-vm:$cli_workers" "workloads:$workloads" \
  "load-policy:$load_policy" "warmup-rounds:$warmup_rounds" \
  "rounds:$rounds" "round-timeout-sec:$round_timeout" \
  "total-timeout-sec:$total_timeout" "batch-ops:$batch_ops" \
  "value-seed:$value_seed"; do
  name=${pair%%:*}
  value=${pair#*:}
  [[ -n "$value" ]] && contract_args+=(--"$name" "$value")
done
trace_contract_json="$(python3 "$script_dir/trace_contract.py" "${contract_args[@]}")" || exit 2
read -r record_count operation_count workers load_policy warmup_rounds rounds round_timeout total_timeout batch_ops value_seed value_size_bytes request_distribution delete_proportion delete_distribution phase_list workloads \
  < <(python3 - "$trace_contract_json" <<'PY'
import json, sys
contract = json.loads(sys.argv[1])
values = contract["values"]
phases = contract["selected_phases"]
print(values["record_count"], values["operation_count"], values["trace_workers_per_vm"],
      values["load_policy"], values["warmup_rounds"], values["rounds"], values["round_timeout_sec"],
      values["total_timeout_sec"], values["batch_ops"], values["value_seed"],
      values["value_size_bytes"], values["request_distribution"], values["delete_proportion"], contract["delete_distribution"],
      ",".join(phases), ",".join(values["workloads"]))
PY
  )
[[ $workers == "$trace_workers" ]] || { echo "trace worker count differs from VM layout" >&2; exit 2; }
IFS=, read -r -a selected_phases <<<"$phase_list"
if ((!execute)); then harness_fixed_latency; fi
harness_load_profile "$profile"
harness_load_build_context
source_trace_config="$trace_config"
trace_runner="$build_bin_dir/$TRACE_PARTICIPANT_TARGET"
pool_tool="$build_bin_dir/cxl_pool_initer"
participants=("$trace_runner" "$pool_tool")

if ((execute == 0)); then
  harness_capacity_plan trace "$record_count" "$value_size_bytes" "" "$vm_count" "$workers"
  out_plan="$requested_out"
  [[ -n "$out_plan" ]] || out_plan="<new exp_data directory>"
  harness_plan_line "$PROJECT_ID-trace" trace "$profile" "$record_count" false "$out_plan"
  printf 'vm_count=%s trace_workers=%s operations=%s selected_phases=%s\n' "$vm_count" "$trace_workers" "$operation_count" "$phase_list"
  printf "value_size_bytes=%s request_distribution=%s delete_proportion=%s delete_distribution=%s\n" "$value_size_bytes" "$request_distribution" "$delete_proportion" "$delete_distribution"
  harness_print_build_plan
  printf "%s\n" "${latency_state[@]}"
  exit 0
fi

harness_open_output "${PROJECT_ID}_trace" trace
harness_lock_or_fail "${PROJECT_ID}_trace" "$PROJECT_ID" trace "$trace_workers" "$reuse_lock" trace "$value_size_bytes"
harness_fixed_latency
participant_manifest="$run_runtime/participants.manifest"
closure_manifest="$run_runtime/closure.manifest"
harness_run_build "$TRACE_PARTICIPANT_TARGET"
harness_validate_participants || harness_fail compile-contract compile-contract

trace_prepare_start_ms=$(harness_now_ms)
if ((skip_ycsb_gen)); then
  trace_generation_mode=skipped
  trace_manifest=""
  trace_source_root="${source_trace_config%/*}"
elif ! prepare_trace_set >"$out_dir/logs/trace_prepare.log" 2>&1; then
  harness_fail prepare trace-generation
fi
harness_mark_timing "$out_dir/run_meta.json" trace_generation_ms "$trace_prepare_start_ms"

ssh_control_path="$(harness_ssh_control_path "$run_runtime" "$PROJECT_ID" "$config_sha")"
mkdir -p -- "$(dirname -- "$ssh_control_path")"

emit_harness_failure() {
  local failed_stage=$1 first_node=$2 reason=$3
  local cleanup_start_ms cleanup_status=verified
  cleanup_start_ms=$(harness_now_ms)
  trap 'ssh_control_path=; harness_cleanup' EXIT
  if ! harness_close_ssh_masters "$vm_count" "$base_port" "$ssh_control_path"; then
    cleanup_status=failed
  fi
  harness_mark_timing "$out_dir/run_meta.json" cleanup_ms "$cleanup_start_ms"
  harness_mark_timing "$out_dir/run_meta.json" total_prepare_ms "$total_start_ms"
  harness_emit_result "$out_dir" HARNESS_INVALID "$failed_stage" \
    "$first_node" "$cleanup_status" "$reason"
  exit 125
}
trace_payload="$runtime/e2e/trace_payload"
if ! stage_trace_payload "$trace_source_root" "$trace_config" "$trace_payload" >"$out_dir/logs/trace-payload.log" 2>&1; then
  harness_update_meta "$out_dir/run_meta.json" "failed_stage=prepare" "reason=trace-payload"
  harness_emit_result "$out_dir" HARNESS_INVALID prepare "" failed trace-payload
  exit 125
fi
deploy_trace_config="$trace_payload/trace_config.jsonc"
export CXLKV_N_VM_E2E_RUN_TOKEN="$run_id"
export CXLKV_N_VM_E2E_SSH_CONTROL_PATH="$ssh_control_path"
export CXLKV_PROJECT_ROOT="$root"
export CXLKV_VM_PROJECT_ROOT="$remote_root"
harness_freeze_participants "$profile:$build_bin_dir:$remote_root:trace" \
  "$participant_manifest" "$closure_manifest" "$trace_runner" "$pool_tool"

trace_deploy_manifest="$run_runtime/deploy.manifest"
deploy_inputs=("$trace_runner" "$pool_tool" "$HARNESS_BASE_EXPERIMENT_CONFIG" "$config" "$trace_payload")
if ! harness_manifest "$trace_deploy_manifest" "${deploy_inputs[@]}" \
  >"$out_dir/logs/trace-deploy-manifest.log" 2>&1; then
  harness_update_meta "$out_dir/run_meta.json" "failed_stage=prepare" "reason=deploy-manifest"
  harness_emit_result "$out_dir" HARNESS_INVALID prepare "" failed deploy
  exit 125
fi
harness_latency_manifest "$trace_deploy_manifest" || emit_harness_failure deploy "" latency-manifest
deploy_trace_manifest() {
  local deploy_start_ms deploy_status=0 sync_binary
  sync_binary="$(harness_resolve_host_tool sync_files_2_vms CXLKV_SYNC_FILES_BINARY)" || return 125
  deploy_start_ms=$(harness_now_ms)
  harness_sync_manifest "$trace_deploy_manifest" "$out_dir/logs/deploy.log" 300 0 "$sync_binary" || deploy_status=$?
  harness_mark_timing "$out_dir/run_meta.json" deploy_ms "$deploy_start_ms"
  return "$deploy_status"
}
harness_mark_timing "$out_dir/run_meta.json" freeze_ms "$freeze_start_ms"

prepare_start_ms=$(harness_now_ms)
prepared_state=synced
deploy_reused=false
sync_changed_files=0
sync_changed_bytes=0
sync_changed_trace=0
sync_changed_other=0
trace_state="$runtime/e2e/trace_prepared_state.json"
trace_keys=("${latency_state[@]}" "project_id=$PROJECT_ID" "remote_root=$remote_root"
            "deploy_manifest_sha256=$(harness_hash_file "$trace_deploy_manifest")")
trace_probe_command="set -eu
$(harness_latency_probe)
printf 'node={node} boot_id=%s\\n' \"\$(cat /proc/sys/kernel/random/boot_id)\""
trace_probe() {
  harness_probe_guest "$vm_count" "$base_port" "$ssh_control_path" "$out_dir/logs/$1.probe" "$trace_probe_command"
}
state_match=0
if before=$(trace_probe before) && harness_state_matches "$trace_state" "${trace_keys[@]}" "guest_probe=$before"; then
  state_match=1
else
  echo "PREPARED_STATE_MISS"
fi
if ! deploy_trace_manifest; then
  harness_update_meta "$out_dir/run_meta.json" "failed_stage=deploy" "reason=deploy"
  emit_harness_failure deploy "" deploy
fi
after=$(trace_probe after) || emit_harness_failure probe "" guest-probe
harness_write_state "$trace_state" "${trace_keys[@]}" "guest_probe=$after"
trace_payload_rel="${trace_payload#"$root/"}/"
if ! sync_summary="$(python3 - "$out_dir/logs/deploy.log" "$root" "$trace_payload_rel" <<'PY'
import sys
from pathlib import Path

log_path, root, payload_prefix = sys.argv[1:]
root = Path(root)
rows = []
for line in Path(log_path).read_text().splitlines():
    if not line.startswith("SYNC_CHANGED "):
        continue
    payload = line.split("paths=", 1)[1]
    rows.append([part for part in payload.split(",") if part])
files = sorted({rel for row in rows for rel in row})
trace_n = sum(rel.startswith(payload_prefix) for rel in files)
nbytes = sum((root / rel).stat().st_size for rel in files)
same = len({tuple(sorted(row)) for row in rows}) <= 1
print(f"{len(files)} {trace_n} {len(files) - trace_n} {nbytes} {'same' if same else 'differ'}")
PY
)"; then
  harness_update_meta "$out_dir/run_meta.json" "failed_stage=deploy" "reason=deploy-sync-log"
  emit_harness_failure deploy "" deploy-sync-log
fi
read -r sync_changed_files sync_changed_trace sync_changed_other sync_changed_bytes sync_nodes_same <<<"$sync_summary"
if [[ "$sync_changed_files" == 0 && "$sync_nodes_same" == same ]]; then
  if ((state_match)) && [[ $before == "$after" ]]; then
    deploy_reused=true
    prepared_state=hit
    echo PREPARED_STATE_HIT
  fi
fi
echo "TRACE_DEPLOY_SYNC changed=$sync_changed_files trace=$sync_changed_trace other=$sync_changed_other bytes=$sync_changed_bytes nodes=$sync_nodes_same"
harness_mark_timing "$out_dir/run_meta.json" prepare_ms "$prepare_start_ms"

harness_write_common_meta "$out_dir/run_meta.json" "$PROJECT_ID" trace "$profile" "$record_count" \
  "$config" "$source_fingerprint" "$latency_sha" "$prepared_state" "$remote_root"
PYTHONPATH="$script_dir" python3 - "$out_dir/run_meta.json" "$vm_count" "$record_count" "$operation_count" "$trace_workers" \
  "$deploy_trace_config" "$load_policy" "$warmup_rounds" "$rounds" "$round_timeout" "$total_timeout" "$trace_config" \
  "$source_trace_config" "$trace_contract_json" "$trace_manifest" "$batch_ops" "$value_seed" <<'PY'
import hashlib
import json, sys
from pathlib import Path
path = Path(sys.argv[1])
d = json.loads(path.read_text())
contract = json.loads(sys.argv[14])
trace_manifest = contract if contract["skip_ycsb_gen"] else json.loads(Path(sys.argv[15]).read_text())
deployed = json.loads(Path(sys.argv[6]).read_text())
import os
from tigon_contract import partition_sha
d["partition_boundaries_sha256"] = partition_sha(int(sys.argv[2]), int(os.environ["CXL_KV_BENCH_KEY_BYTES"]),
                                                  boundaries=deployed.get("partition_boundaries"))
d["trace_source_cache"] = trace_manifest.get("trace_source_cache")
d.update({k: contract["values"][k] for k in ("value_size_bytes", "request_distribution", "delete_proportion")})
d.update({"phase_op_kinds": {p: v["ops"] for p, v in deployed["phases"].items()},
          "phase_worker_sha256": trace_manifest["phase_worker_sha256"],
          "trace_manifest_sha256": hashlib.sha256(Path(sys.argv[15]).read_bytes()).hexdigest() if sys.argv[15] else None,
          "delete_distribution": contract["delete_distribution"],
          "vm_count": int(sys.argv[2]), "record_count": int(sys.argv[3]),
          "operation_count": int(sys.argv[4]), "logical_operation_count": int(sys.argv[4]),
          "physical_operation_count": trace_manifest.get("physical_operation_count"),
          "physical_trace_command_count": trace_manifest.get("physical_trace_command_count"),
          "load_physical_command_count": trace_manifest.get("load_physical_command_count"),
          "trace_workers_per_vm": int(sys.argv[5]),
          "skip_ycsb_gen": contract["skip_ycsb_gen"],
          "selected_phases": contract["selected_phases"],
          "has_load_first": contract["has_load_first"],
          "workloads": contract["values"]["workloads"], "load_policy": sys.argv[7],
          "warmup_rounds": int(sys.argv[8]), "rounds": int(sys.argv[9]),
          "round_timeout_sec": int(sys.argv[10]), "total_timeout_sec": int(sys.argv[11]),
          "trace_config": sys.argv[6],
          "source_trace_config": sys.argv[13],
          "generated_trace_config": None if contract["skip_ycsb_gen"] else sys.argv[12],
          "generated_trace_config_sha256": None if contract["skip_ycsb_gen"] else hashlib.sha256(Path(sys.argv[12]).read_bytes()).hexdigest(),
          "trace_contract": contract,
          "trace_contract_sha256": hashlib.sha256(sys.argv[14].encode()).hexdigest(),
          "trace_contract_sources": contract.get("sources", {}),
          "batch_ops": int(sys.argv[16]), "value_seed": int(sys.argv[17]),
          "phase_physical_command_counts": trace_manifest.get("phase_physical_command_counts", {}),
          "trace_manifest": sys.argv[15] or None})
d["trace_config_sha256"] = hashlib.sha256(Path(sys.argv[6]).read_bytes()).hexdigest()
path.write_text(json.dumps(d, indent=2, sort_keys=True) + "\n")
PY
harness_record_build_meta "$out_dir/run_meta.json"
harness_record_manifest_shas \
  "key_size_bytes_json=$CXL_KV_BENCH_KEY_BYTES" \
  "latency_hist_json=${CXL_KV_BENCH_LATENCY_HIST:-${CXLKV_E2E_TRACE_LATENCY_HIST:-0}}" \
  "trace_generation_mode=$trace_generation_mode" \
  "vm_init_owner=external" \
  "vm_init_reused=false" \
  "deploy_reused=$deploy_reused" \
  "sync_changed_files=$sync_changed_files" \
  "sync_changed_trace=$sync_changed_trace" \
  "sync_changed_other=$sync_changed_other" \
  "sync_changed_bytes=$sync_changed_bytes" \
  "deploy_trace_config=$deploy_trace_config"
: >"$out_dir/actual_events.jsonl"
if ((prepare_only)); then
  cleanup_start_ms=$(harness_now_ms)
  trap 'ssh_control_path=; harness_cleanup' EXIT
  harness_close_ssh_masters "$vm_count" "$base_port" "$ssh_control_path"
  harness_mark_timing "$out_dir/run_meta.json" cleanup_ms "$cleanup_start_ms"
  harness_mark_timing "$out_dir/run_meta.json" total_prepare_ms "$total_start_ms"
  harness_emit_result "$out_dir" PREPARED prepare-only "" verified
  exit 0
fi

set +e
runner_status=0
run_start_seconds=$SECONDS
trace_run_root="$out_dir/trace_runs"
mkdir -p "$trace_run_root"
run_trace_sequence >"$out_dir/logs/sequence.log" 2>&1
runner_status=$?
set -e
harness_record_runner_exit "$out_dir/run_meta.json" "$runner_status"
set +e
harness_record_pool_reset_meta "$out_dir/run_meta.json" "$out_dir/actual_events.jsonl"
pool_reset_status=$?
set -e
if ((pool_reset_status != 0)); then
  harness_update_meta "$out_dir/run_meta.json" "failed_stage=pool-reset" "reason=pool-reset"
  emit_harness_failure pool-reset "" pool-reset
fi
status="$(harness_classify_status "$runner_status")"
if [[ $status == CHECK_CLEAN ]]; then
  status=$(python3 "$(project_path "$TRACE_SUMMARIZER_SCRIPT")" --events "$out_dir/actual_events.jsonl" \
    --out-dir "$out_dir" 2>"$out_dir/logs/summarizer.log") || status=HARNESS_INVALID
fi
failed_stage=""
result_reason=""
if [[ "$status" == HARNESS_INVALID ]]; then
  failed_stage=run
  result_reason=runner
fi
cleanup_start_ms=$(harness_now_ms)
trap 'ssh_control_path=; harness_cleanup' EXIT
harness_close_ssh_masters "$vm_count" "$base_port" "$ssh_control_path"
harness_mark_timing "$out_dir/run_meta.json" cleanup_ms "$cleanup_start_ms"
harness_mark_timing "$out_dir/run_meta.json" total_prepare_ms "$total_start_ms"
harness_emit_result "$out_dir" "$status" "$failed_stage" "" verified "$result_reason"
if [[ -d "$out_dir/trace_runs" ]]; then
  python3 - "$out_dir/actual_events.jsonl" <<'PY'
import json, sys
from pathlib import Path
rows = []
for line in Path(sys.argv[1]).read_text().splitlines():
    event = json.loads(line)
    if event.get("kind") != "trace_phase":
        continue
    summary_path = Path(event["out_dir"]) / "e2e_trace_summary.json"
    if event["status"] == "NOT_SUPPORT":
        if event["phase_index"] == 0:
            print(f'NOT_SUPPORT session={event["session_index"]} workload={event["session_workload"]}')
        continue
    round_rows = []
    if summary_path.is_file():
        data = json.loads(summary_path.read_text())
        round_rows = [
            row for row in data["round_summary"]
            if row["round"] == event["round"]
        ]
    row = round_rows[0] if round_rows else {}
    ops = row.get("ops_sum", 0)
    wall = row.get("duration_us_max", event.get("elapsed_ms", 0) * 1000) / 1_000_000
    rate = ops / wall if wall > 0 else 0
    rows.append((
        event["sample"], event["session_index"], event["phase_index"],
        event["phase"], event["round"], ops, wall, rate,
        row.get("passed_nodes", 0), row.get("node_logs", 0), event["exit_code"],
    ))
if rows:
    print("sample session phase_index phase round ops wall_s ops_per_sec passed_nodes node_logs exit_code")
    for row in rows:
        sample, session, phase_index, phase, rnd, ops, wall, rate, passed, logs, code = row
        print(f"{sample} {session} {phase_index} {phase} {rnd} {ops} {wall:.3f} {rate:.1f} {passed} {logs} {code}")
PY
fi
if [[ $status == CHECK_CLEAN || $status == NOT_SUPPORT ]]; then exit 0; fi
exit 125
