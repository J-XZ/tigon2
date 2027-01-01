#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
source "$REPO_ROOT/scripts/e2e/n_vm_ssh_e2e_common.sh"

usage() {
	cat <<'USAGE'
Usage:
  tools/run_e2e_trace.sh --env-file PATH

Run one trace phase. PATH is the shell env file written by
scripts/e2e/run_vm_trace.sh for that phase.
USAGE
}

env_file=""
while [[ $# -gt 0 ]]; do
	case "$1" in
	--env-file)
		env_file="${2:-}"
		shift 2
		;;
	-h | --help)
		usage
		exit 0
		;;
	*)
		echo "unknown option: $1" >&2
		usage >&2
		exit 2
		;;
	esac
done
if [[ -z "$env_file" || ! -f "$env_file" ]]; then
	echo "missing env file" >&2
	usage >&2
	exit 2
fi

set -a
# shellcheck disable=SC1090
source "$env_file"
set +a

REPO_ROOT="${CXLKV_PROJECT_ROOT:?}"
ROOT="$REPO_ROOT"
REMOTE_ROOT="${CXLKV_VM_PROJECT_ROOT:-$REPO_ROOT}"
export CXLKV_N_VM_E2E_RUN_TOKEN="${RUN_ID:?}"
n_vm_e2e_parse_preset_args --preset "${BUILD_PRESET:?}"
BUILD_BIN_REL="$(n_vm_e2e_build_bin_rel)"

VM_COUNT=0
VM_SSH_BASE_PORT=0
n_vm_e2e_prepare_ssh 60
trap n_vm_e2e_close_ssh_masters EXIT

validate_repo_path() {
	local label="$1" path="$2"
	if [[ "$path" = /* ]]; then
		echo "${label} must be repo-relative, got absolute: ${path}" >&2
		exit 2
	fi
	if [[ "$path" =~ [[:space:]] ]]; then
		echo "${label} must not contain whitespace: ${path}" >&2
		exit 2
	fi
	local comp
	IFS='/' read -ra comps <<<"$path"
	for comp in "${comps[@]}"; do
		if [[ "$comp" == ".." ]]; then
			echo "${label} must not contain '..' (repo escape): ${path}" >&2
			exit 2
		fi
	done
}

if [[ "${TRACE_CONFIG:?}" = /* ]]; then
	full_trace_config="$(realpath -m -- "$TRACE_CONFIG")"
else
	validate_repo_path "e2e_trace config path" "$TRACE_CONFIG"
	full_trace_config="$(realpath -m -- "${REPO_ROOT}/${TRACE_CONFIG}")"
fi
if [[ ! -f "$full_trace_config" ]]; then
	echo "trace config not found: $full_trace_config" >&2
	exit 2
fi
case "$full_trace_config" in
"$REPO_ROOT"/*) TRACE_CONFIG="${full_trace_config#"$REPO_ROOT/"}" ;;
*)
	echo "trace config must be inside the repository root for guest deployment: $full_trace_config" >&2
	exit 2
	;;
esac
export CXLKV_E2E_TRACE_PHASE="${PHASE:?}"
export CXLKV_E2E_TRACE_CONFIG_JSONC="$TRACE_CONFIG"

cd "$REPO_ROOT"
: "${CXLKV_EXPERIMENT_CONFIG_JSONC:?}"
VM_COUNT="$(n_vm_e2e_vm_count)"
VM_SSH_BASE_PORT="$(n_vm_e2e_ssh_base_port)"
if ! [[ "$VM_COUNT" =~ ^[0-9]+$ ]] || ((VM_COUNT < 1)); then
	echo "invalid vm.count=${VM_COUNT}" >&2
	exit 2
fi

base_config="$(python3 "$REPO_ROOT/xz_scripts/fish_utils/experiment_config_get.py" --base-path "$CXLKV_EXPERIMENT_CONFIG_JSONC")"
remote_base_config="$REMOTE_ROOT/$(basename "$base_config")"
declare -A unique_trace_dirs=()
session_mode=0
declare -a session_phases=()
if [[ -n "${SESSION_PLAN:-}" ]]; then
	[[ -f "$SESSION_PLAN" ]] || {
		echo "session plan not found: $SESSION_PLAN" >&2
		exit 2
	}
	mapfile -t session_phases < <(cut -f1 -- "$SESSION_PLAN" | awk 'NF && !seen[$0]++')
	((${#session_phases[@]} > 0)) || {
		echo "session plan is empty: $SESSION_PLAN" >&2
		exit 2
	}
	session_mode=1
else
	session_phases=("$PHASE")
fi

for trace_phase in "${session_phases[@]}"; do
	if ! plan_text="$(python3 "$REPO_ROOT/scripts/e2e/trace_contract.py" phase \
		--experiment-config "$CXLKV_EXPERIMENT_CONFIG_JSONC" \
		--trace-config "$full_trace_config" --phase="$trace_phase" \
		--vm-count "$VM_COUNT" --repo-root "$REPO_ROOT")"; then
		exit 2
	fi
	while IFS=$'\t' read -r _nid _first _workers dir; do
		[[ -n "${_nid:-}" ]] || continue
		unique_trace_dirs["$dir"]=1
	done <<<"$plan_text"
done

mkdir -p "${LOG_DIR:?}"

kill_existing() {
	local node port stop_command
	local -a cleanup_pids=()
	stop_command="$(n_vm_e2e_stop_command e2e_trace_runner)"
	for ((node = 0; node < VM_COUNT; ++node)); do
		port=$((VM_SSH_BASE_PORT + node))
		(
			timeout --kill-after=2s 12s ssh -p "$port" "${SSH_OPTS[@]}" root@localhost \
				"$stop_command" \
				>/dev/null 2>&1
		) &
		cleanup_pids+=("$!")
	done
	local cleanup_status=0 pid
	for pid in "${cleanup_pids[@]}"; do
		wait "$pid" || cleanup_status=1
	done
	return "$cleanup_status"
}

verify_no_existing_runners() {
	local node port existing
	for ((node = 0; node < VM_COUNT; ++node)); do
		port=$((VM_SSH_BASE_PORT + node))
		if ! existing="$(ssh -p "$port" "${SSH_OPTS[@]}" root@localhost \
			"$(declare -f n_vm_e2e_guest_pids); n_vm_e2e_guest_pids e2e_trace_runner")"; then
			echo "node${node}: failed to verify existing e2e_trace_runner state" >&2
			exit 2
		fi
		if [[ -n "$existing" ]]; then
			echo "node${node}: stale e2e_trace_runner remains after cleanup" >&2
			echo "$existing" >&2
			exit 1
		fi
	done
}

sync_runtime_inputs() {
	local runner="${REPO_ROOT}/${BUILD_BIN_REL}/e2e_trace_runner"
	local pool_initer="${REPO_ROOT}/${BUILD_BIN_REL}/cxl_pool_initer"
	if [[ ! -x "$runner" ]]; then
		echo "runner binary not found or not executable: $runner" >&2
		echo "expected binary directory: ${BUILD_BIN_REL}" >&2
		echo "build it first, for example: cmake --build --preset $BUILD_PRESET --target e2e_trace_runner" >&2
		exit 2
	fi
	if [[ "$RESET_POOL" -eq 1 && ! -x "$pool_initer" ]]; then
		echo "pool initializer not found or not executable: $pool_initer" >&2
		echo "expected binary directory: ${BUILD_BIN_REL}" >&2
		echo "build it first, for example: cmake --build --preset $BUILD_PRESET --target cxl_pool_initer" >&2
		exit 2
	fi

	local node port remote_build_dir remote_trace_dir
	remote_build_dir="${REMOTE_ROOT}/${BUILD_BIN_REL}"
	remote_trace_dir="${REMOTE_ROOT}/tools"

	for ((node = 0; node < VM_COUNT; ++node)); do
		port=$((VM_SSH_BASE_PORT + node))

		ssh -p "$port" "${SSH_OPTS[@]}" root@localhost \
			"mkdir -p '$remote_build_dir' '$remote_trace_dir'"

		n_vm_e2e_trace_rsync -a -e "$(n_vm_e2e_ssh_rsh "$port")" \
			"$base_config" \
			"root@localhost:$remote_base_config"

		n_vm_e2e_trace_rsync -a -e "$(n_vm_e2e_ssh_rsh "$port")" \
			"$runner" "root@localhost:${remote_build_dir}/e2e_trace_runner"

		if [[ "$RESET_POOL" -eq 1 && "$node" -eq 0 ]]; then
			n_vm_e2e_trace_rsync -a -e "$(n_vm_e2e_ssh_rsh "$port")" \
				"$pool_initer" "root@localhost:${REMOTE_ROOT}/${BUILD_BIN_REL}/cxl_pool_initer"
		fi

		n_vm_e2e_trace_rsync -a --exclude generated/ -e "$(n_vm_e2e_ssh_rsh "$port")" \
			"${REPO_ROOT}/tools/" "root@localhost:${remote_trace_dir}/"

		local config_src="${REPO_ROOT}/${CXLKV_E2E_TRACE_CONFIG_JSONC}"
		if [[ -f "$config_src" ]]; then
			local config_rel_dir
			config_rel_dir="$(dirname "$CXLKV_E2E_TRACE_CONFIG_JSONC")"
			local remote_config_dir="${REMOTE_ROOT}/${config_rel_dir}"
			ssh -p "$port" "${SSH_OPTS[@]}" root@localhost "mkdir -p '$remote_config_dir'"
			n_vm_e2e_trace_rsync -a -e "$(n_vm_e2e_ssh_rsh "$port")" \
				"$config_src" "root@localhost:${remote_config_dir}/"
		fi

		local exp_config_src=""
		exp_config_src="${CXLKV_EXPERIMENT_CONFIG_JSONC:-}"
		if [[ "$exp_config_src" == "${REPO_ROOT}/"* ]]; then
			exp_config_src="${exp_config_src#"${REPO_ROOT}/"}"
		fi
		if [[ -n "$exp_config_src" && "$exp_config_src" != /* ]]; then
			validate_repo_path "experiment_config" "$exp_config_src"
			if [[ -f "${REPO_ROOT}/${exp_config_src}" ]]; then
				local exp_config_rel_dir
				exp_config_rel_dir="$(dirname "$exp_config_src")"
				local remote_exp_config_dir="${REMOTE_ROOT}/${exp_config_rel_dir}"
				ssh -p "$port" "${SSH_OPTS[@]}" root@localhost \
					"mkdir -p '$remote_exp_config_dir'"
				n_vm_e2e_trace_rsync -a -e "$(n_vm_e2e_ssh_rsh "$port")" \
					"${REPO_ROOT}/${exp_config_src}" \
					"root@localhost:${remote_exp_config_dir}/"
			fi
		fi

		for td in "${!unique_trace_dirs[@]}"; do
			local local_td="$td"
			case "$local_td" in
			"$REPO_ROOT"/*) local_rel="${local_td#"$REPO_ROOT/"}" ;;
			*)
				echo "trace directory must be inside repository root: $local_td" >&2
				exit 2
				;;
			esac
			local remote_td="${REMOTE_ROOT}/${local_rel}"
			ssh -p "$port" "${SSH_OPTS[@]}" root@localhost "mkdir -p '$remote_td'"
			n_vm_e2e_trace_rsync -a --delete -e "$(n_vm_e2e_ssh_rsh "$port")" \
				"$local_td/" "root@localhost:${remote_td}/"
		done
	done
}

verify_synced_file_sha256() {
	local node="$1" port="$2" label="$3" local_path="$4" remote_path="$5"
	local local_sha remote_sha quoted_remote_path
	if [[ ! -f "$local_path" ]]; then
		echo "cannot verify ${label}; local file missing: ${local_path}" >&2
		exit 2
	fi
	local_sha="$(sha256sum "$local_path" | awk '{print $1}')"
	printf -v quoted_remote_path '%q' "$remote_path"
	if ! remote_sha="$(ssh -p "$port" "${SSH_OPTS[@]}" root@localhost \
		"sha256sum ${quoted_remote_path} 2>/dev/null" | awk '{print $1}')"; then
		echo "node${node}: failed to verify ${label}: ${remote_path}" >&2
		exit 2
	fi
	if [[ -z "$remote_sha" || "$remote_sha" != "$local_sha" ]]; then
		echo "node${node}: stale or mismatched ${label}" >&2
		echo "  local : ${local_path} sha256=${local_sha}" >&2
		echo "  remote: ${remote_path} sha256=${remote_sha:-missing}" >&2
		exit 2
	fi
}

verify_runtime_inputs_synced() {
	local runner="${REPO_ROOT}/${BUILD_BIN_REL}/e2e_trace_runner"
	local pool_initer="${REPO_ROOT}/${BUILD_BIN_REL}/cxl_pool_initer"
	local trace_config_src="${REPO_ROOT}/${CXLKV_E2E_TRACE_CONFIG_JSONC}"
	local exp_config_src="${CXLKV_EXPERIMENT_CONFIG_JSONC:-}"
	local node port
	if [[ "$exp_config_src" == "${REPO_ROOT}/"* ]]; then
		exp_config_src="${exp_config_src#"${REPO_ROOT}/"}"
	fi

	for ((node = 0; node < VM_COUNT; ++node)); do
		port=$((VM_SSH_BASE_PORT + node))
		verify_synced_file_sha256 "$node" "$port" "e2e_trace_runner" \
			"$runner" "${REMOTE_ROOT}/${BUILD_BIN_REL}/e2e_trace_runner"
		verify_synced_file_sha256 "$node" "$port" "base experiment config" \
			"$base_config" \
			"$remote_base_config"
		if [[ "$RESET_POOL" -eq 1 && "$node" -eq 0 ]]; then
			verify_synced_file_sha256 "$node" "$port" "cxl_pool_initer" \
				"$pool_initer" "${REMOTE_ROOT}/${BUILD_BIN_REL}/cxl_pool_initer"
		fi
		verify_synced_file_sha256 "$node" "$port" "trace config" \
			"$trace_config_src" "${REMOTE_ROOT}/${CXLKV_E2E_TRACE_CONFIG_JSONC}"
		if [[ -n "$exp_config_src" && "$exp_config_src" != /* &&
			-f "${REPO_ROOT}/${exp_config_src}" ]]; then
			verify_synced_file_sha256 "$node" "$port" "experiment config" \
				"${REPO_ROOT}/${exp_config_src}" "${REMOTE_ROOT}/${exp_config_src}"
		fi
	done
}

reset_pool_if_requested() {
	if [[ "${RESET_POOL:?}" -ne 1 ]]; then
		return 0
	fi
	local reset_start_ms reset_status=0 reset_elapsed_ms
	reset_start_ms="$(n_vm_e2e_now_ms)"
	if n_vm_e2e_try_fast_reset_shared_mem_backing; then
		reset_status=0
	else
		local reset_timeout_sec="${TIMEOUT_SEC:?}"
		if ((!session_mode)) && ((reset_timeout_sec < 600)); then
			reset_timeout_sec=600
		fi
		n_vm_e2e_reset_pool_ssh timeout --kill-after=10s "$reset_timeout_sec" \
			ssh -p "$VM_SSH_BASE_PORT" "${SSH_OPTS[@]}" ||
			reset_status=$?
	fi
	reset_elapsed_ms=$(($(n_vm_e2e_now_ms) - reset_start_ms))
	if [[ -n "$POOL_RESET_EVENTS" ]]; then
		printf '{"kind":"pool_reset","owner":"round-runner","count":%d,"elapsed_ms":%d,"status":"%s"}\n' \
			"$([[ "$reset_status" -eq 0 ]] && echo 1 || echo 0)" "$reset_elapsed_ms" \
			"$([[ "$reset_status" -eq 0 ]] && echo success || echo failed)" >>"$POOL_RESET_EVENTS"
	fi
	return "$reset_status"
}

clear_session_caches() {
	if [[ "${CXLKV_N_VM_E2E_CLEAR_CACHES:-0}" != 1 ]]; then
		echo "TRACE_CACHE_CLEAR status=skipped"
		return
	fi
	local clear_caches_script="${CXLKV_N_VM_E2E_CLEAR_CACHES_SCRIPT:-$INFRA_ROOT/scripts/clear_server_caches.sh}"
	"$clear_caches_script" --all --page-cache-only
	n_vm_e2e_warm_binaries "$VM_COUNT" "$VM_SSH_BASE_PORT" "$BUILD_BIN_REL" e2e_trace_runner e2e_trace_runner
	"$clear_caches_script" --all --cpu-cache-only \
		--cpu-workers "${CXLKV_N_VM_E2E_CLEAR_CPU_WORKERS:-4}" \
		--cpu-sweep-mb "${CXLKV_N_VM_E2E_CLEAR_CPU_SWEEP_MB:-64}"
	echo "TRACE_CACHE_CLEAR status=done"
}

kill_existing
verify_no_existing_runners
if [[ "${SKIP_RUNTIME_SYNC:-1}" -eq 1 ]]; then
	echo "e2e_trace: reuse deployed runtime inputs"
else
	sync_runtime_inputs
	verify_runtime_inputs_synced
fi
reset_pool_if_requested
clear_session_caches

pids=()
declare -A pid_nodes=()
node_log_file() {
	local node="$1"
	if ((session_mode)); then
		printf '%s/e2e_trace_session_node%s.log' "$LOG_DIR" "$node"
	else
		printf '%s/e2e_trace_%s_node%s.log' "$LOG_DIR" "$PHASE" "$node"
	fi
}

remote_exit_code_from_log() {
	local node="$1" log_file
	log_file="$(node_log_file "$node")"
	local signal_code marker_code
	[[ -f "$log_file" ]] || return 0

	signal_code="$(grep -E 'E2E_TRACE_SIGNAL signal=[0-9]+$' "$log_file" 2>/dev/null |
		tail -n 1 | sed -E 's/.* signal=([0-9]+)$/\1/')"
	if [[ "$signal_code" =~ ^[0-9]+$ ]] && ((signal_code > 0 && signal_code < 128)); then
		printf '%d\n' $((128 + signal_code))
		return 0
	fi

	if grep -Eq 'E2E_TRACE_TERMINATE$|E2E_TRACE_WORKER_EXCEPTION ' "$log_file" 2>/dev/null; then
		printf '1\n'
		return 0
	fi

	marker_code="$(grep -E 'E2E_TRACE_REMOTE_EXIT node=[0-9]+ rc=-?[0-9]+$' "$log_file" 2>/dev/null |
		tail -n 1 | sed -E 's/.* rc=(-?[0-9]+)$/\1/')"
	[[ -n "$marker_code" ]] && printf '%s\n' "$marker_code"
}
export CXLKV_N_VM_E2E_HOST_SSH_LAUNCHER_DIR="$LOG_DIR/host_ssh_launchers"
launch_node() {
	local node="$1"
	local port log_file quoted_root remote_env remote_cmd runner_command
	port=$((VM_SSH_BASE_PORT + node))
	log_file="$(node_log_file "$node")"
	quoted_root=""
	printf -v quoted_root '%q' "$REMOTE_ROOT"
	remote_env="$(n_vm_e2e_trace_remote_env "$node")"
	[[ $TIGON_MODE == original || $TIGON_MODE == prism ]] || return 2
	runner_command="./${BUILD_BIN_REL}/e2e_trace_runner --tigon_mode=${TIGON_MODE:-original}"
	if ((session_mode)); then
		printf -v quoted_phase_timeout '%q' "${PHASE_TIMEOUT_SEC:?}"
		remote_env+=" CXLKV_E2E_TRACE_SESSION=1 CXLKV_E2E_TRACE_PHASE_TIMEOUT_SEC=${quoted_phase_timeout}"
	fi
	if [[ "${CXLKV_E2E_TRACE_GDB_NODE:-}" = "$node" ]]; then
		remote_cmd="cd ${quoted_root} && ${remote_env} gdb -q -batch -ex 'set pagination off' -ex 'handle SIGSEGV stop print pass' -ex run -ex 'thread apply all bt full 32' --args ${runner_command}; rc=\$?; echo E2E_TRACE_REMOTE_EXIT node=${node} rc=\$rc; exit \$rc"
	else
		remote_cmd="cd ${quoted_root} && ${remote_env} ${runner_command}; rc=\$?; echo E2E_TRACE_REMOTE_EXIT node=${node} rc=\$rc; exit \$rc"
	fi
	(
		if ((session_mode)); then
			n_vm_e2e_run_recorded_host_ssh timeout --kill-after=10s "${TIMEOUT_SEC:?}" ssh -p "$port" "${SSH_OPTS[@]}" root@localhost \
				"$remote_cmd" <"$SESSION_PLAN"
		else
			n_vm_e2e_run_recorded_host_ssh timeout --kill-after=10s "${TIMEOUT_SEC:?}" ssh -p "$port" "${SSH_OPTS[@]}" root@localhost \
				"$remote_cmd"
		fi
	) >"$log_file" 2>&1 &
	pids+=("$!")
	pid_nodes["${pids[-1]}"]="$node"
}

for ((node = 0; node < VM_COUNT; ++node)); do
	launch_node "$node"
done

trace_wait_for_child() {
	local pid state finished_node reported_status
	finished_pid=""
	child_status=1
	while :; do
		for pid in "${remaining_pids[@]}"; do
			if kill -0 "$pid" 2>/dev/null; then
				state="$(awk '/^State:/{print $2; exit}' "/proc/$pid/status" 2>/dev/null || true)"
				[[ "$state" == Z ]] || continue
			fi
			finished_pid="$pid"
			set +e
			wait "$pid"
			child_status=$?
			set -e
			if ((child_status == 127)); then
				finished_node="${pid_nodes[$pid]:-}"
				reported_status="$(remote_exit_code_from_log "$finished_node" || true)"
				if [[ "$reported_status" =~ ^-?[0-9]+$ ]]; then
					child_status="$reported_status"
				else
					child_status=1
				fi
				echo "FAIL_FAST recovered_reaped_child node=${finished_node:-unknown} exit_code=${child_status}" >&2
			fi
			return 0
		done
		sleep 0.2
	done
}

terminate_local_children() {
	local pid
	n_vm_e2e_kill_recorded_host_ssh_launchers
	for pid in "${remaining_pids[@]}"; do
		wait "$pid" 2>/dev/null || true
	done
}

rc=0
remaining_pids=("${pids[@]}")
cleanup_triggered=0
session_signal_cleanup() {
	local signal_status=$1
	if ((cleanup_triggered == 0)); then
		cleanup_triggered=1
		terminate_local_children
		kill_existing || true
	fi
	exit "$signal_status"
}
trap 'session_signal_cleanup 124' TERM INT
while ((${#remaining_pids[@]} > 0)); do
	trace_wait_for_child
	next_remaining=()
	for pid in "${remaining_pids[@]}"; do
		if [[ "$pid" != "$finished_pid" ]]; then
			next_remaining+=("$pid")
		fi
	done
	remaining_pids=("${next_remaining[@]}")
	finished_node="${pid_nodes[$finished_pid]:-}"
	reported_status=""
	reported_source=remote-marker
	if [[ -n "$finished_node" ]]; then
		reported_status="$(remote_exit_code_from_log "$finished_node" || true)"
		if grep -Eq 'E2E_TRACE_SIGNAL signal=[0-9]+$' "$(node_log_file "$finished_node")" 2>/dev/null; then
			reported_source=signal-marker
		elif grep -Eq 'E2E_TRACE_TERMINATE$|E2E_TRACE_WORKER_EXCEPTION ' "$(node_log_file "$finished_node")" 2>/dev/null; then
			reported_source=diagnostic-marker
		fi
	fi
	if ((child_status != 0)); then
		echo "FAIL_FAST first_node=${finished_node:-unknown} exit_code=${child_status}" >&2
		rc=1
	elif [[ -z "$reported_status" ]]; then
		echo "FAIL_FAST first_node=${finished_node:-unknown} exit_code=1 reason=missing-remote-exit-marker" >&2
		rc=1
	elif ((reported_status != 0)); then
		echo "FAIL_FAST first_node=${finished_node:-unknown} exit_code=${reported_status} source=${reported_source}" >&2
		rc=1
	fi
	if ((rc != 0)); then
		cleanup_triggered=1
		terminate_local_children
		kill_existing || true
		break
	fi
done

if [[ "$rc" -ne 0 ]]; then
	if ((session_mode)); then
		echo "e2e_trace session failed; logs: ${LOG_DIR}/e2e_trace_session_node*.log" >&2
	else
		echo "e2e_trace ${PHASE} failed; logs: ${LOG_DIR}/e2e_trace_${PHASE}_node*.log" >&2
	fi
	exit "$rc"
fi

logs=()
for ((node = 0; node < VM_COUNT; ++node)); do
	logs+=("$(node_log_file "$node")")
done
n_vm_e2e_check_support "${logs[@]}" || exit 1
if grep -q '^not support:' "${logs[0]}"; then exit 0; fi

node0_log="$(node_log_file 0)"
if ! grep -Fq "is the tree initializer, initializing tree" "$node0_log" &&
	! grep -Eq 'E2E_BARRIER_TIME_US node=0 role=leader' "$node0_log"; then
	echo "node0 did not become CxlTree leader; see ${node0_log}" >&2
	exit 1
fi

for ((node = 0; node < VM_COUNT; ++node)); do
	log_file="$(node_log_file "$node")"
	if ! grep -Fq "e2e_trace_runner[node${node}]: passed." "$log_file"; then
		echo "missing pass marker in ${log_file}" >&2
		exit 1
	fi
done

if ((session_mode)); then
	echo "e2e_trace session passed on ${VM_COUNT} VM(s)"
else
	echo "e2e_trace ${PHASE} passed on ${VM_COUNT} VM(s)"
fi
