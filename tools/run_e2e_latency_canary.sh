#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="${CXLKV_PROJECT_ROOT:-$(cd "${SCRIPT_DIR}/.." && pwd)}"

cd "$REPO_ROOT"
source "$REPO_ROOT/scripts/e2e/harness_common.sh"

SWCC_OVERRIDES=()
SWCC_NS="${CXLKV_E2E_LATENCY_CANARY_SWCC_NS:-100}"
HWCC_NS="${CXLKV_E2E_LATENCY_CANARY_HWCC_NS:-200}"
CACHE_LINE_BYTES="${CXLKV_E2E_LATENCY_CANARY_CACHE_LINE_BYTES:-64}"
ROUNDS="${CXLKV_E2E_LATENCY_CANARY_ROUNDS:-1}"
KEEP_TEMP=0
DRY_RUN=0
ssh_control_path=""
CANARY_DIR=""
STAGED_CONFIG=""
LOCK_ACQUIRED=0

usage() {
	cat <<'USAGE'
Usage: tools/run_e2e_latency_canary.sh [options]

Runs e2e_latency_canary with a temporary fixed-latency JSONC staged and
verified on each VM by the E2E harness.

Options:
  --swcc-ns N             SWCC ns per line (must be > 0). Default: 100.
  --swcc-write-ns N       Nonnegative SWCC write ns per line (default: read).
  --swcc-nt-write-ns N    Nonnegative SWCC NT write ns per line (default: read).
  --swcc-flush-ns N       Nonnegative SWCC flush ns per line (default: 0).
  --hwcc-ns N             HWCC ns per line (must be > 0). Default: 200.
  --cache-line-bytes N    Cache line size (power of two). Default: 64.
  --rounds N              e2e_latency_canary rounds (<= 5). Default: 1.
  --tigon-mode MODE       original or prism
  --dry-run               Print the exact binary, config, hashes and commands
                          that would run, without launching anything.
  --keep                  Do not delete the temporary configs after the run.
  -h, --help              Show this help.
USAGE
}

is_positive_int() {
	[[ "${1:-}" =~ ^[1-9][0-9]*$ ]]
}

while [[ $# -gt 0 ]]; do
	case "$1" in
	--tigon-mode) harness_need_value "$@"; export TIGON_MODE=$2; shift 2 ;;
	--swcc-ns)
		SWCC_NS="$2"
		shift 2
		;;
	--swcc-write-ns | --swcc-nt-write-ns | --swcc-flush-ns)
		SWCC_OVERRIDES+=("$1" "${2:?missing SWCC rate}")
		shift 2
		;;
	--hwcc-ns)
		HWCC_NS="$2"
		shift 2
		;;
	--cache-line-bytes)
		CACHE_LINE_BYTES="$2"
		shift 2
		;;
	--rounds)
		ROUNDS="$2"
		shift 2
		;;
	--dry-run)
		DRY_RUN=1
		shift
		;;
	--keep)
		KEEP_TEMP=1
		shift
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
harness_validate_mode

if ! is_positive_int "$SWCC_NS" || ! is_positive_int "$HWCC_NS"; then
	echo "--swcc-ns and --hwcc-ns must be positive integers" >&2
	exit 2
fi
if ! is_positive_int "$CACHE_LINE_BYTES"; then
	echo "--cache-line-bytes must be a positive integer" >&2
	exit 2
fi
if ((CACHE_LINE_BYTES & (CACHE_LINE_BYTES - 1))); then
	echo "--cache-line-bytes must be a power of two" >&2
	exit 2
fi
if ! is_positive_int "$ROUNDS" || ((ROUNDS > 5)); then
	echo "--rounds must be an integer between 1 and 5" >&2
	exit 2
fi

finish_canary() {
	local rc=$?
	trap - EXIT
	harness_cleanup || true
	if ((KEEP_TEMP)); then
		echo "latency-canary: keeping temporary files in $CANARY_DIR" >&2
	elif [[ -n "$CANARY_DIR" ]]; then
		python3 -B - "$CANARY_DIR" "$STAGED_CONFIG" "$PROJECT_ROOT" "${fixed_latency_sha256:-}" <<'PY' || rc=1
import shutil
import sys
from pathlib import Path

directory, staged, root, digest = sys.argv[1:]
try:
    if staged and Path(staged) == Path(root) / ".cxlkv/e2e/fixed_latency" / f"{digest}.jsonc":
        Path(staged).unlink(missing_ok=True)
finally:
    shutil.rmtree(directory)
PY
	fi
	if ((LOCK_ACQUIRED)); then shared_vm_lock_release; fi
	exit "$rc"
}

harness_resolve_experiment_config "${CXLKV_EXPERIMENT_CONFIG_JSONC:-}"
harness_prepare_scope
trap finish_canary EXIT
harness_select_vm_config "" ""
foreground_workers=$(harness_foreground_count "$config")
export CXLKV_EXPERIMENT_CONFIG_JSONC="$config"
harness_load_vm_layout "$config" 0
if [[ -z "${CXLKV_E2E_LATENCY_CANARY_TOTAL_KEYS:-}" ]]; then
	CXLKV_E2E_LATENCY_CANARY_TOTAL_KEYS="$(harness_config_get "$config" tests.e2e_latency_canary)"
fi
export CXLKV_E2E_LATENCY_CANARY_TOTAL_KEYS
VM_COUNT=$vm_count
VM_SSH_BASE_PORT=$base_port
preflight_args=()
if ((DRY_RUN)); then
	preflight_args+=(--dry-run)
else
	harness_acquire_lock "$PROJECT_ID" "$config" "$vm_count" "$base_port" "$runtime" \
		"latency-canary-$$" "$storage" "$backing" "$reuse_lock"
	LOCK_ACQUIRED=$((1 - reuse_lock))
	shared_vm_resources_validate "$storage" "$backing" "$base_port" "$vm_count" 1 "$config"
fi
minimum_swcc_mb=$(harness_min_swcc_mb latency_canary "$CXLKV_E2E_LATENCY_CANARY_TOTAL_KEYS")
harness_preflight pre-run "$minimum_swcc_mb" "${preflight_args[@]}"
if [[ $CXL_SWCC_TRIM_STATUS == NOT_SUPPORT ]]; then exit 0; fi

CANARY_DIR="$(mktemp -d /tmp/latency_canary.XXXXXXXX)"
TEMP_CONFIG="$CANARY_DIR/fixed_latency.jsonc"
python3 -B - "$TEMP_CONFIG" "$SWCC_NS" "$HWCC_NS" "$CACHE_LINE_BYTES" "${SWCC_OVERRIDES[@]}" <<'PY'
import json
import math
import sys
from pathlib import Path

fixed = {
    "cache_line_bytes": int(sys.argv[4]),
    "swcc_fixed_ns_per_line": int(sys.argv[2]),
    "hwcc_fixed_ns_per_line": int(sys.argv[3]),
}
for option, raw in zip(sys.argv[5::2], sys.argv[6::2]):
    try:
        rate = float(raw)
    except ValueError:
        raise SystemExit(f"{option} requires a nonnegative number")
    if not math.isfinite(rate) or rate < 0:
        raise SystemExit(f"{option} requires a finite nonnegative number")
    fixed[option[2:].replace("-", "_") + "_per_line"] = rate
cfg = {"hardware_simulation": {"fixed_latency": fixed}}
Path(sys.argv[1]).write_text(json.dumps(cfg, indent=2) + "\n")
PY
export CXL_FIXED_LATENCY_JSONC="$TEMP_CONFIG"
execute=0
harness_fixed_latency
if ((!DRY_RUN)); then
	if [[ ! -e "$fixed_latency_local_path" && ! -L "$fixed_latency_local_path" ]]; then
		STAGED_CONFIG="$fixed_latency_local_path"
	fi
	execute=1
	harness_fixed_latency
	bash "$REPO_ROOT/scripts/e2e/run_vm_e2e.sh" --execute --prepare-only --suite latency_canary
fi

export CXLKV_N_VM_E2E_BUILD_BIN_REL=build/dev/bin
BUILD_BIN_REL="$CXLKV_N_VM_E2E_BUILD_BIN_REL"
LEADER_BIN="vm0_e2e_latency_canary"
FOLLOWER_BIN="vm1_e2e_latency_canary"
BIN_DIR="$REPO_ROOT/$BUILD_BIN_REL"
POOL_BIN="$BIN_DIR/cxl_pool_initer"
CACHE="$REPO_ROOT/build/dev/CMakeCache.txt"
if ((!DRY_RUN)) && [[ "$(harness_cmake_cache_value "$CACHE" LATENCY_SIM_COMPILE_OFF)" != OFF ||
	! -x "$BIN_DIR/$LEADER_BIN" || ! -x "$BIN_DIR/$FOLLOWER_BIN" || ! -x "$POOL_BIN" ]]; then
	echo "latency-canary: requires build/dev with LATENCY_SIM_COMPILE_OFF=OFF and executable participants" >&2
	exit 1
fi
binary_hash() {
	if [[ -x "$1" ]]; then harness_hash_file "$1"; else echo unavailable; fi
}
LEADER_HASH="$(binary_hash "$BIN_DIR/$LEADER_BIN")"
FOLLOWER_HASH="$(binary_hash "$BIN_DIR/$FOLLOWER_BIN")"
POOL_HASH="$(binary_hash "$POOL_BIN")"
GIT_COMMIT="$(git rev-parse HEAD 2>/dev/null || echo nogit)"
GIT_SUBMODULE="$(git submodule status thirdparty_libs/latency_sim 2>/dev/null | awk '{print $1}' || echo nosub)"

cat <<EOF
latency-canary plan:
  git_commit=${GIT_COMMIT}
  latency_sim_gitlink=${GIT_SUBMODULE}
  build_preset=dev
  build_bin_rel=${BUILD_BIN_REL}
  leader_binary=${BIN_DIR}/${LEADER_BIN} sha256=${LEADER_HASH}
  follower_binary=${BIN_DIR}/${FOLLOWER_BIN} sha256=${FOLLOWER_HASH}
  pool_initer=${POOL_BIN} sha256=${POOL_HASH}
  temp_config=${TEMP_CONFIG} fixed_latency_sha256=${fixed_latency_sha256}
  swcc_read_ns=${SWCC_NS} hwcc_ns=${HWCC_NS} cache_line_bytes=${CACHE_LINE_BYTES}
  CXL_FIXED_LATENCY_REMOTE_PATH=${CXL_FIXED_LATENCY_REMOTE_PATH}
  rounds=${ROUNDS}
  prepare: CXL_FIXED_LATENCY_JSONC=${TEMP_CONFIG} bash scripts/e2e/run_vm_e2e.sh --execute --prepare-only --suite latency_canary
  command: CXLKV_E2E_LATENCY_CANARY_TOTAL_KEYS=${CXLKV_E2E_LATENCY_CANARY_TOTAL_KEYS} n_vm_e2e_run_suite --preset dev --suite latency_canary
EOF
if ((DRY_RUN)); then
	echo "latency-canary: --dry-run; nothing was launched"
	exit 0
fi

verify_canary_logs() {
	python3 -B - "$CXLKV_N_VM_E2E_LOG_DIR" "$VM_COUNT" "$SWCC_NS" "$HWCC_NS" <<'PY'
import sys
from decimal import Decimal, InvalidOperation
from pathlib import Path

log_dir = Path(sys.argv[1])
expected = (Decimal(sys.argv[3]), Decimal(sys.argv[4]))
for node in range(int(sys.argv[2])):
    path = log_dir / f"e2e_latency_canary_node{node}.log"
    marker = f"E2E_LATENCY_CANARY_FIXED_LATENCY_VERIFY node={node} configured=1 "
    verified = timed = False
    with path.open(errors="replace") as log:
        for line in log:
            if "E2E_LATENCY_CANARY_PHASE_TIME_US" in line:
                timed = True
            if marker not in line:
                continue
            tokens = line.split(marker, 1)[1].split()
            fields = dict(item.split("=", 1) for item in tokens if "=" in item)
            try:
                actual = (Decimal(fields["swcc_read_ns"]), Decimal(fields["hwcc_ns"]))
            except (KeyError, InvalidOperation):
                raise SystemExit(f"{path}: invalid fixed latency verification: {line.strip()}")
            if actual != expected:
                raise SystemExit(f"{path}: expected SWCC/HWCC {expected}, got {actual}")
            verified = True
    if not verified or not timed:
        raise SystemExit(f"{path}: missing canary evidence (verified={verified}, timed={timed})")
PY
}

ssh_control_path="$(harness_ssh_control_path "$CANARY_DIR/run" e2e_latency_canary "$LEADER_HASH")"
export CXLKV_N_VM_E2E_LOG_DIR="$CANARY_DIR/logs"
export CXLKV_N_VM_E2E_SSH_CONTROL_PATH="$ssh_control_path"
n_vm_e2e_prepare_ssh
for ((round = 1; round <= ROUNDS; ++round)); do
	echo "latency-canary: round ${round}/${ROUNDS}" >&2
	n_vm_e2e_stop_guests_and_check_ports "$VM_COUNT" "$VM_SSH_BASE_PORT" || exit 1
	n_vm_e2e_try_fast_reset_shared_mem_backing ||
		n_vm_e2e_reset_pool_ssh ssh -n -p "$VM_SSH_BASE_PORT" \
			-o BatchMode=yes -o StrictHostKeyChecking=no ||
		{
			echo "latency-canary: pool reset failed" >&2
			exit 1
		}
	rc=0
	n_vm_e2e_run_suite --preset dev --suite latency_canary || rc=$?
	verify_canary_logs || rc=1
	if [[ "$rc" -ne 0 ]]; then
		echo "latency-canary: round ${round} failed (rc=${rc})" >&2
		exit 1
	fi
	n_vm_e2e_round_timings "$round" "$CXLKV_N_VM_E2E_LOG_DIR"/e2e_latency_canary_node*.log
done

echo "latency-canary: passed rounds=${ROUNDS} config=${TEMP_CONFIG}"
