#!/usr/bin/env bash
set -euo pipefail

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
source "$script_dir/harness_common.sh"
only=microbench,ycsb,small-hwcc,cacheline
out=""
config=${CXLKV_EXPERIMENT_CONFIG_JSONC:-}
micro=3
ycsb=1
dry=0
while (($#)); do
  case $1 in
    --only) harness_need_value "$@"; only=$2; shift 2 ;;
    --config) harness_need_value "$@"; config=$2; shift 2 ;;
    --out-dir) harness_need_value "$@"; out=$2; shift 2 ;;
    --microbench-rounds) harness_need_value "$@"; micro=$2; shift 2 ;;
    --ycsb-rounds) harness_need_value "$@"; ycsb=$2; shift 2 ;;
    --tigon-mode) harness_need_value "$@"; export TIGON_MODE=$2; shift 2; continue ;;
    --trace-source-cache) harness_need_value "$@"; export TIGON_TRACE_SOURCE_CACHE=$2; shift 2; continue ;;
    --dry-run) dry=1; shift ;;
    -h|--help)
      echo "Usage: $0 [--only microbench,ycsb,small-hwcc,cacheline] [--config PATH] [--out-dir DIR] [--microbench-rounds N] [--ycsb-rounds N] [--tigon-mode original|prism] [--trace-source-cache DIR] [--dry-run]"
      exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done
harness_validate_mode
harness_require_positive microbench-rounds "$micro"
harness_require_positive ycsb-rounds "$ycsb"
[[ $only =~ ^(microbench|ycsb|small-hwcc|cacheline)(,(microbench|ycsb|small-hwcc|cacheline))*$ ]] || { echo "invalid --only" >&2; exit 2; }
harness_resolve_experiment_config "$config"
export CXLKV_EXPERIMENT_CONFIG_JSONC=$config CXLKV_N_VM_E2E_CLEAR_CACHES=1
unset TIGON_OWNER_LOCAL_READ CXL_FIXED_LATENCY_JSONC CXL_FIXED_LATENCY_REMOTE_PATH
unset CXLKV_E2E_KV_BENCH_KEY_BYTES CXLKV_E2E_KV_BENCH_VALUE_BYTES CXLKV_PERF_INSTR
unset CXL_KV_BENCH_KEY_BYTES CXL_KV_BENCH_VALUE_BYTES E2E_WORKLOADS
unset E2E_REQUEST_DISTRIBUTION E2E_VALUE_SIZE_BYTES E2E_DELETE_PROPORTION E2E_TRACE_WORKERS_PER_VM
unset E2E_BATCH_OPS E2E_VALUE_SEED E2E_RECORD_COUNT E2E_OPERATION_COUNT
unset E2E_LOAD_POLICY E2E_WARMUP_ROUNDS E2E_ROUNDS E2E_ROUND_TIMEOUT_SEC E2E_TOTAL_TIMEOUT_SEC
node=$(basename "$(dirname "$config")")
args=()
if [[ -z $out ]]; then
  out="$PROJECT_ROOT/exp_data/baseline_${node}_$(date -u +%Y%m%dT%H%M%SZ)"
  if ((dry)); then args+=(--preview); fi
fi
original=$config
harness_load_vm_layout "$original" 0
foreground_workers=$(harness_foreground_count "$original")
harness_check_workers "$vm_count" "$foreground_workers"
harness_prepare_scope
preflight_args=(--matrix-tier)
if ((dry)); then
  preflight_args+=(--dry-run)
else
  harness_acquire_lock "$PROJECT_ID" "$original" "$vm_count" "$base_port" "$runtime" baseline "$storage" "$backing" "$reuse_lock"
  shared_vm_resources_validate "$storage" "$backing" "$base_port" "$vm_count" 1 "$original"
fi
frozen=
minimum=0
for tier in 1024 64; do
  config=$(harness_derive_config "$original" "" "" "$tier")
  if [[ $tier == 1024 ]]; then
    for kind in small uniform large hotread trace; do
      case $kind in
        trace) count=$(harness_config_get "$original" tests.ycsb.record_count) ;;
        hotread) count=64 ;;
        *) count=$(harness_config_get "$original" "tests.e2e_kv_bench.production.$kind") ;;
      esac
      need=$(harness_min_swcc_mb "$kind" "$count")
      if ((need > minimum)); then minimum=$need; fi
    done
  fi
  harness_preflight pre-run "$minimum" "${preflight_args[@]}"
  if [[ $CXL_SWCC_TRIM_STATUS == NOT_SUPPORT ]]; then echo "status=NOT_SUPPORT"; exit 0; fi
  if [[ -z ${frozen:-} ]] || ((CXL_EFFECTIVE_SWCC_SIZE_MB < frozen)); then frozen=$CXL_EFFECTIVE_SWCC_SIZE_MB; fi
done
config=$(harness_derive_config "$original" "" "" 1024 "$frozen")
small=$(harness_derive_config "$original" "" "" 64 "$frozen")
export TIGON_FROZEN_SWCC_MB=$frozen
unset CXL_VM_INFRA_PREFLIGHT_DONE CXL_SWCC_TRIM_STATUS CXL_SWCC_TRIM_REASON CXL_ORIGINAL_SWCC_SIZE_MB CXL_EFFECTIVE_SWCC_SIZE_MB
if ((dry)); then
  args+=(--dry-run)
elif [[ ! -e "$out/baseline_state.json" ]]; then
  for preset in bench bench-sim; do
    targets=(e2e_trace_runner cxl_pool_initer)
    if [[ $preset == bench ]]; then targets+=(vm0_e2e_kv_bench vm1_e2e_kv_bench); fi
    harness_ensure_preset_configured "$preset"
    (cd "$PROJECT_ROOT" && cmake --build --preset "$preset" --target "${targets[@]}")
  done
fi
python3 "$script_dir/baseline_summary.py" --out-dir "$out" --only "$only" --config "$config" \
  --node-config "$original" --small-config "$small" --microbench-rounds "$micro" --ycsb-rounds "$ycsb" "${args[@]}"
