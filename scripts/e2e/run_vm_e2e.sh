#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$script_dir/harness_common.sh"
root=$PROJECT_ROOT

run_e2e_rounds() (
  local deadline=$((SECONDS + total_timeout)) remaining limit round node prefix rc binary
  local unsupported=0 log_dir=$CXLKV_N_VM_E2E_LOG_DIR
  export CXLKV_N_VM_E2E_BUILD_BIN_REL="$build_bin_rel" CXLKV_N_VM_E2E_SKIP_SSH_PROBE=1
  export CXLKV_N_VM_E2E_HOST_SSH_LAUNCHER_DIR="$run_runtime/host_ssh_launchers"
  n_vm_e2e_prepare_ssh
  finish_rounds() {
    local status=$?
    trap - EXIT INT TERM HUP
    n_vm_e2e_kill_recorded_host_ssh_launchers
    n_vm_e2e_stop_guests_and_check_ports "$vm_count" "$base_port" || status=1
    rmdir "$CXLKV_N_VM_E2E_HOST_SSH_LAUNCHER_DIR" 2>/dev/null || true
    exit "$status"
  }
  trap finish_rounds EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM HUP
  for ((round=1; round<=rounds; ++round)); do
    remaining=$((deadline - SECONDS))
    ((remaining > 0)) || { echo "TOTAL_TIMEOUT before_run=$round"; exit 124; }
    limit=$round_timeout
    if ((remaining < limit)); then limit=$remaining; fi
    printf -v prefix '%s/run_%03d' "$log_dir" "$round"
    export CXLKV_N_VM_E2E_RUN_TOKEN="${run_id}_round_$round"
    echo "ROUND_START run=$round/$rounds timeout_sec=$limit"
    rc=0
    timeout --kill-after=10s "$limit" bash -c '
      source "$1"
      build_preset=$2 suite=$3
      n_vm_e2e_prepare_round "$suite" "$4" "$5" "$6" || exit $?
      n_vm_e2e_run_suite --preset "$build_preset" --suite "$suite"
    ' _ "$script_dir/n_vm_ssh_e2e_common.sh" "$build_preset" "$suite" "$round" "$vm_count" "$base_port" \
      >"${prefix}_launcher.log" 2>&1 || rc=$?
    if ((rc == 124 || rc == 137)); then
      if ((SECONDS >= deadline)); then echo "TOTAL_TIMEOUT run=$round"; else echo "ROUND_TIMEOUT run=$round"; fi
      if ((timeout_gdb)); then
        for ((node=0; node<vm_count; ++node)); do
          binary=$follower
          if ((node == 0)); then binary=$leader; fi
          n_vm_e2e_dump_guest "$((base_port + node))" "$binary" >"${prefix}_node$node.gdb.txt" 2>&1 || true
        done
      fi
    fi
    if ((rc)); then
      tail -n 80 "${prefix}_launcher.log"
      prefix+="_exit_$rc"
    else
      prefix+="_ok"
    fi
    for ((node=0; node<vm_count; ++node)); do
      cp "$log_dir/e2e_${suite}_node$node.log" "${prefix}_node$node.log" || exit 1
    done
    echo "ROUND_END run=$round exit=$rc"
    ((rc == 0)) || exit "$rc"
    if grep -qx NOT_SUPPORT "${prefix%_ok}_launcher.log"; then
      unsupported=$((unsupported + 1))
    else
      n_vm_e2e_round_timings "$round" "${prefix}"_node*.log
    fi
  done
  if ((unsupported)); then
    ((unsupported == rounds)) || exit 1
    echo NOT_SUPPORT
  else
    echo "ALL_${rounds}_PASSED"
  fi
)

if [[ ${BASH_SOURCE[0]} != "$0" ]]; then return 0; fi

execute=0
preset_override=""
dry_run=0
profile=fixed-latency
suite=kv_bench
config="${CXLKV_EXPERIMENT_CONFIG_JSONC:-}"
rounds=1
record_count=""
record_count_set=0
round_timeout=1800
round_timeout_set=0
timeout_gdb=${CXLKV_N_VM_E2E_TIMEOUT_GDB:-1}
total_timeout=7200
total_timeout_set=0
deploy_timeout="${CXLKV_E2E_DEPLOY_TIMEOUT_SEC:-300}"
requested_out=""
out_dir_set=0
prepare_only=0
workload=small
workload_set=0
foreground_workers=""
vms=""

usage() {
  cat <<'USAGE'
Usage: scripts/e2e/run_vm_e2e.sh [options]
  --execute
  --preset dev|bench|bench-sim|bench-prof|asan
  --dry-run
  --profile production|fixed-latency
  --suite kv_bench|latency_canary
  --workload small|uniform|large|hotread
  --config PATH
  --rounds N
  --record-count N
  --vms N
  --workers N
  --round-timeout SEC
  --timeout-gdb 0|1
  --total-timeout SEC
  --out-dir DIR
  --prepare-only
  --tigon-mode original|prism
  --owner-local-read
  --help
VM count is at least 2 and not above the running VMs.
USAGE
}

while (($#)); do
  case "$1" in
    --preset) harness_need_value "$@"; [[ -n $2 ]] || exit 2; preset_override=$2; shift 2 ;;
    --tigon-mode) harness_need_value "$@"; export TIGON_MODE=$2; shift 2; continue ;;
    --owner-local-read) export TIGON_OWNER_LOCAL_READ=1; shift ;;
    --execute) execute=1; shift ;;
    --dry-run) dry_run=1; shift ;;
    --profile) harness_need_value "$@"; profile=$2; shift 2 ;;
    --suite) harness_need_value "$@"; suite=$2; shift 2 ;;
    --workload) harness_need_value "$@"; workload=$2; workload_set=1; shift 2 ;;
    --config) harness_need_value "$@"; config=$2; shift 2 ;;
    --rounds) harness_need_value "$@"; rounds=$2; shift 2 ;;
    --record-count) harness_need_value "$@"; record_count=$2; record_count_set=1; shift 2 ;;
    --vms) harness_need_value "$@"; vms=$2; shift 2 ;;
    --workers) harness_need_value "$@"; foreground_workers=$2; shift 2 ;;
    --round-timeout) harness_need_value "$@"; round_timeout=$2; round_timeout_set=1; shift 2 ;;
    --timeout-gdb) harness_need_value "$@"; timeout_gdb=$2; shift 2 ;;
    --total-timeout) harness_need_value "$@"; total_timeout=$2; total_timeout_set=1; shift 2 ;;
    --out-dir) harness_need_value "$@"; requested_out=$2; out_dir_set=1; shift 2 ;;
    --prepare-only) prepare_only=1; shift ;;
    --help|-h) usage; exit 0 ;;
    *) echo "unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done
harness_validate_mode

if ((dry_run && execute)); then
  echo "--dry-run cannot be combined with --execute" >&2
  exit 2
fi

harness_require_prepare_execute

harness_require_profile "$profile" || exit 2
[[ "$suite" =~ ^(kv_bench|latency_canary)$ ]] || {
  echo "--suite must be kv_bench|latency_canary" >&2
  exit 2
}
if [[ $suite != kv_bench && $profile != fixed-latency ]]; then
  echo "--suite $suite requires --profile fixed-latency" >&2
  exit 2
fi
if ((workload_set)) && [[ $suite != kv_bench ]]; then
  echo "--workload is only supported for --suite kv_bench" >&2
  exit 2
fi
case "$workload" in
  small|uniform|large|hotread) ;;
  *) echo "--workload must be small, uniform, large, or hotread" >&2; exit 2 ;;
esac
harness_resolve_experiment_config "$config" || exit 2
if ((record_count_set)) && [[ "$suite" != kv_bench || "$workload" == hotread ]]; then
  echo "--record-count is only supported for --suite kv_bench with small, uniform, or large" >&2
  exit 2
fi
case "$suite" in
  kv_bench)
    if [[ "$workload" == hotread ]]; then
      record_count=64
    elif ((record_count_set == 0)); then
      key="tests.e2e_kv_bench.${profile//-/_}.$workload"
      record_count="$(harness_config_get "$config" "$key")"
    fi
    ;;
  latency_canary) record_count="$(harness_config_get "$config" tests.e2e_latency_canary)" ;;
esac
[[ $timeout_gdb =~ ^[01]$ ]] || { echo "--timeout-gdb must be 0 or 1" >&2; exit 2; }
harness_require_positive rounds "$rounds"
harness_require_positive record-count "$record_count"
harness_require_positive round-timeout "$round_timeout"
harness_require_positive total-timeout "$total_timeout"
max_round_timeout=${CXLKV_N_VM_E2E_MAX_ROUND_TIMEOUT_SEC:-21600}
harness_require_positive max-round-timeout "$max_round_timeout"
((round_timeout <= max_round_timeout)) || { echo "round-timeout exceeds $max_round_timeout" >&2; exit 2; }
harness_require_positive deploy-timeout "$deploy_timeout"
((deploy_timeout <= 3600)) || { echo "deploy-timeout must be at most 3600 seconds" >&2; exit 2; }
if [[ $suite == latency_canary ]]; then
  if ((round_timeout_set || total_timeout_set || out_dir_set)); then
    echo "--suite latency_canary only accepts --profile fixed-latency, --rounds, --config, --vms, --workers, --execute, and --dry-run" >&2
    exit 2
  fi
  if ((rounds > 5)); then
    echo "--rounds must be between 1 and 5 for --suite latency_canary" >&2
    exit 2
  fi
fi

[[ -z $vms ]] || harness_require_positive vms "$vms"
[[ -z $foreground_workers ]] || harness_require_positive workers "$foreground_workers"
harness_prepare_scope
harness_select_vm_config "$vms" "$foreground_workers"
harness_load_vm_layout "$config" 0
if ((!execute)); then harness_fixed_latency; fi
foreground_workers="$(harness_foreground_count "$config")"
harness_require_positive workers "$foreground_workers"
if [[ $suite == latency_canary ]]; then workload=latency_canary; fi
if ((!execute)); then harness_capacity_plan "$workload" "$record_count"; fi
state="$runtime/e2e/prepared_state.json"
harness_load_profile "$profile"
if [[ $suite != kv_bench ]]; then
  ((round_timeout_set)) || round_timeout=180
fi
if [[ $suite == latency_canary ]] && ((!prepare_only)); then
  plan_out="$requested_out"
  [[ -n "$plan_out" ]] || plan_out="<new exp_data directory>"
  forward_script=$(project_path "$E2E_CANARY_SCRIPT")
  forward_args=(--rounds "$rounds")
  if ((execute == 0)); then
    forward_args+=(--dry-run)
  fi
  if ((execute == 0)); then
    harness_plan_line "$PROJECT_ID" "$suite" "$profile" "$record_count" false "$plan_out"
    printf 'config=%s\n' "$config"
    harness_print_build_plan
    printf 'forward=%s' "$forward_script"
    printf ' %q' "${forward_args[@]}"
    printf '\n'
    exit 0
  fi
  export CXLKV_E2E_LATENCY_CANARY_TOTAL_KEYS="$record_count"
  unset CXLKV_E2E_KV_BENCH_UPDATE
  unset CXLKV_E2E_KV_BENCH_WORKLOAD
  harness_acquire_lock "$PROJECT_ID" "$config" "$vm_count" "$base_port" "$runtime" canary "$storage" "$backing" "$reuse_lock"
  shared_vm_resources_validate "$storage" "$backing" "$base_port" "$vm_count" 1 "$config"
  minimum_swcc_mb=$(harness_min_swcc_mb "$workload" "$record_count")
  harness_preflight pre-run "$minimum_swcc_mb"
  if [[ $CXL_SWCC_TRIM_STATUS == NOT_SUPPORT ]]; then exit 0; fi
  harness_fixed_latency
  "$forward_script" "${forward_args[@]}"
  exit $?
fi

harness_load_build_context
names=$(project_participants "$suite")
read -r -a targets <<<"${names//$'\n'/ }"
((${#targets[@]} > 0)) || exit 2
participants=("${targets[@]/#/$build_bin_dir/}" "$build_bin_dir/cxl_pool_initer")
leader=${targets[0]}
follower=${targets[1]:-$leader}

if [[ "$execute" -eq 0 ]]; then
  plan_out="$requested_out"
  [[ -n "$plan_out" ]] || plan_out="<new exp_data directory>"
  harness_plan_line "$PROJECT_ID" "$suite" "$profile" "$record_count" false "$plan_out"
  printf 'config=%s\n' "$config"
  harness_print_build_plan
  printf "%s\n" "${latency_state[@]}"
  exit 0
fi

harness_open_output "$PROJECT_ID" "$suite"
harness_lock_or_fail "$PROJECT_ID" "$PROJECT_ID" "$suite" "$foreground_workers" "$reuse_lock" "$workload"
harness_fixed_latency
participant_manifest="$run_runtime/participants.manifest"
closure_manifest="$run_runtime/closure.manifest"
harness_run_build "${targets[@]}"
harness_validate_participants || harness_fail compile-contract compile-contract

ssh_control_path="$(harness_ssh_control_path "$run_runtime" "$PROJECT_ID" "$config_sha")"

export CXLKV_N_VM_E2E_RUN_TOKEN="$run_id"
export CXLKV_N_VM_E2E_LOG_DIR="$out_dir/round_logs"
export CXLKV_N_VM_E2E_ACTUAL_EVENTS="$out_dir/actual_events.jsonl"
export CXLKV_N_VM_E2E_SSH_CONTROL_PATH="$ssh_control_path"
export CXLKV_PROJECT_ROOT="$root"
export CXLKV_VM_PROJECT_ROOT="$remote_root"
export CXLKV_E2E_KV_BENCH_TOTAL_KEYS="$record_count"
if [[ "$suite" == kv_bench && "$workload" == large ]]; then
  export CXLKV_E2E_KV_BENCH_UPDATE=1
else
  unset CXLKV_E2E_KV_BENCH_UPDATE
fi
if [[ "$suite" == kv_bench && ("$workload" == hotread || "$workload" == uniform) ]]; then
  export CXLKV_E2E_KV_BENCH_WORKLOAD="$workload"
else
  unset CXLKV_E2E_KV_BENCH_WORKLOAD
fi

harness_freeze_participants "$profile:$suite:$build_bin_dir:$remote_root" \
  "$participant_manifest" "$closure_manifest" "${participants[@]}"
harness_mark_timing "$out_dir/run_meta.json" freeze_ms "$freeze_start_ms"

backing_real="$(realpath -m "$backing")"
backing_inode=missing
backing_size=missing
if [[ -e "$backing_real" && ! -L "$backing_real" ]]; then
  backing_inode="$(stat -c '%i' "$backing_real")"
  backing_size="$(stat -c '%s' "$backing_real")"
fi
storage_real="$(realpath -m "$storage")"
storage_source="$(findmnt -n -T "$storage_real" -o SOURCE 2>/dev/null || true)"
storage_fstype="$(findmnt -n -T "$storage_real" -o FSTYPE 2>/dev/null || true)"
storage_source=${storage_source:-missing}
storage_fstype=${storage_fstype:-missing}
pool_sha="$(harness_hash_file "$build_bin_dir/cxl_pool_initer")"
guest_vm0_sha="$(harness_hash_file "$build_bin_dir/$leader")"
guest_vm1_sha="$(harness_hash_file "$build_bin_dir/$follower")"
guest_participant_sha="$guest_vm0_sha"
for ((guest_node = 1; guest_node < vm_count; ++guest_node)); do
  guest_participant_sha+=",$guest_vm1_sha"
done
state_common=(
  "${latency_state[@]}" "project_id=$PROJECT_ID" "repo_root=$root" "latency_sim_fingerprint=$latency_sha"
  "build_fingerprint=$source_fingerprint" "compile_contract=$build_preset/$build_type/$optimization/compile-$compile_off/ndebug-$e2e_ndebug/lto-$lto"
  "vm_count=$vm_count" "ssh_base_port=$base_port"
  "storage_path=$storage_real" "storage_source=$storage_source" "storage_fstype=$storage_fstype"
  "participant_targets=$(IFS=,; echo "${targets[*]}"),cxl_pool_initer"
  "participant_elf_sha256=$participant_sha"
  "runtime_closure_manifest_path=${HARNESS_CLOSURE_CACHE_MANIFEST:-}"
  "runtime_closure_cache_key=${HARNESS_CLOSURE_CACHE_KEY:-}"
  "runtime_closure_manifest_sha256=$closure_sha"
  "runtime_closure_manifest_sha=$closure_sha"
  "experiment_config_path=$config" "experiment_config_sha256=$config_sha"
  "guest_participant_sha256=$guest_participant_sha" "guest_config_sha256=$config_sha"
  "remote_root=$remote_root" "backing_path=$backing_real"
  "backing_inode=$backing_inode" "backing_size=$backing_size"
)
if [[ "$config" == "$root/"* ]]; then
  remote_config="$remote_root/${config#"$root/"}"
else
  remote_config="$config"
fi
printf -v q_remote_config '%q' "$remote_config"
printf -v q_remote_base_config '%q' "$remote_root/$(basename "$HARNESS_BASE_EXPERIMENT_CONFIG")"
printf -v q_bin '%q' "$remote_root/$build_bin_rel"
probe_command="set -eu
$(harness_latency_probe)
participant_path=$q_bin/$follower
if [ {node} -eq 0 ]; then participant_path=$q_bin/$leader; fi
boot_id=\$(cat /proc/sys/kernel/random/boot_id)
participant_sha=\$(sha256sum -- \"\$participant_path\")
config_sha=\$(cat -- $q_remote_base_config $q_remote_config | sha256sum)
pool_sha=\$(sha256sum -- $q_bin/cxl_pool_initer)
printf 'node={node} boot_id=%s participant=%s config=%s pool=%s\\n' \"\$boot_id\" \"\${participant_sha%% *}\" \"\${config_sha%% *}\" \"\${pool_sha%% *}\""
guest_probe_file="$out_dir/logs/guest_probe.txt"
guest_probe_sha=""
predeploy_probe_ok=0
prepare_start_ms=$(harness_now_ms)
probe_start_ms=$(harness_now_ms)
if guest_probe_sha="$(harness_probe_guest "$vm_count" "$base_port" "$ssh_control_path" "$guest_probe_file" "$probe_command")" && \
   harness_probe_matches "$guest_probe_file" "$vm_count" "$guest_participant_sha" "$config_sha" "$pool_sha" \
     2>"$out_dir/logs/probe_check_before_deploy.log"; then
  predeploy_probe_ok=1
  echo "GUEST_PREDEPLOY_PROBE_MATCH sha=$guest_probe_sha"
  harness_update_meta "$out_dir/run_meta.json" "predeploy_probe_status=match"
else
  echo "GUEST_PREDEPLOY_PROBE_NOT_AUTHORITATIVE reason=unreachable_or_stale_artifact" >&2
  harness_update_meta "$out_dir/run_meta.json" "predeploy_probe_status=stale_or_unavailable"
fi
harness_record_probe_meta "$out_dir/run_meta.json" "$guest_probe_file" "$vm_count" "$guest_participant_sha" "$config_sha" "$pool_sha"
harness_mark_timing "$out_dir/run_meta.json" probe_ms "$probe_start_ms"
guest_boot_ids=""
[[ -f "$guest_probe_file" ]] && guest_boot_ids="$(harness_probe_boot_ids "$guest_probe_file" || true)"
prepared_state=refreshed
state_expected=("${state_common[@]}" "guest_artifact_manifest_sha256=$guest_probe_sha" "vm_boot_ids=$guest_boot_ids")
if ((predeploy_probe_ok == 1)) && harness_state_matches "$state" "${state_expected[@]}"; then
  prepared_state=hit
  echo "PREPARED_STATE_HIT"
else
  echo "PREPARED_STATE_MISS reason=manifest_or_build_or_config_changed"
  harness_close_ssh_masters "$vm_count" "$base_port" "$ssh_control_path"
  harness_update_meta "$out_dir/run_meta.json" "failed_stage=prepare" "reason=prepared-state-miss"
  deploy_manifest="$run_runtime/deploy.manifest"
  if ! harness_write_deploy_manifest "$deploy_manifest" "$participant_manifest" "$closure_manifest" \
      "$config" \
      >"$out_dir/logs/deploy-manifest.log" 2>&1; then
    harness_fail deploy deploy
  fi
  harness_latency_manifest "$deploy_manifest" || harness_fail deploy latency-manifest
  deploy_manifest_sha="$(harness_hash_file "$deploy_manifest")"
  harness_record_manifest_shas \
    "deploy_manifest_sha256=$deploy_manifest_sha" \
    "failed_stage=deploy" "reason=deploy"
  sync_binary="$(harness_resolve_host_tool sync_files_2_vms CXLKV_SYNC_FILES_BINARY)" || harness_fail deploy deploy
  deploy_start_ms=$(harness_now_ms)
  harness_sync_manifest "$deploy_manifest" "$out_dir/logs/preflight.log" "$deploy_timeout" 1 "$sync_binary" || {
    deploy_status=$?
    echo "PREPARED_STATE_INVALID reason=preflight_failed" >&2
    deploy_node="$(sed -n 's/.*SYNC_NODE_FAILED node=\([0-9][0-9]*\).*$/\1/p' "$out_dir/logs/preflight.log" | head -n 1)"
    deploy_reason=deploy
    grep -q 'stage=ssh' "$out_dir/logs/preflight.log" && deploy_reason=ssh
    harness_fail deploy "$deploy_reason" "${deploy_node:-}" failed \
      "deploy_exit_code=$deploy_status" "first_node=${deploy_node:-null}"
  }
  harness_mark_timing "$out_dir/run_meta.json" deploy_ms "$deploy_start_ms"
  harness_close_ssh_masters "$vm_count" "$base_port" "$ssh_control_path"
  probe_start_ms=$(harness_now_ms)
  if ! guest_probe_sha="$(harness_probe_guest "$vm_count" "$base_port" "$ssh_control_path" "$guest_probe_file" "$probe_command")" || \
     ! harness_probe_matches "$guest_probe_file" "$vm_count" "$guest_participant_sha" "$config_sha" "$pool_sha" \
       2>"$out_dir/logs/probe_check_after_prepare.log"; then
    echo "PREPARED_STATE_INVALID reason=guest_probe_failed_after_preflight" >&2
    harness_record_probe_meta "$out_dir/run_meta.json" "$guest_probe_file" "$vm_count" "$guest_participant_sha" "$config_sha" "$pool_sha"
    harness_mark_timing "$out_dir/run_meta.json" probe_ms "$probe_start_ms"
    first_probe_node="$(harness_probe_first_failed_node "$guest_probe_file" || true)"
    probe_reason="$(harness_probe_failure_reason "$guest_probe_file")"
    harness_fail probe "$probe_reason" "${first_probe_node:-}"
  fi
  guest_boot_ids="$(harness_probe_boot_ids "$guest_probe_file")"
  if [[ -z "$guest_probe_sha" ]]; then
    probe_reason="$(harness_probe_failure_reason "$guest_probe_file")"
    harness_fail probe "$probe_reason"
  fi
  harness_record_probe_meta "$out_dir/run_meta.json" "$guest_probe_file" "$vm_count" "$guest_participant_sha" "$config_sha" "$pool_sha"
  harness_mark_timing "$out_dir/run_meta.json" probe_ms "$probe_start_ms"
  harness_write_state "$state" "${state_common[@]}" \
    "guest_artifact_manifest_sha256=$guest_probe_sha" "vm_boot_ids=$guest_boot_ids"
  echo "PREPARED_STATE_REFRESHED"
fi
harness_mark_timing "$out_dir/run_meta.json" prepare_ms "$prepare_start_ms"

harness_write_common_meta "$out_dir/run_meta.json" "$PROJECT_ID" "$suite" "$profile" "$record_count" \
  "$config" "$source_fingerprint" "$latency_sha" "$prepared_state" "$remote_root"
harness_record_build_meta "$out_dir/run_meta.json"
harness_update_meta "$out_dir/run_meta.json" "load_policy=once"
harness_record_manifest_shas
harness_sizes "$workload"
PYTHONPATH="$script_dir" python3 - "$out_dir/run_meta.json" "$rounds" "$round_timeout" "$total_timeout" "$workload" \
  "${CXL_KV_BENCH_LATENCY_HIST:-${CXLKV_E2E_KV_BENCH_LATENCY_HIST:-0}}" \
  "$key_bytes" "$value_bytes" \
  "${E2E_REQUEST_DISTRIBUTION:-zipfian}" "${E2E_DELETE_PROPORTION:-1.0}" <<'PY'
import json, sys
from pathlib import Path
p = Path(sys.argv[1]); d = json.loads(p.read_text())
from tigon_contract import partition_sha
d["partition_boundaries_sha256"] = partition_sha(d["vm_count"], int(sys.argv[7]), sys.argv[5], d["record_count"])
d.update({"rounds": int(sys.argv[2]), "round_timeout_sec": int(sys.argv[3]),
          "total_timeout_sec": int(sys.argv[4]), "warmup_rounds": 0, "workload": sys.argv[5],
          "latency_hist": int(sys.argv[6]), "key_size_bytes": int(sys.argv[7]), "value_size_bytes": int(sys.argv[8]),
          "request_distribution": sys.argv[9], "delete_proportion": sys.argv[10]})
p.write_text(json.dumps(d, indent=2, sort_keys=True) + "\n")
PY
: >"$out_dir/actual_events.jsonl"
mkdir -p "$out_dir/logs" "$out_dir/round_logs"

if ((prepare_only)); then
  harness_record_probe_meta "$out_dir/run_meta.json" "$guest_probe_file" "$vm_count" "$guest_participant_sha" "$config_sha" "$pool_sha"
  harness_update_meta "$out_dir/run_meta.json" "failed_stage=" "reason=prepared"
  cleanup_start_ms=$(harness_now_ms)
  trap 'ssh_control_path=; harness_cleanup' EXIT
  harness_close_ssh_masters "$vm_count" "$base_port" "$ssh_control_path"
  harness_mark_timing "$out_dir/run_meta.json" cleanup_ms "$cleanup_start_ms"
  harness_mark_timing "$out_dir/run_meta.json" total_prepare_ms "$total_start_ms"
  harness_emit_result "$out_dir" PREPARED prepare-only "" verified prepared
  exit 0
fi

runner_status=0
run_e2e_rounds >"$out_dir/logs/runner.log" 2>&1 || runner_status=$?
harness_record_runner_exit "$out_dir/run_meta.json" "$runner_status"

set +e
expected_pool_resets=
if ((runner_status == 0)); then
  expected_pool_resets=$rounds
fi
harness_record_pool_reset_meta "$out_dir/run_meta.json" "$out_dir/actual_events.jsonl" "$expected_pool_resets"
pool_reset_status=$?
set -e
if ((pool_reset_status == 1 || (runner_status == 0 && pool_reset_status != 0))); then
  harness_fail pool-reset pool-reset "" verified
fi

status="$(harness_classify_status "$runner_status")"
if [[ $status == CHECK_CLEAN ]] && grep -qx NOT_SUPPORT "$out_dir/logs/runner.log"; then status=NOT_SUPPORT; fi
failed_stage=
result_reason=
if [[ "$status" == HARNESS_INVALID ]]; then
  failed_stage=runner
  result_reason=runner
fi
cleanup_start_ms=$(harness_now_ms)
trap 'ssh_control_path=; harness_cleanup' EXIT
harness_close_ssh_masters "$vm_count" "$base_port" "$ssh_control_path"
harness_mark_timing "$out_dir/run_meta.json" cleanup_ms "$cleanup_start_ms"
harness_mark_timing "$out_dir/run_meta.json" total_prepare_ms "$total_start_ms"
harness_emit_result "$out_dir" "$status" "$failed_stage" "" verified "$result_reason"
if [[ -n $E2E_SUMMARIZER_SCRIPT ]]; then
  python3 "$(project_path "$E2E_SUMMARIZER_SCRIPT")" --suite "$suite" \
    "$out_dir/round_logs" --out-dir "$out_dir" >"$out_dir/logs/summarizer.log" 2>&1 || {
      if [[ $status != HARNESS_INVALID ]]; then harness_fail summarize invalid-summary "" verified; fi
    }
fi
if [[ $status == CHECK_CLEAN || $status == NOT_SUPPORT ]]; then
  exit 0
fi
exit 125
