#!/usr/bin/env bash

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
INFRA_ROOT="$PROJECT_ROOT/thirdparty_libs/cxl_vm_infra"
export CXLKV_PROJECT_ROOT="$PROJECT_ROOT" CXL_VM_PROJECT_ROOT="$PROJECT_ROOT" CXL_VM_INFRA_ROOT="$INFRA_ROOT"
export PYTHONDONTWRITEBYTECODE=1
PROJECT_ID=tigon
export PROJECT_ID TIGON_MODE="${TIGON_MODE:-original}"
TRACE_PARTICIPANT_TARGET=e2e_trace_runner
E2E_CANARY_SCRIPT=tools/run_e2e_latency_canary.sh
E2E_SUMMARIZER_SCRIPT=tools/summarize_e2e_perf.py
TRACE_PREPARE_SCRIPT=scripts/e2e/prepare_ycsb_traces.sh
TRACE_RUNNER_SCRIPT=tools/run_e2e_trace.sh
TRACE_SUMMARIZER_SCRIPT=tools/summarize_e2e_trace_rounds.py
TRACE_DEFAULT_CONFIG=tools/trace_config_example.jsonc
CXL_LAYOUT_CHECK_TARGET=cxl_layout_check

project_path() {
	if [[ $1 == /* ]]; then printf '%s\n' "$1"; else printf '%s/%s\n' "$PROJECT_ROOT" "$1"; fi
}

project_participants() {
	case $1 in
		kv_bench|latency_canary) printf 'vm0_e2e_%s vm1_e2e_%s\n' "$1" "$1" ;;
		*) echo "invalid suite: $1" >&2; return 2 ;;
	esac
}

n_vm_fixed_latency_env() {
    if [[ -n ${CXL_FIXED_LATENCY_REMOTE_PATH:-} && $CXL_FIXED_LATENCY_REMOTE_PATH != none ]]; then
        printf 'CXL_FIXED_LATENCY_JSONC=%q ' "$CXL_FIXED_LATENCY_REMOTE_PATH"
    elif [[ -n ${CXL_FIXED_LATENCY_JSONC:-} && -z ${CXL_FIXED_LATENCY_REMOTE_PATH:-} ]]; then
        printf 'CXL_FIXED_LATENCY_JSONC=%q ' "$(n_vm_e2e_remap_path_for_remote "$CXL_FIXED_LATENCY_JSONC")"
    else
        printf 'env -u CXL_FIXED_LATENCY_JSONC '
    fi
}

n_vm_e2e_parse_preset_args() {
	CXLKV_N_VM_E2E_PRESET=dev
	if (($#)); then
		if [[ $# != 2 || $1 != --preset || ! ${2:-} =~ ^(dev|bench|bench-sim|bench-prof|asan)$ ]]; then
			echo "expected --preset dev|bench|bench-sim|bench-prof|asan" >&2
			return 2
		fi
		CXLKV_N_VM_E2E_PRESET=$2
	fi
	export CXLKV_N_VM_E2E_PRESET
}

n_vm_e2e_build_bin_rel() {
	local rel="${CXLKV_N_VM_E2E_BUILD_BIN_REL:-build/${CXLKV_N_VM_E2E_PRESET:-dev}/bin}"
	if [[ ! "$rel" =~ ^[A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)*$ || "/$rel/" == */../* || "/$rel/" == */./* ]]; then
		echo "n_vm_ssh_e2e: invalid canonical build path: $rel" >&2
		return 2
	fi
	printf '%s\n' "$rel"
}

n_vm_e2e_guest_pids() {
	local exe path name pid target
	for exe in /proc/[0-9]*/exe; do
		path=$(readlink -- "$exe" 2>/dev/null) || continue
		path=${path%" (deleted)"}
		name=${path##*/}
		[[ $name =~ ^(vm[0-9]+_e2e_[a-z_]+|e2e_trace_runner)$ ]] || continue
		pid=${exe#/proc/}
		if (($# == 0)); then
			printf '%s\n' "${pid%/exe}"
		else
			for target in "$@"; do
				if [[ $name == "$target" ]]; then
					printf '%s\n' "${pid%/exe}"
					break
				fi
			done
		fi
	done
}

n_vm_e2e_stop_guest() {
	local grace=$1 signal deadline
	shift
	local -a pids
	for signal in TERM KILL; do
		mapfile -t pids < <(n_vm_e2e_guest_pids "$@")
		((${#pids[@]})) || return 0
		kill -"$signal" "${pids[@]}" 2>/dev/null || true
		deadline=$((SECONDS + grace))
		while ((SECONDS < deadline)); do
			[[ -n $(n_vm_e2e_guest_pids "$@") ]] || return 0
			sleep 0.2
		done
	done
	mapfile -t pids < <(n_vm_e2e_guest_pids "$@")
	((${#pids[@]} == 0)) || { echo "STALE_GUEST_PROCESS pids=${pids[*]}" >&2; return 1; }
}

n_vm_e2e_stop_command() {
	declare -f n_vm_e2e_guest_pids n_vm_e2e_stop_guest
	printf 'n_vm_e2e_stop_guest %q' "${E2E_GUEST_STOP_GRACE_SEC:-5}"
	if (($#)); then printf ' %q' "$@"; fi
	printf '\n'
}

n_vm_e2e_stop_guests_and_check_ports() {
	local node command ports="28898 28899 28900 28901 28902 28903"
	command="$(n_vm_e2e_stop_command) || exit 1"
	command+=$'\n'"for port in ${ports}; do
		listeners=\$(ss -Hltn \"sport = :\$port\") || exit 1
		if [[ -n \$listeners ]]; then echo GUEST_PORT_BUSY port=\$port >&2; exit 1; fi
	done"
	local rc=0
	for ((node=0; node<$1; ++node)); do
		ssh -n -p "$(($2 + node))" "${SSH_OPTS[@]}" root@localhost "$command" || rc=1
	done
	return "$rc"
}

n_vm_e2e_dump_guest() {
	local port=$1 binary=$2
	ssh -n -p "$port" "${SSH_OPTS[@]}" root@localhost "
		$(declare -f n_vm_e2e_guest_pids)
		mapfile -t pids < <(n_vm_e2e_guest_pids $(printf '%q' "$binary"))
		((\${#pids[@]})) || { echo NO_PROCESS $binary; exit 0; }
		command -v gdb >/dev/null || { echo NO_GDB_ON_VM; exit 0; }
		for pid in \"\${pids[@]}\"; do
			timeout --kill-after=5s 30s gdb -q -batch -p \"\$pid\" \
				-ex 'set confirm off' -ex 'set pagination off' -ex 'info threads' \
				-ex 'thread apply all bt' -ex detach
		done"
}

n_vm_e2e_remote_root() {
	printf '%s' "${CXLKV_VM_PROJECT_ROOT:-${ROOT:-$PROJECT_ROOT}}"
}

n_vm_e2e_remap_path_for_remote() {
	local path="$1"
	local root="${ROOT:-${REPO_ROOT:-$PROJECT_ROOT}}"
	local remote_root
	remote_root="$(n_vm_e2e_remote_root)"
	if [[ "$path" == "$root"/* ]]; then
		printf '%s/%s' "$remote_root" "${path#"$root"/}"
	else
		printf '%s' "$path"
	fi
}

n_vm_e2e_remote_experiment_config_path() {
	local root="${ROOT:-$PROJECT_ROOT}"
	local remote_root
	local config_path="${CXLKV_EXPERIMENT_CONFIG_JSONC:-}"
	config_path=$(python3 "$INFRA_ROOT/xz_scripts/fish_utils/experiment_config_get.py" --path "$config_path") || return 2
	remote_root="$(n_vm_e2e_remote_root)"
	if [[ "$config_path" != "$root"/* ]]; then
		echo "experiment config outside project root: $config_path" >&2
		return 2
	fi
	printf '%s/%s' "$remote_root" "${config_path#"$root"/}"
}

N_VM_BENCH_ENV=(
	TIGON_MODE
	TIGON_OWNER_LOCAL_READ
	CXL_KV_BENCH_KEY_BYTES
	CXL_KV_BENCH_VALUE_BYTES
	CXLKV_E2E_LATENCY_CANARY_TOTAL_KEYS
	CXLKV_E2E_KV_BENCH_LATENCY_HIST
	CXLKV_E2E_KV_BENCH_KEY_BYTES
	CXLKV_E2E_KV_BENCH_VALUE_BYTES
	CXL_KV_BENCH_LATENCY_HIST
	CXLKV_E2E_TRACE_LATENCY_HIST
)

N_VM_E2E_TRACE_OPTIONAL_ENV=(
	"${N_VM_BENCH_ENV[@]}"
	CXLKV_E2E_TRACE_LD_PRELOAD
	CXLKV_E2E_TRACE_GDB_NODE
)

n_vm_e2e_fill_ssh_opts() {
	local control_path="$1"
	local persist="$2"
	local connect_timeout="$3"
	local alive_interval="$4"
	local alive_count="$5"
	local log_level="${6:-}"
	SSH_OPTS=(
		-o BatchMode=yes
		-o ConnectTimeout="$connect_timeout"
		-o ConnectionAttempts=1
		-o ServerAliveInterval="$alive_interval"
		-o ServerAliveCountMax="$alive_count"
		-o StrictHostKeyChecking=no
		-o UserKnownHostsFile=/dev/null
	)
	if [[ -n "$control_path" ]]; then
		SSH_OPTS+=(
			-o ControlMaster=auto
			-o ControlPath="$control_path"
		)
		if [[ -n "$persist" ]]; then
			SSH_OPTS+=(-o ControlPersist="$persist")
		fi
	fi
	if [[ -n "$log_level" ]]; then
		SSH_OPTS+=(-o "LogLevel=$log_level")
	fi
}

n_vm_e2e_prepare_ssh() {
	local persist="${1:-${CXLKV_N_VM_E2E_SSH_CONTROL_PERSIST:-600}}"
	local control_path="${CXLKV_N_VM_E2E_SSH_CONTROL_PATH:-}"
	if [[ -n "$control_path" ]]; then
		local control_dir
		control_dir="$(dirname "$control_path")"
		mkdir -p "$control_dir"
		chmod 700 "$control_dir" 2>/dev/null || true
		CXLKV_N_VM_E2E_SSH_CONTROL_DIR="$control_dir"
	fi
	n_vm_e2e_fill_ssh_opts "$control_path" "$persist" 5 5 2
}

n_vm_e2e_ssh_rsh() {
	local port="$1"
	printf '%q ' ssh "${SSH_OPTS[@]}" -p "$port"
}

n_vm_e2e_trace_rsync() {
	timeout --foreground --kill-after=10s 300s rsync "$@"
}

n_vm_e2e_close_ssh_masters() {
	local node port
	local vm_count="${1:-${VM_COUNT:-0}}"
	local base_port="${2:-${VM_SSH_BASE_PORT:-0}}"
	for ((node = 0; node < vm_count; ++node)); do
		port=$((base_port + node))
		ssh -p "$port" "${SSH_OPTS[@]}" -O exit root@localhost >/dev/null 2>&1 || true
	done
	if [[ -n "${CXLKV_N_VM_E2E_SSH_CONTROL_DIR:-}" ]]; then
		find -P "$CXLKV_N_VM_E2E_SSH_CONTROL_DIR" -maxdepth 1 -type s -delete 2>/dev/null || true
	fi
}

n_vm_e2e_trace_remote_env() {
	local node="$1"
	local quoted_trace_config quoted_exp_config
	local remote_exp_config remote_trace_config
	remote_trace_config="$(n_vm_e2e_remap_path_for_remote "$CXLKV_E2E_TRACE_CONFIG_JSONC")"
	printf -v quoted_trace_config '%q' "$remote_trace_config"
	remote_exp_config="$(n_vm_e2e_remote_experiment_config_path)"
	printf -v quoted_exp_config '%q' "$remote_exp_config"
	local optional_env="" name quoted_optional
	for name in "${N_VM_E2E_TRACE_OPTIONAL_ENV[@]}"; do
		if [[ -n "${!name:-}" ]]; then
			printf -v quoted_optional '%q' "${!name}"
			optional_env+=" ${name}=${quoted_optional}"
		fi
	done
	n_vm_fixed_latency_env
    printf 'CXLKV_N_VM_E2E_RUN_TOKEN=%q LD_LIBRARY_PATH=%q:${LD_LIBRARY_PATH:-}%s CXLKV_NODE_ID=%q CXLKV_E2E_TRACE_PHASE=%q CXLKV_E2E_TRACE_CONFIG_JSONC=%s CXLKV_EXPERIMENT_CONFIG_JSONC=%s' \
		"$RUN_ID" "${REMOTE_ROOT}/${BUILD_BIN_REL}" "$optional_env" \
		"$node" "$CXLKV_E2E_TRACE_PHASE" \
		"$quoted_trace_config" "$quoted_exp_config"
}

n_vm_e2e_should_probe_ssh() {
	[[ "${CXLKV_N_VM_E2E_SKIP_SSH_PROBE:-0}" != "1" ]]
}

n_vm_e2e_ssh_cd_exec() {
	local ssh_port="$1"
	shift
	local remote_root
	local quoted_root
	local remote_env="" name quoted
	for name in "${N_VM_BENCH_ENV[@]}"; do
		if [[ -n ${!name:-} ]]; then
			printf -v quoted '%q' "${!name}"
			remote_env+="$name=$quoted "
		fi
	done
	remote_root="$(n_vm_e2e_remote_root)"
	printf -v quoted_root '%q' "$remote_root"
	if [[ -n "${CXLKV_E2E_TRACE_CONFIG_JSONC:-}" ]]; then
		local quoted_trace_config remote_trace_config
		remote_trace_config="$(n_vm_e2e_remap_path_for_remote "$CXLKV_E2E_TRACE_CONFIG_JSONC")"
		printf -v quoted_trace_config '%q' "$remote_trace_config"
		remote_env+="CXLKV_E2E_TRACE_CONFIG_JSONC=${quoted_trace_config} "
	fi
	if [[ -n "${CXLKV_VM_LD_LIBRARY_PATH:-}" ]]; then
		local quoted_vm_ld_library_path
		printf -v quoted_vm_ld_library_path '%q' "$CXLKV_VM_LD_LIBRARY_PATH"
		remote_env+="LD_LIBRARY_PATH=${quoted_vm_ld_library_path} "
	fi
	local remote_experiment_config
	local quoted_experiment_config
	if ! remote_experiment_config="$(n_vm_e2e_remote_experiment_config_path)"; then
		return 2
	fi
	printf -v quoted_experiment_config '%q' "$remote_experiment_config"
	remote_env+="CXLKV_EXPERIMENT_CONFIG_JSONC=${quoted_experiment_config} "
	if [[ -n "${CXLKV_E2E_KV_BENCH_TOTAL_KEYS:-}" ]]; then
		local quoted_e2e_kv_bench_total_keys
		printf -v quoted_e2e_kv_bench_total_keys '%q' "$CXLKV_E2E_KV_BENCH_TOTAL_KEYS"
		remote_env+="CXLKV_E2E_KV_BENCH_TOTAL_KEYS=${quoted_e2e_kv_bench_total_keys} "
	fi
	if [[ -n "${CXLKV_E2E_KV_BENCH_UPDATE:-}" ]]; then
		local quoted_e2e_kv_bench_update
		printf -v quoted_e2e_kv_bench_update '%q' "$CXLKV_E2E_KV_BENCH_UPDATE"
		remote_env+="CXLKV_E2E_KV_BENCH_UPDATE=${quoted_e2e_kv_bench_update} "
	fi
	if [[ -n "${CXLKV_E2E_KV_BENCH_WORKLOAD:-}" ]]; then
		local quoted_e2e_kv_bench_workload
		printf -v quoted_e2e_kv_bench_workload '%q' "$CXLKV_E2E_KV_BENCH_WORKLOAD"
		remote_env+="CXLKV_E2E_KV_BENCH_WORKLOAD=${quoted_e2e_kv_bench_workload} "
	fi
	local command_line=""
	local quoted_arg
	local command_args=()
	while (($# > 0)); do
		case "$1" in
		[A-Za-z_][A-Za-z0-9_]*=*)
			local quoted_env_assignment
			printf -v quoted_env_assignment '%q' "$1"
			remote_env+="${quoted_env_assignment} "
			shift
			;;
		*)
			command_args=("$@")
			break
			;;
		esac
	done
	if ((${#command_args[@]} == 0)); then
		echo "n_vm_ssh_e2e: missing remote command" >&2
		return 2
	fi
	for quoted_arg in "${command_args[@]}"; do
		printf -v quoted_arg '%q' "$quoted_arg"
		if [[ -n "$command_line" ]]; then
			command_line+=" "
		fi
		command_line+="$quoted_arg"
	done
	n_vm_e2e_run_recorded_host_ssh ssh -p "$ssh_port" "${SSH_OPTS[@]}" root@localhost \
		"cd ${quoted_root} && $(n_vm_fixed_latency_env)${remote_env}env ${command_line}"
}

n_vm_e2e_run_recorded_host_ssh() {
	if [[ -z "${CXLKV_N_VM_E2E_HOST_SSH_LAUNCHER_DIR:-}" ]]; then
		"$@"
		return $?
	fi
	mkdir -p "$CXLKV_N_VM_E2E_HOST_SSH_LAUNCHER_DIR"
	"$@" <&0 &
	local ssh_pid=$!
	local rec="$CXLKV_N_VM_E2E_HOST_SSH_LAUNCHER_DIR/${ssh_pid}.cmdline"
	printf '%s\0' "$@" >"$rec"
	local rc=0
	wait "$ssh_pid" || rc=$?
	rm -f "$rec"
	return "$rc"
}

n_vm_e2e_host_ssh_cmdline_matches() {
	local rec=$1 pid=$2
	[[ -r "/proc/${pid}/cmdline" ]] || return 1
	[[ -s $rec ]] && cmp -- "/proc/$pid/cmdline" "$rec" >/dev/null 2>&1
}

n_vm_e2e_kill_recorded_host_ssh_launchers() {
	local dir="${CXLKV_N_VM_E2E_HOST_SSH_LAUNCHER_DIR:-}"
	[[ -n "$dir" && -d "$dir" ]] || return 0
	local rec pid
	shopt -s nullglob
	for rec in "$dir"/*.cmdline; do
		pid="${rec##*/}"
		pid="${pid%.cmdline}"
		if [[ ! "$pid" =~ ^[1-9][0-9]*$ ]]; then
			rm -f "$rec"
			continue
		fi
		if n_vm_e2e_host_ssh_cmdline_matches "$rec" "$pid"; then
			kill -TERM "$pid" 2>/dev/null || true
			sleep 0.05
			if n_vm_e2e_host_ssh_cmdline_matches "$rec" "$pid"; then
				kill -KILL "$pid" 2>/dev/null || true
			fi
		fi
		rm -f "$rec"
	done
	shopt -u nullglob
}

node0_colorize_for_tty() {
	if [[ -t 1 ]]; then
		sed $'s/^/\033[34m/;s/$/\033[0m/'
	else
		cat
	fi
}

tee_node_log_and_colorize() {
	local log_file="$1"
	tee "$log_file" | node0_colorize_for_tty
}

n_vm_e2e_normalize_passed_rc() {
	local rc="$1"
	local log_file="$2"
	local pass_marker="$3"
	local node_label="$4"
	local tag="${5:-n_vm_ssh_e2e}"
	if [[ "$rc" -ne 0 ]] && grep -Fq "$pass_marker" "$log_file"; then
		echo "$tag: $node_label ssh returned $rc after pass marker; treating as success" >&2
		return 0
	fi
	return "$rc"
}

n_vm_e2e_experiment_config_path() {
	local root="${ROOT:-$PROJECT_ROOT}"
	python3 "$INFRA_ROOT/xz_scripts/fish_utils/experiment_config_get.py" --path "${CXLKV_EXPERIMENT_CONFIG_JSONC:-}"
}

n_vm_e2e_config_get() {
	local key="$1"
	local root="${ROOT:-$PROJECT_ROOT}"
	local cfg
	cfg="$(n_vm_e2e_experiment_config_path)" || return 2
	python3 "$INFRA_ROOT/xz_scripts/fish_utils/experiment_config_get.py" "$cfg" "$key"
}

n_vm_e2e_vm_count() {
	n_vm_e2e_config_get vm.count
}

n_vm_e2e_ssh_base_port() {
	n_vm_e2e_config_get vm.ssh_base_port
}

n_vm_e2e_reset_pool_regions() {
	local device hw_off hw_sz sw_off sw_sz extra_swcc

	device="$(n_vm_e2e_config_get shared_memory.device_path)" || return 2
	extra_swcc="$(n_vm_e2e_config_get shared_memory.extra_swcc_size_mb)" || return 2
	[[ $extra_swcc == 0 ]] || return 2
	hw_off=0
	hw_sz="$(n_vm_e2e_config_get shared_memory.hwcc_size_mb)" || return 2
	sw_off=$hw_sz
	sw_sz="$(n_vm_e2e_config_get shared_memory.swcc_size_mb)" || return 2
	"$@" "./$BUILD_BIN_REL/cxl_pool_initer" -d "$device" -o "${hw_off}M" -s "${hw_sz}M" || return $?
	"$@" "./$BUILD_BIN_REL/cxl_pool_initer" -d "$device" -o "${sw_off}M" -s "${sw_sz}M"
}

n_vm_e2e_pool_region_command() {
	printf ' &&'
	printf ' %q' "$@"
}

n_vm_e2e_reset_pool_ssh() {
	local root regions
	printf -v root '%q' "$REMOTE_ROOT"
	regions="$(n_vm_e2e_reset_pool_regions n_vm_e2e_pool_region_command)" || return $?
	"$@" root@localhost "cd $root$regions"
}

n_vm_e2e_try_fast_reset_shared_mem_backing() {
	if [[ "${CXLKV_N_VM_E2E_FAST_POOL_RESET:-1}" != "1" ]]; then
		return 1
	fi
	command -v fallocate >/dev/null 2>&1 || return 1
	command -v findmnt >/dev/null 2>&1 || return 1
	command -v realpath >/dev/null 2>&1 || return 1

	local size_mb backing backing_real
	local expected_size actual_size fs_type start_ns end_ns elapsed_ms
	size_mb="$(n_vm_e2e_config_get shared_memory.size_mb)" || return 1
	backing="$(n_vm_e2e_config_get shared_memory.backing_path)" || return 1
	if ! [[ "$size_mb" =~ ^[1-9][0-9]*$ ]] || [[ "$backing" != /* ]]; then
		return 1
	fi
	backing_real="$(realpath "$backing")" || return 1
	if [[ ! -f "$backing_real" || -L "$backing_real" ]]; then
		echo "fast shared-memory reset requires a regular backing file: $backing_real" >&2
		return 1
	fi

	expected_size=$((size_mb * 1024 * 1024))
	actual_size="$(stat -c '%s' "$backing_real")" || return 1
	if [[ "$actual_size" != "$expected_size" ]]; then
		echo "fast shared-memory reset backing size mismatch: backing=$backing_real expected=$expected_size actual=$actual_size" >&2
		return 1
	fi
	fs_type="$(findmnt -n -o FSTYPE -T "$backing_real")" || return 1
	if [[ "$fs_type" != "tmpfs" ]]; then
		echo "fast shared-memory reset backing is not tmpfs: backing=$backing_real filesystem=$fs_type" >&2
		return 1
	fi

	start_ns="$(python3 -c 'import time; print(time.monotonic_ns())')"
	if ! fallocate --punch-hole --keep-size --offset 0 \
		--length "$expected_size" "$backing_real"; then
		echo "fast shared-memory reset failed; falling back to cxl_pool_initer" >&2
		return 1
	fi
	actual_size="$(stat -c '%s' "$backing_real")" || return 1
	if [[ "$actual_size" != "$expected_size" ]]; then
		echo "fast shared-memory reset changed backing size unexpectedly" >&2
		return 1
	fi
	end_ns="$(python3 -c 'import time; print(time.monotonic_ns())')"
	elapsed_ms=$(((end_ns - start_ns) / 1000000))
	echo "fast shared-memory reset: backing=${backing_real} bytes=${expected_size} elapsed_ms=${elapsed_ms}"
	return 0
}

n_vm_e2e_now_ms() { python3 -c 'import time; print(time.monotonic_ns() // 1_000_000)'; }

n_vm_e2e_prepare_round() {
	local suite=$1 round=$2 count=$3 base_port=$4 started ended rc=0 node
	local BUILD_BIN_REL
	BUILD_BIN_REL=$(n_vm_e2e_build_bin_rel) || return 2
	n_vm_e2e_prepare_ssh
	for ((node=0; node<count; ++node)); do
		: >"$CXLKV_N_VM_E2E_LOG_DIR/e2e_${suite}_node$node.log"
	done
	n_vm_e2e_stop_guests_and_check_ports "$count" "$base_port" || return 1
	started=$(n_vm_e2e_now_ms) || return $?
	n_vm_e2e_try_fast_reset_shared_mem_backing ||
		n_vm_e2e_reset_pool_regions n_vm_e2e_ssh_cd_exec "$base_port" </dev/null || rc=$?
	ended=$(n_vm_e2e_now_ms) || return $?
	local status=success
	if ((rc)); then status=failed; fi
	printf '{"kind":"pool_reset","owner":"round-runner","round":%d,"count":%d,"elapsed_ms":%d,"status":"%s"}\n' \
		"$round" "$((rc == 0))" "$((ended - started))" "$status" >>"$CXLKV_N_VM_E2E_ACTUAL_EVENTS"
	return "$rc"
}

n_vm_e2e_round_timings() {
	local round=$1
	shift
	awk -v round="$round" '
	/E2E_(KV_BENCH|LATENCY_CANARY)_PHASE_TIME_US/ {
		phase = "stress"; duration = node = ""
		for (i=1; i<=NF; i++) {
			if ($i ~ /^phase=/) phase = substr($i, 7)
			if ($i ~ /^node=/) node = substr($i, 6) + 0
			if ($i ~ /^duration_us=/) duration = substr($i, 13) + 0
		}
		if (duration == "" || node == "") next
		printf "run=%d phase=%s node=%d duration_us=%d\n", round, phase, node, duration
		if (!(phase in maximum) || duration > maximum[phase]) maximum[phase] = duration
	}
	END {
		for (phase in maximum) printf "run=%d %s_max_us=%d\n", round, phase, maximum[phase]
	}' "$@"
}

n_vm_e2e_warm_binaries() {
	local vm_count="$1" base_port="$2" build_bin_rel="$3" leader_bin="$4" follower_bin="$5"
	local warm_pids=() node_id port bin remote_root
	remote_root="$(n_vm_e2e_remote_root)"
	for node_id in $(seq 0 $((vm_count - 1))); do
		port=$((base_port + node_id))
		if ((node_id == 0)); then bin="$leader_bin"; else bin="$follower_bin"; fi
		ssh -n -p "$port" "${SSH_OPTS[@]}" root@localhost \
			"cd $(printf '%q' "$remote_root") && b=$(printf '%q' "./${build_bin_rel}/${bin}") && cat \"\$b\" >/dev/null && ldd \"\$b\" | awk '\$2==\"=>\" && \$3 ~ /^\\// {print \$3}' | xargs -r cat >/dev/null" &
		warm_pids+=("$!")
	done
	local warm_fail=0 warm_pid
	for warm_pid in "${warm_pids[@]}"; do
		wait "$warm_pid" || warm_fail=1
	done
	return "$warm_fail"
}

n_vm_e2e_check_support() {
	local log unsupported=0
	for log in "$@"; do
		if grep -q '^not support:' "$log"; then
			unsupported=$((unsupported + 1))
			if grep -Eq 'passed[.]|E2E_SYSTEM_STATS |E2E_BARRIER_TIME_US .*role=leader|E2E_TRACE_PHASE_BEGIN' "$log"; then
				echo "conflicting not support markers: $log" >&2
				return 1
			fi
		fi
	done
	if ((unsupported == $#)); then
		echo NOT_SUPPORT
	elif ((unsupported)); then
		echo "partial not support: $unsupported/$#" >&2
		return 1
	fi
}

n_vm_e2e_run_suite() (
	local suite_name=${E2E_SUITE_ID:-} preset=dev
	suite_name=${suite_name#e2e_}
	while (($#)); do
		(($# >= 2)) || exit 2
		case "$1" in
			--preset) preset=$2 ;;
			--suite) suite_name=$2 ;;
			*) exit 2 ;;
		esac
		shift 2
	done
	n_vm_e2e_parse_preset_args --preset "$preset" || exit $?
	ROOT="$PROJECT_ROOT"
	cd "$ROOT" || exit 2
	local suite_id="e2e_$suite_name"
	if [[ $suite_name == latency_canary ]]; then
		[[ $preset != bench && $preset != bench-prof ]] || exit 2
		unset CXLKV_E2E_KV_BENCH_UPDATE CXLKV_E2E_KV_BENCH_WORKLOAD
		if [[ -n ${CXLKV_E2E_LATENCY_CANARY_TOTAL_KEYS:-} ]]; then
			export CXLKV_E2E_KV_BENCH_TOTAL_KEYS=$CXLKV_E2E_LATENCY_CANARY_TOTAL_KEYS
		fi
	fi
	local leader_bin follower_bin names
	names=$(project_participants "$suite_name") || exit 2
	read -r leader_bin follower_bin <<<"$names"
	local tag="${suite_id}_ssh"
	local log_dir="${CXLKV_N_VM_E2E_LOG_DIR:-$PROJECT_ROOT/.cxlkv/tmp}"
	local vm_count base_port
	base_port="$(n_vm_e2e_ssh_base_port)" || exit 2
	vm_count="$(n_vm_e2e_vm_count)"
	if ! [[ "$vm_count" =~ ^[0-9]+$ ]] || ((vm_count < 2)); then
		echo "$tag: invalid vm.count=$vm_count" >&2
		exit 2
	fi

	local build_bin_rel stop_command
	build_bin_rel="$(n_vm_e2e_build_bin_rel)" || exit $?
	stop_command="$(n_vm_e2e_stop_command "$leader_bin" "$follower_bin")"

	n_vm_e2e_prepare_ssh

	die_msg() {
		echo "$tag: $*" >&2
		exit 1
	}

	ssh_ok() {
		local port="$1"
		ssh -p "$port" "${SSH_OPTS[@]}" root@localhost "true" >/dev/null 2>&1
	}

	if n_vm_e2e_should_probe_ssh; then
		local node_id
		for node_id in $(seq 0 $((vm_count - 1))); do
			local port
			port=$((base_port + node_id))
			if ! ssh_ok "$port"; then
				echo "$tag: SKIP - ssh -p $port unavailable for node${node_id}" >&2
				exit 77
			fi
		done
	fi
	mkdir -p "$log_dir"

	local clear_caches_script="${CXLKV_N_VM_E2E_CLEAR_CACHES_SCRIPT:-$INFRA_ROOT/scripts/clear_server_caches.sh}"
	if [[ "${CXLKV_N_VM_E2E_CLEAR_CACHES:-1}" == "1" ]]; then
		[[ -x "$clear_caches_script" ]] || die_msg "missing executable cache clear script: $clear_caches_script"
		local clear_args=(--cpu-workers "${CXLKV_N_VM_E2E_CLEAR_CPU_WORKERS:-4}" --cpu-sweep-mb "${CXLKV_N_VM_E2E_CLEAR_CPU_SWEEP_MB:-64}")
		if [[ "$suite_name" == "kv_bench" ]]; then
			echo "$tag: clear host and VM page caches: $clear_caches_script --all --page-cache-only" >&2
			(cd "$ROOT" && "$clear_caches_script" --all --page-cache-only) ||
				die_msg "page cache clear failed"
			n_vm_e2e_warm_binaries "$vm_count" "$base_port" "$build_bin_rel" "$leader_bin" "$follower_bin" ||
				die_msg "reading suite binary into guest page cache failed"
			echo "$tag: sweep CPU caches: $clear_caches_script --all --cpu-cache-only" >&2
			(cd "$ROOT" && "$clear_caches_script" --all --cpu-cache-only "${clear_args[@]}") ||
				die_msg "CPU cache sweep failed"
		else
			echo "$tag: sweep host CPU caches and clear VM caches before launching suite: $clear_caches_script --local --cpu-cache-only; --vms" >&2
			(cd "$ROOT" && "$clear_caches_script" --local --cpu-cache-only "${clear_args[@]}" && "$clear_caches_script" --vms "${clear_args[@]}") ||
				die_msg "cache clear failed"
		fi
	else
		echo "$tag: CXLKV_N_VM_E2E_CLEAR_CACHES=0 - skip host/VM cache clear" >&2
	fi

	local logs=()
	local bins=()
	local pass_markers=()

	for node_id in $(seq 0 $((vm_count - 1))); do
		local log="$log_dir/${suite_id}_node${node_id}.log"
		local bin="$follower_bin"
		local pass_marker="${follower_bin}[node${node_id}]: passed."
		if ((node_id == 0)); then
			bin="$leader_bin"
			pass_marker="${leader_bin}: passed."
		fi
		: >"$log"
		logs[$node_id]="$log"
		bins[$node_id]="$bin"
		pass_markers[$node_id]="$pass_marker"
		echo "$tag: node${node_id} log -> $log" >&2
	done

	run_nodes() {
		local node_id port logger rc
		local -a engine_args=("--tigon_mode=${TIGON_MODE:-original}")
		if [[ $suite_name == kv_bench && ${TIGON_OWNER_LOCAL_READ:-0} == 1 ]]; then
			engine_args+=(--owner-local-read)
		fi
		for ((node_id=0; node_id<vm_count; ++node_id)); do
			port=$((base_port + node_id))
			echo "$tag: background node${node_id} ${bins[$node_id]} ..." >&2
			(
				logger=tee
				if ((node_id == 0)); then logger=tee_node_log_and_colorize; fi
				rc=0
				n_vm_e2e_ssh_cd_exec "$port" "CXLKV_NODE_ID=${node_id}" "./${build_bin_rel}/${bins[$node_id]}" "${engine_args[@]}" 2>&1 |
					"$logger" "${logs[$node_id]}" >&"$log_fd" || rc=$?
				printf '%d %d\n' "$node_id" "$rc"
			) &
		done
		wait
	}

	check_nodes() {
		local remaining node_id port rc
		for ((remaining=vm_count; remaining>0; --remaining)); do
			read -r node_id rc || die_msg "missing SSH status"
			if [[ $rc == 0 ]] && grep -q '^not support:' "${logs[$node_id]}"; then
				continue
			fi
			if ! n_vm_e2e_normalize_passed_rc "$rc" "${logs[$node_id]}" "${pass_markers[$node_id]}" "node$node_id" "$tag" ||
				! grep -Fq "${pass_markers[$node_id]}" "${logs[$node_id]}"; then
				echo "$tag: node$node_id failed ${bins[$node_id]}=$rc" >&2
				n_vm_e2e_kill_recorded_host_ssh_launchers
				for ((node_id=0; node_id<vm_count; ++node_id)); do
					port=$((base_port + node_id))
					ssh -n -p "$port" "${SSH_OPTS[@]}" root@localhost "$stop_command" || true
				done
				die_msg "failed suite ${suite_id}"
			fi
		done
	}

	local log_fd
	exec {log_fd}>&1
	set -o pipefail
	run_nodes | check_nodes || exit $?

	n_vm_e2e_check_support "${logs[@]}" || exit 1
	if grep -q '^not support:' "${logs[0]}"; then exit 0; fi
	echo "$tag: success vm_count=$vm_count suite=$suite_name" >&2
	exit 0
)
