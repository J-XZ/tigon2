#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
cd "$root"
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
unset script_dir CXLKV_N_VM_E2E_HOST_SSH_LAUNCHER_DIR
export CXLKV_PROJECT_ROOT=$root CXLKV_VM_PROJECT_ROOT="$tmp/remote dir"
export CXLKV_EXPERIMENT_CONFIG_JSONC=local/pc_i7_32g/experiment_config_pc_i7_32g.jsonc
source "$root/scripts/e2e/harness_common.sh"
mkdir "$CXLKV_VM_PROJECT_ROOT"
REMOTE_ROOT=$CXLKV_VM_PROJECT_ROOT
BUILD_BIN_REL=build/bench-sim/bin
RUN_ID=probe
CXLKV_E2E_TRACE_PHASE=delete
CXLKV_E2E_TRACE_CONFIG_JSONC=trace.jsonc
SSH_OPTS=()
export TIGON_MODE=prism TIGON_OWNER_LOCAL_READ=1 CXL_KV_BENCH_KEY_BYTES=16 CXL_KV_BENCH_VALUE_BYTES=57 CXL_KV_BENCH_LATENCY_HIST=1
n_vm_e2e_run_recorded_host_ssh() {
  env -i PATH="$PATH" CXL_FIXED_LATENCY_JSONC=stale bash -c "${!#}"
}
fields='echo "$TIGON_MODE $TIGON_OWNER_LOCAL_READ $CXL_KV_BENCH_KEY_BYTES $CXL_KV_BENCH_VALUE_BYTES $CXL_KV_BENCH_LATENCY_HIST"'
[[ $(n_vm_e2e_ssh_cd_exec 10022 bash -c "$fields") == 'prism 1 16 57 1' ]]
[[ $(env -i PATH="$PATH" bash -c "$(n_vm_e2e_trace_remote_env 0) bash -c '$fields'") == 'prism 1 16 57 1' ]]
for remote in "$REMOTE_ROOT/config with spaces.jsonc" none; do
  export CXL_FIXED_LATENCY_REMOTE_PATH=$remote
  e2e=$(n_vm_e2e_ssh_cd_exec 10022 bash -c 'echo "${CXL_FIXED_LATENCY_JSONC:-none}"')
  trace=$(CXL_FIXED_LATENCY_JSONC=stale bash -c "$(n_vm_e2e_trace_remote_env 0) bash -c 'echo \"\${CXL_FIXED_LATENCY_JSONC:-none}\"'")
  [[ $e2e == "$remote" && $trace == "$remote" ]]
done
regions=$(n_vm_e2e_reset_pool_regions n_vm_e2e_pool_region_command)
[[ $regions == *'-o 0M -s 256M && '*'-o 256M -s 8192M'* && $regions != *' -e '* ]]
echo 'REMOTE_ENV_OK 6/6 POOL_RESET_OK'
