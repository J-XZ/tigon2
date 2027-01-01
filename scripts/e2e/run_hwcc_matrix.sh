#!/usr/bin/env bash
set -euo pipefail

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
source "$script_dir/harness_common.sh"

usage() {
  cat <<'USAGE'
Usage: run_hwcc_matrix.sh [--config PATH] [--profile fixed-latency|production]
  [--preset dev|bench|bench-sim|bench-prof|asan] [--hwcc-sizes 32,64,128,256,512,1024]
  [--tigon-mode original|prism] [--execute|--dry-run] [--layout-check-bin PATH] [--wb-probe-cmd CMD]
USAGE
}

probe_wb() {
  local stage=$1 node observed rc=0
  local command='set -e
cd /sys/module/ivshmem_driver
printf "version=%s last_mmap_is_wb=%s wb_degraded_count=%s\n" "$(cat version)" "$(cat parameters/last_mmap_is_wb)" "$(cat parameters/wb_degraded_count)"'
  n_vm_e2e_fill_ssh_opts "" "" 10 5 3 ERROR
  for ((node=0; node<vm_count; ++node)); do
    if [[ -x $wb_cmd && -f $wb_cmd ]]; then
      observed=$(WB_STAGE=$stage VM_INDEX=$node HWCC_MB=$tier "$wb_cmd" "$node" "$stage" "$tier") || { rc=1; continue; }
    elif [[ -n $wb_cmd ]]; then
      observed=$(WB_STAGE=$stage VM_INDEX=$node HWCC_MB=$tier bash -c "$wb_cmd" -- "$node" "$stage" "$tier") || { rc=1; continue; }
    else
      observed=$(ssh "${SSH_OPTS[@]}" -p "$((base_port+node))" root@localhost "$command") || { rc=1; continue; }
    fi
    if ! python3 - "$observed" <<'PY'
import sys
fields = sys.argv[1].split()
for key, value in (("version","0.2-wb"), ("last_mmap_is_wb","1"), ("wb_degraded_count","0")):
    if [s for s in fields if s.startswith(key+"=")] != [key+"="+value]:
        raise SystemExit(1)
PY
    then
      echo "WB failed tier=$tier stage=$stage node=$node observed=$observed" >&2
      rc=1
    fi
  done
  return "$rc"
}

matrix_minimum() {
  local kind n value maximum=0
  for kind in "${kinds[@]}" trace; do
    n=${counts[$kind]}
    value=$(harness_min_swcc_mb "$kind" "$n") || return 2
    if ((value > maximum)); then maximum=$value; fi
  done
  echo "$maximum"
}

matrix_run() {
  local log="$HARNESS_DERIVED_DIR/workload.log"
  bash "$@" 2>&1 | tee "$log" || return 1
  if grep -Eq '^(status=)?NOT_SUPPORT( |$)|^not support:' "$log"; then
    status=NOT_SUPPORT
  fi
}

matrix_workloads() {
  local kind
  local -a common=(--execute --tigon-mode "$TIGON_MODE" --config "$config" --profile "$profile" --preset "$build_preset")
  local -a trace_args=() args=()
  if [[ $profile == fixed-latency ]]; then
    export CXLKV_N_VM_E2E_CLEAR_CACHES=0
    trace_args=(--records 200000 --operations 50000 --workloads a,b,c,d,e --load-policy once --rounds 1)
  else
    export CXLKV_N_VM_E2E_CLEAR_CACHES=1
    trace_args=(--load-policy per-workload --records "${counts[trace]}" --operations "$operations" --workloads "$workloads")
  fi
  for kind in "${kinds[@]}"; do
    args=()
    if [[ $profile == fixed-latency ]]; then args=(--record-count "${counts[$kind]}"); fi
    matrix_run "$script_dir/run_vm_e2e.sh" "${common[@]}" --suite kv_bench --workload "$kind" "${args[@]}" || return 1
  done
  matrix_run "$script_dir/run_vm_trace.sh" "${common[@]}" "${trace_args[@]}"
}

run_tier() {
  local minimum layout workload_rc=0
  local -a options=(--matrix-tier)
  if ((!execute)); then options+=(--dry-run); fi
  config=$(harness_derive_config "$original" "" "" "$tier") || return 1
  extra=$(PYTHONPATH="$_harness_script_dir" python3 -c 'import sys
from trace_contract import ecg
print(ecg.load_experiment_config(sys.argv[1], allow_excess=True)[0]["shared_memory"]["extra_swcc_size_mb"])' "$config") || return 1
  export CXLKV_EXPERIMENT_CONFIG_JSONC=$config
  minimum=$(matrix_minimum) || return 1
  harness_preflight pre-run "$minimum" "${options[@]}" || return 1
  swcc=$CXL_EFFECTIVE_SWCC_SIZE_MB
  if [[ $CXL_SWCC_TRIM_STATUS == NOT_SUPPORT ]]; then
    status=NOT_SUPPORT
    return 0
  fi
  python3 "$PROJECT_ROOT/scripts/validate_project_configs.py" --config "$config" >&2 || return 1
  layout=$("$layout_check" --hwcc-mb "$tier" --swcc-mb "$swcc" --extra-swcc-mb "$extra") || return 1
  metadata=$(python3 - "$layout" <<'PY'
import json, sys
layout = json.loads(sys.argv[1])
for key in ("metadata_bytes", "hwcc_slabs", "swcc_slabs"):
    if type(layout[key]) is not int or layout[key] <= 0:
        raise SystemExit(f"invalid layout {key}")
if layout["metadata_bytes"] > 4 * 1024**2:
    raise SystemExit("metadata exceeds 4 MiB")
print(layout["metadata_bytes"])
PY
  ) || return 1
  if ((execute)); then
    wb_before=FAIL
    probe_wb before || return 1
    wb_before=PASS
    matrix_workloads >&2 || workload_rc=$?
    wb_after=FAIL
    probe_wb after || return 1
    wb_after=PASS
    ((workload_rc == 0)) || return 1
  fi
  if [[ $status != NOT_SUPPORT ]]; then status=PASS; fi
}

execute=0 dry_run=0 profile=fixed-latency preset_override= layout_check= wb_cmd=
config=${CXLKV_EXPERIMENT_CONFIG_JSONC:-}
sizes=32,64,128,256,512,1024
while (($#)); do
  case $1 in
    --tigon-mode) harness_need_value "$@"; export TIGON_MODE=$2; shift 2; continue ;;
    --execute) execute=1; shift; continue ;;
    --dry-run) dry_run=1; shift; continue ;;
    --help|-h) usage; exit 0 ;;
  esac
  harness_need_value "$@"
  [[ -n $2 ]] || exit 2
  case $1 in
    --config) config=$2 ;;
    --profile) profile=$2 ;;
    --preset) preset_override=$2 ;;
    --hwcc-sizes) sizes=$2 ;;
    --layout-check-bin) layout_check=$2 ;;
    --wb-probe-cmd) wb_cmd=$2 ;;
    *) usage >&2; exit 2 ;;
  esac
  shift 2
done
harness_validate_mode
if ((execute && dry_run)) || [[ ! $sizes =~ ^(32|64|128|256|512|1024)(,(32|64|128|256|512|1024))*$ ]]; then
  usage >&2; exit 2
fi
IFS=, read -r -a tiers <<<"$sizes"
declare -A seen=() counts=()
for tier in "${tiers[@]}"; do
  [[ ! -v seen[$tier] ]] || { echo "duplicate tier $tier" >&2; exit 2; }
  seen[$tier]=1
done
harness_load_profile "$profile"
harness_resolve_experiment_config "$config"
original=$config
harness_load_vm_layout "$config" 0
foreground_workers=$(harness_foreground_count "$config")
harness_check_workers "$vm_count" "$foreground_workers"
harness_prepare_scope
if ((execute)); then
  harness_acquire_lock "$PROJECT_ID" "$config" "$vm_count" "$base_port" "$runtime" matrix "$storage" "$backing" "$reuse_lock"
  shared_vm_resources_validate "$storage" "$backing" "$base_port" "$vm_count" 1 "$config"
fi
harness_fixed_latency
if [[ -z $layout_check ]]; then
  layout_check=$build_bin_dir/$CXL_LAYOUT_CHECK_TARGET
  if ((execute)); then
    harness_ensure_preset_configured "$build_preset"
    (cd "$PROJECT_ROOT" && cmake --build --preset "$build_preset" --target "$CXL_LAYOUT_CHECK_TARGET")
  fi
fi
[[ -x $layout_check ]] || { echo "missing layout checker: $layout_check" >&2; exit 2; }
bar=$(harness_config_get "$original" shared_memory.size_mb)
kinds=(small large)
counts=([small]=200000 [large]=20000 [trace]=200000)
if [[ $profile == production ]]; then
  kinds=(small uniform large hotread)
  for kind in small uniform large; do counts[$kind]=$(harness_config_get "$original" "tests.e2e_kv_bench.production.$kind"); done
  counts[hotread]=64
  counts[trace]=$(harness_config_get "$original" tests.ycsb.record_count)
  operations=$(harness_config_get "$original" tests.ycsb.operation_count)
  workloads=$(harness_config_get "$original" tests.ycsb.workloads)
fi
declare -A totals=([PASS]=0 [NOT_SUPPORT]=0 [FAIL]=0)
if ((!execute)); then echo 'DRY_RUN layout and capacity checks only'; fi
echo "tigon_mode=$TIGON_MODE"
echo 'tier_hwcc_mb | status | swcc_mb | extra_swcc_mb | bar2_mb | metadata_bytes | wb_before | wb_after'
for tier in "${tiers[@]}"; do
  status=FAIL extra=- swcc=- metadata=- wb_before=- wb_after=-
  run_tier || status=FAIL
  printf '%s | %s | %s | %s | %s | %s | %s | %s\n' "$tier" "$status" "$swcc" "$extra" "$bar" "${metadata:--}" "$wb_before" "$wb_after"
  totals[$status]=$((totals[$status]+1))
done
printf 'PASS=%d NOT_SUPPORT=%d FAIL=%d\n' "${totals[PASS]}" "${totals[NOT_SUPPORT]}" "${totals[FAIL]}"
((totals[FAIL] == 0 && totals[PASS] + totals[NOT_SUPPORT] > 0))
