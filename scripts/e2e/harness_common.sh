#!/usr/bin/env bash
set -euo pipefail
_harness_script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$_harness_script_dir/n_vm_ssh_e2e_common.sh"
source "$INFRA_ROOT/scripts/e2e/shared_vm_lock.sh"

harness_require_positive() {
  [[ "$2" =~ ^[1-9][0-9]*$ ]] || {
    echo "$1 must be a positive integer" >&2
    return 2
  }
}

harness_foreground_count() {
  harness_config_get "$1" guest_cpu.foreground | python3 -c 'import json, sys; print(len(json.load(sys.stdin)))'
}

harness_not_supported() {
  echo "not support: $1"
  echo "status=NOT_SUPPORT"
  exit 0
}

harness_validate_mode() {
  [[ $TIGON_MODE == original || $TIGON_MODE == prism ]] || { echo "invalid --tigon-mode" >&2; return 2; }
}

harness_check_workers() {
  if (($1 > 16)); then harness_not_supported "hosts exceed MaxHosts"; fi
  if (($2 > 63)); then harness_not_supported "workers per host exceed 63"; fi
  if (($1 * $2 > 512)); then harness_not_supported "total workers exceed 512"; fi
}

harness_derive_config() {
  python3 "$_harness_script_dir/tigon_contract.py" derive "$1" "$HARNESS_DERIVED_DIR" "${2:-}" "${3:-}" "${4:-}" "${5:-}"
}

harness_select_vm_config() {
  local n=$1 w=$2
  if [[ -z $n ]]; then n=$(harness_config_get "$config" vm.count); fi
  if [[ -z $w ]]; then w=$(harness_foreground_count "$config"); fi
  harness_check_workers "$n" "$w"
  config=$(harness_derive_config "$config" "$n" "$w") || return 2
  export CXLKV_EXPERIMENT_CONFIG_JSONC="$config"
}

harness_sizes() {
  case $1 in
    trace)
      key_bytes=${CXL_KV_BENCH_KEY_BYTES:-32}
      value_bytes=${2:-${CXL_KV_BENCH_VALUE_BYTES:-${E2E_VALUE_SIZE_BYTES:-32}}}
      return ;;
    large) key_bytes=32 value_bytes=1000 ;;
    small|uniform|hotread|latency_canary) key_bytes=8 value_bytes=8 ;;
    *) echo "invalid workload: $1" >&2; return 2 ;;
  esac
  key_bytes=${CXL_KV_BENCH_KEY_BYTES:-${CXLKV_E2E_KV_BENCH_KEY_BYTES:-$key_bytes}}
  value_bytes=${2:-${CXL_KV_BENCH_VALUE_BYTES:-${CXLKV_E2E_KV_BENCH_VALUE_BYTES:-$value_bytes}}}
}

harness_min_swcc_mb() {
  local key_bytes value_bytes
  harness_sizes "$1" "${3:-}" || return 2
  local -a MIN_SWCC_MB_CMD=(python3 "$_harness_script_dir/tigon_contract.py" minimum
    "$1" "$2" "$value_bytes" "${4:-$key_bytes}" "${5:-$vm_count}" "${6:-$foreground_workers}")
  "${MIN_SWCC_MB_CMD[@]}"
}

harness_capacity_plan() {
  local minimum extra
  minimum=$(harness_min_swcc_mb "$@") || return 2
  extra=$(harness_config_get "$config" shared_memory.extra_swcc_size_mb) || return 2
  echo "tigon_mode=$TIGON_MODE extra_swcc_size_mb=$extra min_swcc_mb=$minimum"
}


harness_resolve_cli_path() {
  local root=$1 value=$2
  if [[ "$value" = /* ]]; then
    realpath -m -- "$value"
  else
    realpath -m -- "$root/$value"
  fi
}

HARNESS_REPO_ROOT="$PROJECT_ROOT"

harness_resolve_host_tool() {
  local bin=${!2:-}
  if [[ -n "$bin" ]]; then
    [[ -x "$bin" ]] || { echo "missing executable $1: $bin" >&2; return 125; }
    printf '%s\n' "$bin"
    return 0
  fi
  local tool_dir="$INFRA_ROOT/xz_scripts/rust_utils/$1"
  local utils_dir="$INFRA_ROOT/xz_scripts/rust_utils/utils"
  local input newer=""
  local -a inputs=()
  bin="$PROJECT_ROOT/build/host-tools/release/$1"
  [[ -f "$tool_dir/Cargo.toml" ]] || { echo "missing $tool_dir/Cargo.toml" >&2; return 125; }
  if [[ -x "$bin" ]]; then
    for input in "$tool_dir"/{Cargo.toml,Cargo.lock,src} "$utils_dir"/{Cargo.toml,Cargo.lock,src}; do
      [[ -e "$input" ]] && inputs+=("$input")
    done
    newer=$(find "${inputs[@]}" -type f -newer "$bin" -print -quit) || return 125
  fi
  if [[ ! -x "$bin" || -n "$newer" ]]; then
    local path_extra="" d c
    for d in \
      "${RUSTUP_HOME:-${HOME:-/root}/.rustup}/toolchains"/stable-*/bin \
      "${HOME:-/root}/.cargo/bin"; do
      c="$d/cargo"
      if [[ -x "$c" ]] && "$c" --version >/dev/null 2>&1; then
        path_extra=$d
        break
      fi
    done
    PATH="${path_extra:+$path_extra:}${HOME:-/root}/.cargo/bin:$PATH" \
      cargo build --target-dir "$PROJECT_ROOT/build/host-tools" --release --locked --manifest-path "$tool_dir/Cargo.toml" --bin "$1" >&2 || {
        echo "failed to build $1" >&2
        return 125
      }
    [[ -x "$bin" ]] || { echo "missing executable $1: $bin" >&2; return 125; }
    touch -c -- "$bin" || return 125
  fi
  printf '%s\n' "$bin"
}

harness_hash_file() {
  sha256sum -- "$1" | awk '{print $1}'
}
harness_hash_experiment_config() {
  cat -- "$1" "$2" | sha256sum | awk '{print $1}'
}
harness_now_ms() { n_vm_e2e_now_ms; }
harness_mark_timing() {
  local meta=$1 field=$2 started=$3 elapsed
  elapsed=$(( $(harness_now_ms) - started ))
  harness_update_meta "$meta" "$field=$elapsed"
}

harness_manifest_path_preserve_leaf() {
  local input=$1 parent leaf
  if [[ "$input" = /* ]]; then
    parent=$(dirname -- "$input")
    leaf=$(basename -- "$input")
  else
    parent=$(dirname -- "$(pwd)/$input")
    leaf=$(basename -- "$input")
  fi
  parent=$(realpath -e -- "$parent") || return 1
  printf '%s/%s\n' "$parent" "$leaf"
}

harness_manifest_symlink_target() {
  local input=$1 target
  target=$(readlink -- "$input") || return 1
  [[ -n "$target" && "$target" != /* ]] || return 1
  case "/$target/" in
    */../* ) return 1 ;;
  esac
  printf '%s\n' "$target"
}

harness_manifest_emit() {
  local output=$1 input=$2 path=$3 target dir
  for dir in cloudlab local; do
    target=thirdparty_libs/cxl_vm_infra/$dir
    if [[ "$path" == "$HARNESS_REPO_ROOT/$target/"* && -L "$HARNESS_REPO_ROOT/$dir" ]]; then
      [[ $(readlink "$HARNESS_REPO_ROOT/$dir") == "$target" ]] || return 2
      printf 'SYMLINK\t%s\t%s\n' "$target" "$HARNESS_REPO_ROOT/$dir" >>"$output"
    fi
  done
  if [[ -L "$input" ]]; then
    target=$(harness_manifest_symlink_target "$input") || {
      echo "manifest symlink is absolute or escapes its directory: $input" >&2
      return 2
    }
    printf 'SYMLINK\t%s\t%s\n' "$target" "$path" >>"$output"
  elif [[ -f "$input" ]]; then
    printf '%s  %s\n' "$(harness_hash_file "$input")" "$path" >>"$output"
  else
    echo "manifest input is not a regular file or safe symlink: $input" >&2
    return 2
  fi
}

harness_manifest() {
  local output=$1
  shift
  : >"$output"
  local input path
  for input in "$@"; do
    [[ -e "$input" || -L "$input" ]] || {
      echo "manifest input is missing: $input" >&2
      return 2
    }
    if [[ -f "$input" || -L "$input" ]]; then
      path=$(harness_manifest_path_preserve_leaf "$input") || return 2
      harness_manifest_emit "$output" "$input" "$path" || return 2
    elif [[ -d "$input" ]]; then
      while IFS= read -r -d '' path; do
        local manifest_path
        manifest_path=$(harness_manifest_path_preserve_leaf "$path") || return 2
        harness_manifest_emit "$output" "$path" "$manifest_path" || return 2
      done < <(find -P "$input" \( -type f -o -type l \) -print0 | sort -z)
    else
      echo "manifest input is not a regular file, directory, or safe symlink: $input" >&2
      return 2
    fi
  done
  sort -u -o "$output" "$output"
}

harness_manifest_sha() {
  harness_hash_file "$1"
}

harness_ssh_control_path() {
  local runtime=$1 project=$2 config_sha=$3
  local runtime_root token path socket_root
  runtime_root=$(dirname -- "$runtime")
  token=$(printf '%s\n%s\n%s\n' "$runtime" "$project" "$config_sha" | sha256sum | cut -c1-24)
  socket_root=$runtime_root
  path="$socket_root/s/$token/%p"
  local worst_case=${path//%p/99999}
  if (( ${#worst_case} + 17 >= 108 )); then
    socket_root="${HARNESS_SSH_SOCKET_ROOT:-${TMPDIR:-/tmp}/shared-vm-e2e-sockets}"
    path="$socket_root/$token/%p"
    worst_case=${path//%p/99999}
  fi
  if (( ${#worst_case} + 17 >= 108 )); then
    echo "HARNESS_INVALID failed_stage=ssh-control-path path_too_long=$worst_case" >&2
    return 125
  fi
  printf '%s\n' "$path"
}

harness_cmake_cache_value() {
  local cache=$1 key=$2
  [[ -f "$cache" ]] || return 1
  sed -n "s/^${key}:[^=]*=//p" "$cache" | tail -n 1
}

harness_closure_manifest() {
  local runtime=$1 variant=$2 output=$3
  shift 3
  local cache_dir="$runtime/e2e/closure-cache"
  mkdir -p "$cache_dir"
  local key
  key=$(harness_closure_cache_key "$runtime" "$variant" "$@") || return $?
  local cache="$cache_dir/$key.manifest"
  local valid=0
  if [[ -s "$cache" ]]; then
    valid=1
    while read -r expected path; do
      if [[ -z "$path" || ! -f "$path" || "$expected" != "$(harness_hash_file "$path")" ]]; then
        valid=0
        break
      fi
    done <"$cache"
  fi
  if ((valid)); then
    cp -- "$cache" "$output"
    HARNESS_CLOSURE_CACHE_KEY=$key
    HARNESS_CLOSURE_CACHE_MANIFEST=$cache
    echo "CLOSURE_CACHE_HIT key=$key"
    return 0
  fi
  local tmp="$cache.tmp.$$"
  : >"$tmp"
  local -a queue=("$@")
  local queue_index=0
  declare -A seen=()
  while ((queue_index < ${#queue[@]})); do
    elf=${queue[$queue_index]}
    queue_index=$((queue_index + 1))
    [[ -n "$elf" ]] || continue
    local current
    current=$(realpath -e -- "$elf" 2>/dev/null || true)
    [[ -n "$current" && -f "$current" ]] || continue
    if [[ -n "${seen[$current]:-}" ]]; then
      continue
    fi
    seen[$current]=1
    printf '%s  %s\n' "$(harness_hash_file "$current")" "$current" >>"$tmp"
    local dep
    while IFS= read -r dep; do
      if [[ -n "$dep" && -f "$dep" ]]; then
        dep=$(realpath -e -- "$dep" 2>/dev/null || true)
        if [[ -n "$dep" ]]; then
          queue+=("$dep")
        fi
      fi
    done < <(
      { ldd "$current" 2>/dev/null || true
        readelf -l "$current" 2>/dev/null || true
      } | awk '/=> \// {print $3} /^[[:space:]]*\// {print $1}' |
        sed 's/[][]//g' | sort -u
    )
  done
  sort -u -o "$tmp" "$tmp"
  mv -f -- "$tmp" "$cache"
  cp -- "$cache" "$output"
  HARNESS_CLOSURE_CACHE_KEY=$key
  HARNESS_CLOSURE_CACHE_MANIFEST=$cache
  echo "CLOSURE_CACHE_MISS key=$key"
}

harness_closure_cache_key() {
  local runtime=$1 variant=$2
  shift 2
  local key_input
  key_input="$variant"$'\n'"runtime=$(realpath -m "$runtime")"
  key_input+=$'\n'"ldd=$(ldd --version 2>&1 | head -n 1)"
  key_input+=$'\n'"LD_LIBRARY_PATH=${LD_LIBRARY_PATH-}"
  key_input+=$'\n'"PATH=${PATH-}"
  local elf
  for elf in "$@"; do
    [[ -x "$elf" ]] || { echo "participant is not executable: $elf" >&2; return 2; }
    key_input+=$'\n'"$(harness_hash_file "$elf")"
  done
  printf '%s' "$key_input" | sha256sum | awk '{print $1}'
}

harness_closure_cache_valid() {
  local cache=$1 expected_sha=$2 expected_key=${3:-}
  [[ -s "$cache" ]] || return 1
  [[ "$(harness_hash_file "$cache")" == "$expected_sha" ]] || return 1
  if [[ -n "$expected_key" ]]; then
    [[ "$(basename "$cache")" == "$expected_key.manifest" ]] || return 1
  fi
  local expected path
  while read -r expected path; do
    [[ -n "$expected" && -n "$path" ]] || continue
    [[ -f "$path" ]] || return 1
    [[ "$expected" == "$(harness_hash_file "$path")" ]] || return 1
  done <"$cache"
}

harness_state_matches() {
  local state=$1
  shift
  [[ -s "$state" ]] || return 1
  python3 - "$state" "$@" <<'PY'
import json
import re
import sys
from pathlib import Path

data = json.loads(Path(sys.argv[1]).read_text())
if str(data.get("schema_version", "")) != "1":
    raise SystemExit(1)
for item in sys.argv[2:]:
    key, expected = item.split("=", 1)
    if str(data.get(key, "")) != expected:
        raise SystemExit(1)
raise SystemExit(0)
PY
}

harness_write_state() {
  local state=$1
  shift
  python3 - "$state" "$@" <<'PY'
import json
import os
import sys
from pathlib import Path

target = Path(sys.argv[1])
payload = {}
for item in sys.argv[2:]:
    key, value = item.split("=", 1)
    payload[key] = value
payload["schema_version"] = "1"
target.parent.mkdir(parents=True, exist_ok=True)
temporary = target.with_name(target.name + f".new.{os.getpid()}")
temporary.write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n")
os.replace(temporary, target)
PY
}

harness_prepare_output() {
  local root=$1 requested=$2 project=$3 suite=$4 records=$5
  local experiment_root="$root/exp_data"
  mkdir -p "$experiment_root"
  if [[ -n "$requested" ]]; then
    HARNESS_OUT_DIR=$(harness_resolve_cli_path "$root" "$requested")
    [[ ! -e "$HARNESS_OUT_DIR" ]] || {
      echo "refusing to reuse existing output directory: $HARNESS_OUT_DIR" >&2
      return 2
    }
    mkdir -p "$HARNESS_OUT_DIR"
  else
    HARNESS_OUT_DIR=$(mktemp -d "$experiment_root/${project}_suite${suite}_${records}_XXXXXX")
  fi
  HARNESS_RUN_ID=$(basename "$HARNESS_OUT_DIR")
  local runtime_root="${HARNESS_PROJECT_RUNTIME:-$root/.cxlkv}"
  HARNESS_RUNTIME_RUN_DIR="$runtime_root/e2e/$HARNESS_RUN_ID"
  mkdir -p "$HARNESS_RUNTIME_RUN_DIR"/{logs,round_logs}
}

harness_inherited_vm_lock_valid() {
  local owner=${CXLKV_SHARED_VM_LOCK_OWNER_PID:-}
  [[ ${SHARED_VM_LOCK_HELD:-} == 1 && ${SHARED_VM_LOCK_FD:-} =~ ^[0-9]+$ &&
     $owner =~ ^[1-9][0-9]*$ ]] || return 1
  python3 - "$(shared_vm_lock_path)" "$SHARED_VM_LOCK_FD" "$owner" "$BASHPID" <<'PY'
import os
import re
import sys
from pathlib import Path

path, fd, owner, caller = sys.argv[1:]
try:
    st = os.fstat(int(fd))
    with open(path) as lock:
        if not os.path.samestat(st, os.fstat(lock.fileno())):
            raise SystemExit(1)
        if re.findall(r"^pid=(.*)$", lock.read(), re.M) != [owner]:
            raise SystemExit(1)
    pid = int(caller)
    while pid:
        fields = Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()
        if fields[0] in {"Z", "X"}:
            raise SystemExit(1)
        if str(pid) == owner and str(pid) != caller:
            break
        pid = int(fields[1])
    else:
        raise SystemExit(1)
    info = Path(f"/proc/self/fdinfo/{fd}").read_text()
    identity = (os.major(st.st_dev), os.minor(st.st_dev), st.st_ino)
    for major, minor, ino in re.findall(
        r"^lock:\s+\d+:\s+FLOCK\s+ADVISORY\s+WRITE\s+\S+\s+([0-9a-f]+):([0-9a-f]+):(\d+)\s", info, re.M
    ):
        if (int(major, 16), int(minor, 16), int(ino)) == identity:
            raise SystemExit(0)
except (OSError, ValueError, OverflowError):
    pass
raise SystemExit(1)
PY
}

harness_acquire_lock() {
  local project=$1 config=$2 vm_count=$3 base_port=$4 runtime=$5 run_id=$6 storage=$7 backing=$8
  if [[ ${9:-0} == 1 ]]; then
    harness_inherited_vm_lock_valid || {
      echo "HARNESS_INVALID reason=invalid-inherited-vm-lock" >&2
      return 125
    }
    HARNESS_LOCK_FD=$SHARED_VM_LOCK_FD
    HARNESS_LOCK_PATH=$(shared_vm_lock_path)
    return 0
  fi
  shared_vm_lock_acquire "$project" "$run_id" "$config" "$storage" "$backing" "$base_port" "$vm_count" || return $?
  export CXLKV_SHARED_VM_LOCK_OWNER_PID=$$
  HARNESS_LOCK_FD=$SHARED_VM_LOCK_FD
  HARNESS_LOCK_PATH=$SHARED_VM_LOCK_PATH
}

harness_base_config_path() {
  python3 "$INFRA_ROOT/xz_scripts/fish_utils/experiment_config_get.py" --base-path "$1"
}

harness_write_common_meta() {
  local path=$1 project=$2 suite=$3 profile=$4 records=$5 config=$6 source=$7 latency_sha=$8
  local prepared=$9 remote_root=${10:-}
  local base
  base="$(harness_base_config_path "$config")" || return 2
  PYTHONPATH="$_harness_script_dir" HARNESS_BASE_EXPERIMENT_CONFIG="$base" \
  python3 - "$path" "$project" "$suite" "$profile" "$records" "$config" "$source" "$latency_sha" "$prepared" "$remote_root" <<'PY'
import hashlib
import json
import os
import sys
from pathlib import Path

path, project, suite, profile, records, config, source, latency_sha, prepared, remote_root = sys.argv[1:]
path = Path(path)
cfg = Path(config).resolve()
from tigon_contract import config_sha256
base_cfg = Path(os.environ["HARNESS_BASE_EXPERIMENT_CONFIG"]).resolve()
payload = json.loads(path.read_text()) if path.exists() else {}
payload.update({
    "project": project,
    "suite": suite,
    "profile": profile,
    "config": str(cfg),
    "base_config": str(base_cfg),
    "record_count": int(records),
    "operation_count": int(records),
    "logical_operation_count": int(records),
    "physical_operation_count": int(records),
    "source_fingerprint": source,
    "latency_sim_sha": latency_sha,
    "config_sha256": config_sha256(cfg),
    "tigon_mode": os.environ.get("TIGON_MODE") or "original",
    "prepared_state": prepared,
    "remote_root": remote_root,
})
if os.getenv("CXL_SWCC_TRIM_STATUS") == "TRIMMED":
    payload.update(swcc_trim_status="TRIMMED", swcc_trim_reason=os.environ["CXL_SWCC_TRIM_REASON"],
                   original_swcc_size_mb=int(os.environ["CXL_ORIGINAL_SWCC_SIZE_MB"]),
                   effective_swcc_size_mb=int(os.environ["CXL_EFFECTIVE_SWCC_SIZE_MB"]))
defaults = {
    "vm_count": None, "workers_per_vm": None,
    "reason": "", "failed_stage": "", "first_node": None,
    "cleanup_status": "pending", "runner_exit_code": None, "build_exit_code": None,
    "deploy_exit_code": None,
    "pool_reset_count": 0, "pool_reset_ms": 0, "pool_reset_owner": None,
    "pool_reset_event_count": 0, "pool_reset_status": "missing", "participant_manifest_sha256": None,
    "runtime_closure_manifest_sha256": None,
    "participant_expected_sha256": None,
    "participant_observed_sha256": None, "per_node_expected": None,
    "per_node_observed": None,
    "resolve_ms": 0, "build_ms": 0, "freeze_ms": 0, "closure_ms": 0, "prepare_ms": 0,
    "deploy_ms": 0, "probe_ms": 0, "cleanup_ms": 0,
    "total_prepare_ms": 0,
    "predeploy_probe_status": "not-run",
    "run_id": path.parent.name,
}
for key, value in defaults.items():
    payload.setdefault(key, value)
temporary = path.with_name(path.name + f".new.{os.getpid()}")
temporary.write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n")
os.replace(temporary, path)
PY
}

harness_update_meta() {
  local path=$1
  shift
  python3 - "$path" "$@" <<'PY'
import json
import sys
from pathlib import Path

path = Path(sys.argv[1])
data = json.loads(path.read_text())
integer_fields = {"vm_count", "workers_per_vm", "first_node", "runner_exit_code", "build_exit_code", "deploy_exit_code", "pool_reset_count",
                  "resolve_ms", "build_ms", "freeze_ms", "closure_ms", "prepare_ms", "deploy_ms",
                  "probe_ms", "pool_reset_ms", "cleanup_ms", "total_prepare_ms"}
for item in sys.argv[2:]:
    key, value = item.split("=", 1)
    if key in integer_fields:
        data[key] = None if value == "null" else int(value)
    elif value == "null":
        data[key] = None
    elif key.endswith("_json"):
        data[key[:-5]] = json.loads(value)
    else:
        data[key] = value
path.write_text(json.dumps(data, indent=2, sort_keys=True) + "\n")
PY
}

harness_record_runner_exit() {
  local meta=$1 status=$2
  harness_update_meta "$meta" "runner_exit_code=$status"
  local result="${meta%/run_meta.json}/run_result.json"
  python3 - "$meta" "$result" "$status" <<'PY'
import json
import sys
from pathlib import Path
meta_path = Path(sys.argv[1])
path = Path(sys.argv[2])
data = json.loads(path.read_text()) if path.exists() else json.loads(meta_path.read_text())
data["runner_exit_code"] = int(sys.argv[3])
path.write_text(json.dumps(data, indent=2, sort_keys=True) + "\n")
PY
}

harness_record_pool_reset_meta() {
  local meta=$1 events=$2 expected_count=${3:-}
  python3 - "$meta" "$events" "$expected_count" <<'PY'
import json
import re
import sys
from pathlib import Path

meta_path, events_path = map(Path, sys.argv[1:3])
expected_count = int(sys.argv[3]) if len(sys.argv) > 3 and sys.argv[3] else None
data = json.loads(meta_path.read_text())
rows = []
if events_path.is_file():
    for line in events_path.read_text(errors="replace").splitlines():
        try:
            item = json.loads(line)
        except json.JSONDecodeError:
            continue
        if item.get("kind") == "pool_reset":
            rows.append(item)

def persist(update):
    data.update(update)
    meta_path.write_text(json.dumps(data, indent=2, sort_keys=True) + "\n")
    result_path = meta_path.parent / "run_result.json"
    if result_path.is_file():
        result = json.loads(result_path.read_text())
        result.update(update)
        result_path.write_text(json.dumps(result, indent=2, sort_keys=True) + "\n")

def parse_int(row, key):
    if key not in row:
        return None
    value = row[key]
    if type(value) is int:
        return value
    if isinstance(value, str) and re.fullmatch(r"[+-]?[0-9]+", value.strip()):
        try:
            return int(value.strip())
        except ValueError:
            return None
    return None

if rows:
    total_count = 0
    total_elapsed = 0
    all_success = True
    owners = set()
    for row in rows:
        elapsed = parse_int(row, "elapsed_ms")
        count = parse_int(row, "count")
        if count is not None:
            total_count += max(count, 0)
        if elapsed is not None:
            total_elapsed += max(elapsed, 0)
        all_success = (all_success and row.get("status") == "success" and count == 1
                       and elapsed is not None and elapsed >= 0)
        if row.get("owner") is not None:
            owners.add(row["owner"])
    if expected_count is not None:
        all_success = all_success and len(rows) == expected_count
    persist({
        "pool_reset_count": total_count if all_success else 0,
        "pool_reset_ms": total_elapsed,
        "pool_reset_owner": next(iter(owners)) if len(owners) == 1 else None,
        "pool_reset_event_count": len(rows),
        "pool_reset_status": "success" if all_success else "failed",
    })
    raise SystemExit(0 if all_success else 1)

persist({
    "pool_reset_count": 0,
    "pool_reset_ms": 0,
    "pool_reset_owner": None,
    "pool_reset_event_count": len(rows),
    "pool_reset_status": "missing" if not rows else "ambiguous",
})
raise SystemExit(2)
PY
}

harness_record_probe_meta() {
  local meta=$1 output=$2 expected_nodes=$3 expected_participants=$4 expected_config=$5 expected_digest=$6 field=${7:-pool}
  python3 - "$meta" "$output" "$expected_nodes" "$expected_participants" "$expected_config" "$expected_digest" "$field" <<'PY'
import json
import re
import sys
from pathlib import Path
meta_path, probe_path, node_count, participant_csv, expected_config, expected_digest, field = sys.argv[1:]
if field not in {"pool"}:
    raise SystemExit(2)
data = json.loads(Path(meta_path).read_text())
count = int(node_count)
parts = participant_csv.split(",")
if len(parts) == 1:
    parts *= count
expected = [{"node": n, "participant": parts[n] if n < len(parts) else None,
             "config": expected_config, field: expected_digest} for n in range(count)]
observed = [{"node": n, "participant": None, "config": None, field: None,
             "boot_id": None, "status": "missing"} for n in range(count)]
try:
    lines = Path(probe_path).read_text(errors="replace").splitlines()
except OSError:
    lines = []
for line in lines:
    match = re.search(r"\bnode=(\d+)\b", line)
    if not match or not 0 <= int(match.group(1)) < count:
        continue
    row = observed[int(match.group(1))]
    for key in ("participant", "config", field, "boot_id", "probe_status"):
        values = re.findall(rf"(?:^|\s){key}=(\S+)", line)
        if len(values) != 1:
            continue
        value = values[0]
        if key in ("participant", "config", field) and not re.fullmatch(r"[0-9a-fA-F]{64}", value):
            continue
        row["status" if key == "probe_status" else key] = value
    if row["status"] == "missing":
        row["status"] = "observed"
data.update({"participant_expected_sha256": [r["participant"] for r in expected],
             "participant_observed_sha256": [r["participant"] for r in observed],
             "per_node_expected": expected, "per_node_observed": observed,
             "expected_config_sha256": expected_config, f"expected_{field}_sha256": expected_digest})
data["vm_boot_ids"] = ",".join(
    f"node{row['node']}:{row['boot_id']}" for row in observed if row["boot_id"]
)
Path(meta_path).write_text(json.dumps(data, indent=2, sort_keys=True) + "\n")
PY
}

harness_emit_result() {
  local out=$1 status=$2 failed_stage=$3 first_node=$4 cleanup=$5 reason=${6:-}
  python3 - "$out/run_result.json" "$status" "$failed_stage" "$first_node" "$cleanup" "$reason" <<'PY'
import json
import os
import re
import sys
from pathlib import Path

path, status, failed_stage, first_node, cleanup, reason = sys.argv[1:]
result_path = Path(path)
if result_path.exists():
    data = json.loads(result_path.read_text())
else:
    meta_path = result_path.parent / "run_meta.json"
    if not meta_path.exists():
        raise SystemExit(f"missing run metadata: {meta_path}")
    data = json.loads(meta_path.read_text())
data["status"] = status
data["failed_stage"] = failed_stage
data["cleanup_status"] = cleanup
data["reason"] = reason

def authoritative_first_node(root: Path):
    events = root / "actual_events.jsonl"
    if events.is_file():
        for raw in events.read_text(errors="replace").splitlines():
            try:
                item = json.loads(raw)
            except json.JSONDecodeError:
                continue
            if item.get("kind") == "fail_fast" and isinstance(item.get("node"), int):
                return item["node"]
    paths = []
    for directory, dirs, files in os.walk(root):
        dirs[:] = [name for name in dirs if name != "traces"]
        for name in files:
            path = Path(directory) / name
            if name in {"run_result.json", "run_meta.json"} or path.is_symlink() or not path.is_file():
                continue
            priority = 0 if name == "runner.log" or name.endswith("_launcher.log") else 1
            paths.append((priority, str(path), path))
    patterns = (
        re.compile(r"node\s*([0-9]+) exited before followers", re.IGNORECASE),
        re.compile(r"\bFAIL_FAST\b.*?\bfirst_node=([0-9]+)", re.IGNORECASE),
    )
    for _, _, path in sorted(paths):
        for line in path.read_text(errors="replace").splitlines():
            for pattern in patterns:
                match = pattern.search(line)
                if match:
                    return int(match.group(1))
    return None

provided_node = None if first_node in ("", "-1") else int(first_node)
authoritative_node = None if status in {"CHECK_CLEAN", "PREPARED", "NOT_SUPPORT"} else authoritative_first_node(result_path.parent)
data["first_node"] = authoritative_node if authoritative_node is not None else provided_node
result_path.write_text(json.dumps(data, indent=2, sort_keys=True) + "\n")
meta_path = result_path.parent / "run_meta.json"
if meta_path.exists():
    meta = json.loads(meta_path.read_text())
    meta.update({"status": status, "failed_stage": failed_stage,
                 "first_node": data["first_node"],
                 "cleanup_status": cleanup, "reason": reason})
    meta_path.write_text(json.dumps(meta, indent=2, sort_keys=True) + "\n")
Path(result_path.parent / "run_complete.meta").write_text(
    f"status={status} run_id={data['run_id']} failed_stage={failed_stage}\n"
)
print(f"{status} out_dir={result_path.parent}")
PY
}

harness_plan_line() {
  printf 'HARNESS_PLAN project=%s suite=%s profile=%s records=%s execute=%s out_dir=%s\n' \
    "$1" "$2" "$3" "$4" "$5" "$6"
}

harness_classify_status() {
  if (($1 == 0)); then printf 'CHECK_CLEAN\n'; else printf 'HARNESS_INVALID\n'; fi
}

harness_probe_guest() {
  local vm_count=$1 base_port=$2 control_path=$3 output=$4 command_template=$5
  local control_dir
  control_dir=$(dirname "$control_path")
  mkdir -p "$control_dir"
  rm -f -- "$output.node"*
  : >"$output"
  n_vm_e2e_fill_ssh_opts "$control_path" 60 10 10 3 ERROR
  local -a pids=()
  local node
  for ((node=0; node<vm_count; ++node)); do
    local port=$((base_port + node)) command
    command=${command_template//\{node\}/$node}
    ssh "${SSH_OPTS[@]}" \
      -p "$port" root@127.0.0.1 "$command" >"$output.node$node" 2>&1 &
    pids+=($!)
  done
  local status=0 pid node_status
  : >"$output"
  for node in $(seq 0 $((vm_count - 1))); do
    pid=${pids[$node]}
    node_status=0
    wait "$pid" || node_status=$?
    if ((node_status != 0)); then
      status=1
      printf 'node=%s probe_status=%s\n' "$node" "$node_status" >>"$output"
    fi
  done
  if ((status != 0)); then
    for node in $(seq 0 $((vm_count - 1))); do
      if [[ -f "$output.node$node" ]]; then
        printf 'node=%s probe_detail_begin\n' "$node" >>"$output"
        cat "$output.node$node" >>"$output"
        printf 'node=%s probe_detail_end\n' "$node" >>"$output"
      fi
    done
    return 1
  fi
  for ((node=0; node<vm_count; ++node)); do
    cat "$output.node$node" >>"$output"
  done
  rm -f -- "$output.node"*
  harness_hash_file "$output"
}

harness_probe_matches() {
  local output=$1 expected_nodes=$2 expected_participants=$3 expected_config=$4 expected_digest=$5 field=${6:-pool}
  python3 - "$output" "$expected_nodes" "$expected_participants" "$expected_config" "$expected_digest" "$field" <<'PY'
import re, sys
from pathlib import Path
path, expected_nodes, participant_csv, expected_config, expected_digest, field = sys.argv[1:]
if field not in {"pool"}:
    raise SystemExit(2)
lines = [line.strip() for line in Path(path).read_text(errors="replace").splitlines()
         if line.strip().startswith("node=")]
expected_node_ids = set(range(int(expected_nodes)))
if len(lines) != int(expected_nodes):
    print(f"PROBE_MISMATCH field=node_count expected={expected_nodes} observed={len(lines)}", file=sys.stderr)
    raise SystemExit(1)
participant_values = participant_csv.split(",")
if len(participant_values) not in (1, int(expected_nodes)):
    raise SystemExit(1)
seen_nodes = set()
for line in lines:
    node_match = re.search(r"\bnode=(\d+)\b", line)
    if not node_match or not re.search(r"\bboot_id=[0-9a-f-]+\b", line):
        print(f"PROBE_MISMATCH field=node_or_boot observed={line}", file=sys.stderr)
        raise SystemExit(1)
    node = int(node_match.group(1))
    if node not in expected_node_ids or node in seen_nodes:
        print(f"PROBE_MISMATCH node={node} field=node_identity", file=sys.stderr)
        raise SystemExit(1)
    seen_nodes.add(node)
    expected = {"participant": participant_values[node] if len(participant_values) > 1 else participant_values[0],
                "config": expected_config, field: expected_digest}
    observed = {}
    for field_name, value in expected.items():
        matches = re.findall(rf"(?:^|\s){field_name}=(\S+)", line)
        observed[field_name] = matches[0] if len(matches) == 1 else "missing or duplicate"
        if not re.fullmatch(r"[0-9a-fA-F]{64}", value) or observed[field_name].lower() != value.lower():
            print(f"PROBE_MISMATCH node={node} field={field_name} expected={value} observed={observed[field_name]}", file=sys.stderr)
            raise SystemExit(1)
if seen_nodes != expected_node_ids:
    print(f"PROBE_MISMATCH field=missing_nodes expected={sorted(expected_node_ids)} observed={sorted(seen_nodes)}", file=sys.stderr)
    raise SystemExit(1)
raise SystemExit(0)
PY
}

harness_probe_boot_ids() {
  python3 - "$1" <<'PY'
import re, sys
from pathlib import Path
rows = []
for line in Path(sys.argv[1]).read_text(errors="replace").splitlines():
    if not line.strip().startswith("node="):
        continue
    node = re.search(r"\bnode=(\d+)\b", line)
    boot = re.search(r"\bboot_id=([0-9a-f-]+)\b", line)
    if not node or not boot:
        raise SystemExit(1)
    rows.append((int(node.group(1)), boot.group(1)))
if not rows or len({node for node, _ in rows}) != len(rows):
    raise SystemExit(1)
print(",".join(f"node{node}:{boot}" for node, boot in sorted(rows)))
PY
}

harness_probe_first_failed_node() {
  awk '/probe_status=[0-9]+/ { if (match($0, /node=[0-9]+/)) { print substr($0, RSTART + 5, RLENGTH - 5); exit } }' "$1"
}

harness_probe_failure_reason() {
  local output=$1
  if [[ ! -f "$output" ]]; then
    printf 'ssh\n'
  elif grep -q 'runtime_dependency=missing' "$output"; then
    printf 'runtime-dependency\n'
  elif grep -q 'probe_status=' "$output"; then
    printf 'ssh\n'
  else
    printf 'guest-participant-sha\n'
  fi
}

harness_close_ssh_masters() {
  local vm_count=$1 base_port=$2 control_path=$3
  local control_dir
  control_dir=$(dirname "$control_path")
  n_vm_e2e_fill_ssh_opts "$control_path" "" 5 5 2
  local node
  for ((node = 0; node < vm_count; ++node)); do
    ssh "${SSH_OPTS[@]}" -O exit \
      -p "$((base_port + node))" root@127.0.0.1 >/dev/null 2>&1 || true
  done
  find -P "$control_dir" -maxdepth 1 -type s -delete 2>/dev/null || true
}

harness_need_value() {
  (($# >= 2)) || { echo "missing value for $1" >&2; exit 2; }
}

harness_require_prepare_execute() {
  if ((prepare_only && !execute)); then
    echo "--prepare-only requires --execute" >&2
    exit 2
  fi
}

harness_require_profile() {
  case "$1" in
    production|fixed-latency) ;;
    *) echo "--profile must be production or fixed-latency" >&2; return 2 ;;
  esac
}

harness_resolve_experiment_config() {
  local raw=$1 resolved py="$INFRA_ROOT/xz_scripts/fish_utils/experiment_config_get.py"
  resolved="$(python3 "$py" --path "$raw")" || return 2
  config=$resolved
  HARNESS_BASE_EXPERIMENT_CONFIG="$(python3 "$py" --base-path "$config")" || return 2
  config_sha="$(harness_hash_experiment_config "$HARNESS_BASE_EXPERIMENT_CONFIG" "$config")" || return 2
}

harness_config_get() {
  python3 "$INFRA_ROOT/xz_scripts/fish_utils/experiment_config_get.py" "$1" "$2"
}

harness_load_vm_layout() {
  local config_path=$1 execute_flag=$2
  vm_count="$(harness_config_get "$config_path" vm.count)"
  base_port="$(harness_config_get "$config_path" vm.ssh_base_port)"
  backing="$(harness_config_get "$config_path" shared_memory.backing_path)"
  storage="$(harness_config_get "$config_path" vm.storage_path)"
  runtime="$HARNESS_REPO_ROOT/.cxlkv"
  remote_root="$HARNESS_REPO_ROOT"
  if [[ -n "${CXLKV_VM_PROJECT_ROOT:-}" ]]; then
    remote_root=$CXLKV_VM_PROJECT_ROOT
  fi
  shared_vm_resources_validate "$storage" "$backing" "$base_port" "$vm_count" "$execute_flag" "$config_path"
}

harness_load_profile() {
  harness_require_profile "$1" || return 2
  case "${CXLKV_PERF_INSTR-OFF}" in
    ON|OFF) ;;
    *) echo "CXLKV_PERF_INSTR must be ON or OFF" >&2; return 2 ;;
  esac
  build_type=RelWithDebInfo
  optimization=O3
  build_preset=dev
  if [[ $1 == production ]]; then
    build_preset=bench
    if [[ ${CXLKV_PERF_INSTR:-OFF} == ON ]]; then build_preset=bench-prof; fi
  fi
  build_preset=${2:-${preset_override:-$build_preset}}
  asan=OFF
  case "$build_preset" in
    dev|asan)
      compile_off=OFF e2e_ndebug=OFF lto=OFF perf_instr=OFF
      if [[ $build_preset == asan ]]; then asan=ON; fi ;;
    bench|bench-prof|bench-sim)
      compile_off=ON e2e_ndebug=ON lto=ON perf_instr=OFF
      if [[ $build_preset == bench-prof ]]; then perf_instr=ON; fi
      if [[ $build_preset == bench-sim ]]; then compile_off=OFF; fi ;;
    *) echo "invalid --preset $build_preset" >&2; return 2 ;;
  esac
  build_dir="$HARNESS_REPO_ROOT/build/$build_preset"
  build_bin_dir="$build_dir/bin"
  build_bin_rel="build/$build_preset/bin"
}

harness_load_build_context() {
  latency_sha="$(git -C "$HARNESS_REPO_ROOT/thirdparty_libs/latency_sim" rev-parse HEAD 2>/dev/null || echo unavailable)"
  config_sha="$(harness_hash_experiment_config "$HARNESS_BASE_EXPERIMENT_CONFIG" "$config")"
}

harness_source_fingerprint() {
  local revision
  revision=$(git -C "$HARNESS_REPO_ROOT" rev-parse HEAD 2>/dev/null) || { echo unversioned; return 0; }
  if [[ -n $(git -C "$HARNESS_REPO_ROOT" status --porcelain --untracked-files=normal --ignore-submodules=dirty) ]]; then
    revision+=-dirty
  fi
  printf '%s\n' "$revision"
}

harness_record_build_meta() {
  local elf_shas
  elf_shas=$(python3 - "${participants[@]}" <<'PY'
import hashlib, json, sys
from pathlib import Path
print(json.dumps({p.name: hashlib.sha256(p.read_bytes()).hexdigest() for p in map(Path, sys.argv[1:])}))
PY
  ) || return 2
  local contract="$build_type/$optimization/asserts-on"
  if [[ $e2e_ndebug == ON ]]; then contract="$build_type/$optimization/NDEBUG"; fi
  harness_update_meta "$1" "participant_elf_sha256_json=$elf_shas" "build_preset=$build_preset" "build_bin_rel=$build_bin_rel" \
    "build_contract=$contract" "build_type=$build_type" "optimization=$optimization" \
    "compile_off_json=$([[ $compile_off == ON ]] && echo true || echo false)" \
    "ndebug_json=$([[ $e2e_ndebug == ON ]] && echo true || echo false)" \
    "lto_json=$([[ $lto == ON ]] && echo true || echo false)" \
    "perf_instr_json=$([[ $perf_instr == ON ]] && echo true || echo false)"
}

harness_print_build_plan() {
  printf 'preset=%s build_type=%s optimization=%s compile_off=%s ndebug=%s lto=%s perf_instr=%s\n' \
    "$build_preset" "$build_type" "$optimization" \
    "$([[ $compile_off == ON ]] && echo true || echo false)" \
    "$([[ $e2e_ndebug == ON ]] && echo true || echo false)" \
    "$([[ $lto == ON ]] && echo true || echo false)" \
    "$([[ $perf_instr == ON ]] && echo true || echo false)"
}

harness_validate_participants() {
  local participant key value expected cache="$build_dir/CMakeCache.txt"
  for participant in "${participants[@]}"; do
    if [[ "${participant%/*}" != "$build_bin_dir" || ! -f "$participant" || ! -x "$participant" ]] ||
       ! readelf -h "$participant" >/dev/null 2>&1; then
      echo "HARNESS_INVALID failed_stage=participant_missing path=$participant" >&2
      return 125
    fi
  done
  for expected in "CMAKE_BUILD_TYPE=$build_type" "CXL_SHM_ENABLE_LTO=$lto" \
      "LATENCY_SIM_COMPILE_OFF=$compile_off" "LATENCY_SIM_E2E_NDEBUG=$e2e_ndebug" \
      "CXL_SHM_ENABLE_FRAME_POINTERS=$perf_instr" "CXL_SHM_ENABLE_ASAN=${asan:-OFF}" LATENCY_SIM_VALGRIND_CHECK=OFF CXL_SHM_SWCC_COHERENCE_CHECK=OFF \
      CMAKE_CXX_COMPILER_LAUNCHER=ccache; do
    key=${expected%%=*}
    value=$(harness_cmake_cache_value "$cache" "$key" || true)
    if [[ $key == CMAKE_CXX_COMPILER_LAUNCHER && ( $value == *ccache* || -z $value ) ]]; then continue; fi
    if [[ -z $value && $expected == *=OFF && $key =~ ^(CXL_SHM_ENABLE_ASAN|CXL_SHM_ENABLE_FRAME_POINTERS|LATENCY_SIM_VALGRIND_CHECK|CXL_SHM_SWCC_COHERENCE_CHECK)$ ]]; then continue; fi
    if [[ "$key=$value" != "$expected" ]]; then
      echo "HARNESS_INVALID failed_stage=compile-contract cache=$cache expected=$expected observed=$value" >&2
      return 125
    fi
  done
  if [[ $build_preset == bench-sim && -f $build_dir/compile_commands.json ]]; then
    python3 - "$build_dir/compile_commands.json" "${participants[@]}" <<'PY' || return 125
import json, shlex, sys
from pathlib import Path
targets = {f"CMakeFiles/{Path(path).name}.dir/" for path in sys.argv[2:]}
for row in json.loads(Path(sys.argv[1]).read_text()):
    args = row.get("arguments") or shlex.split(row["command"])
    if any(target in arg for target in targets for arg in args):
        optimization = [flag for flag in args if flag.startswith("-O")]
        if optimization[-1:] != ["-O3"]:
            sys.exit(f"HARNESS_INVALID failed_stage=compile-contract expected=-O3 file={row['file']}")
PY
  fi
}

harness_open_output() {
  local project=$1 suite_name=$2
  total_start_ms=$(harness_now_ms)
  harness_prepare_output "$HARNESS_REPO_ROOT" "$requested_out" "$project" "$suite_name" "$record_count"
  out_dir=$HARNESS_OUT_DIR
  run_id=$HARNESS_RUN_ID
  run_runtime=$HARNESS_RUNTIME_RUN_DIR
  mkdir -p "$out_dir/logs" "$out_dir/round_logs"
}

harness_fail() {
  local stage=$1 reason=$2 node=${3-} cleanup=${4-failed}
  if (($# > 4)); then
    shift 4
  else
    shift $#
  fi
  harness_update_meta "$out_dir/run_meta.json" "failed_stage=$stage" "reason=$reason" "$@"
  harness_emit_result "$out_dir" HARNESS_INVALID "$stage" "$node" "$cleanup" "$reason"
  exit 125
}

harness_lock_or_fail() {
  local lock_project=$1 meta_project=$2 suite_name=$3 workers=$4 reason=shared-vm-resources-busy
  if ! harness_acquire_lock "$lock_project" "$config" "$vm_count" "$base_port" "$runtime" "$run_id" "$storage" "$backing" "${5:-0}"; then
    if [[ ${5:-0} == 1 ]]; then reason=invalid-inherited-vm-lock; fi
    harness_write_common_meta "$out_dir/run_meta.json" "$meta_project" "$suite_name" "$profile" "$record_count" \
      "$config" unknown "$latency_sha" miss "$remote_root"
    harness_update_meta "$out_dir/run_meta.json" "vm_count=$vm_count" "workers_per_vm=$workers" \
      "failed_stage=resolve" "reason=$reason"
    harness_emit_result "$out_dir" HARNESS_INVALID resolve "" failed "$reason"
    exit 125
  fi
  shared_vm_resources_validate "$storage" "$backing" "$base_port" "$vm_count" 1 "$config"
  local minimum_swcc_mb=0
  if [[ ${CXL_VM_INFRA_PREFLIGHT_DONE:-0} != 1 ]]; then
    minimum_swcc_mb=$(harness_min_swcc_mb "$6" "$record_count" "${7:-}" "" "$vm_count" "$workers")
  fi
  harness_preflight pre-run "$minimum_swcc_mb"
  if [[ $CXL_SWCC_TRIM_STATUS == NOT_SUPPORT ]]; then
    harness_write_common_meta "$out_dir/run_meta.json" "$meta_project" "$suite_name" "$profile" "$record_count" \
      "$config" unknown "$latency_sha" miss "$remote_root"
    harness_emit_result "$out_dir" NOT_SUPPORT preflight "" verified "$CXL_SWCC_TRIM_REASON"
    exit 0
  fi
  python3 "$INFRA_ROOT/xz_scripts/fish_utils/experiment_config_get.py" --dump "$config" >"$out_dir/experiment_config.resolved.json"
  harness_write_common_meta "$out_dir/run_meta.json" "$meta_project" "$suite_name" "$profile" "$record_count" \
    "$config" unknown "$latency_sha" refreshed "$remote_root"
  harness_update_meta "$out_dir/run_meta.json" "vm_count=$vm_count" "workers_per_vm=$workers" \
    "failed_stage=resolve" "reason=resolved"
  harness_mark_timing "$out_dir/run_meta.json" resolve_ms "$total_start_ms"
}

harness_ensure_preset_configured() {
  local build_preset=$1 build_dir="$HARNESS_REPO_ROOT/build/$1"
  if [[ ! -f "$build_dir/build.ninja" ]] || ! cmp -s "$HARNESS_REPO_ROOT/CMakePresets.json" "$build_dir/.preset_snapshot"; then
    (cd "$HARNESS_REPO_ROOT" && cmake --preset "$build_preset" && cp -f CMakePresets.json "$build_dir/.preset_snapshot")
  fi
}

harness_require_build() {
  local status=$1
  harness_mark_timing "$out_dir/run_meta.json" build_ms "$build_start_ms"
  if ((status != 0)); then
    harness_fail build host-build "" failed "build_exit_code=$status"
  fi
  source_fingerprint="$(harness_source_fingerprint)"
  harness_update_meta "$out_dir/run_meta.json" "source_fingerprint=$source_fingerprint" \
    "failed_stage=freeze" "reason=build-complete"
}

harness_run_build() {
  build_status=0
  build_start_ms=$(harness_now_ms)
  {
    harness_ensure_preset_configured "$build_preset" &&
    (cd "$HARNESS_REPO_ROOT" && cmake --build --preset "$build_preset" --target "$@" cxl_pool_initer)
  } >"$out_dir/logs/build.log" 2>&1 || build_status=$?
  harness_require_build "$build_status"
}

harness_sync_manifest() {
  local manifest=$1 logfile=$2 deploy_limit=${3:-300} wrap_timeout=${4:-0} sync_binary=${5:-}
  local -a cmd
  if [[ -z "$sync_binary" ]]; then
    sync_binary="$(harness_resolve_host_tool sync_files_2_vms CXLKV_SYNC_FILES_BINARY)" || return 125
  fi
  cmd=("$sync_binary" --only --manifest "$manifest")
  if ((wrap_timeout)); then
    cmd=(timeout --foreground --kill-after=15s "$((deploy_limit + 30))" "${cmd[@]}")
  fi
  (
    cd "$HARNESS_REPO_ROOT" || exit 125
    CXLKV_SYNC_FILES_BINARY="$sync_binary" \
    CXLKV_SYNC_RUN_ID="$run_id" \
    CXLKV_SYNC_SSH_CONTROL_PATH="$ssh_control_path" \
    CXLKV_SYNC_DEPLOY_TIMEOUT_SEC="$deploy_limit" \
    CXLKV_RUNTIME_DIR="$runtime" \
    CXLKV_PROJECT_ROOT="$HARNESS_REPO_ROOT" \
    CXLKV_VM_PROJECT_ROOT="$remote_root" \
    CXLKV_EXPERIMENT_CONFIG_JSONC="$config" \
      "${cmd[@]}"
  ) >"$logfile" 2>&1
}

harness_record_manifest_shas() {
  harness_update_meta "$out_dir/run_meta.json" \
    "participant_manifest_sha256=$participant_sha" \
    "runtime_closure_manifest_sha256=$closure_sha" \
    "$@"
}

harness_write_deploy_manifest() {
  local output=$1 participant_manifest_path=$2 closure_manifest_path=$3
  local config_path=$4 base
  base="$(harness_base_config_path "$config_path")" || return 2
  python3 - "$HARNESS_REPO_ROOT" "$output" "$participant_manifest_path" "$closure_manifest_path" \
    "$config_path" "$base" <<'PY'
import hashlib
import os
import sys
from pathlib import Path

root = Path(sys.argv[1]).resolve()
output = Path(sys.argv[2])
manifest_paths = sys.argv[3:5]
config_path = Path(sys.argv[5]).resolve()
files = {}

def record_file(path, digest, source):
    key = str(path)
    previous = files.get(key)
    value = ("file", digest)
    if previous is not None and previous != value:
        raise SystemExit(f"DEPLOY_MANIFEST_INVALID duplicate_changed={path} source={source}")
    files[key] = value

def record_symlink(path, target, source):
    key = str(path)
    value = ("symlink", target)
    previous = files.get(key)
    if previous is not None and previous != value:
        raise SystemExit(f"DEPLOY_MANIFEST_INVALID duplicate_changed={path} source={source}")
    files[key] = value

def add_path(path, source):
    path = Path(path)
    absolute = Path(os.path.abspath(path))
    try:
        absolute.relative_to(root)
        inside_root = True
    except ValueError:
        inside_root = False
    if path.is_symlink():
        if not inside_root:
            resolved = path.resolve()
            if str(resolved).startswith(("/lib/", "/lib64/", "/usr/lib/", "/usr/lib64/", "/usr/local/lib/")):
                return
            raise SystemExit(f"DEPLOY_MANIFEST_INVALID outside_root={resolved} source={source}")
        target = os.readlink(path)
        target_path = Path(target)
        if not target or target_path.is_absolute() or any(part == ".." for part in target_path.parts):
            raise SystemExit(f"DEPLOY_MANIFEST_INVALID unsafe_symlink={path} source={source}")
        resolved = path.resolve()
        add_path(resolved, source)
        record_symlink(absolute, target, source)
        return
    if path.is_dir():
        for child in sorted(path.rglob("*")):
            if child.is_file() or child.is_symlink():
                add_path(child, source)
        return
    if not path.is_file():
        raise SystemExit(f"DEPLOY_MANIFEST_INVALID missing={path} source={source}")
    resolved = path.resolve()
    try:
        resolved.relative_to(root)
    except ValueError:
        if str(resolved).startswith(("/lib/", "/lib64/", "/usr/lib/", "/usr/lib64/", "/usr/local/lib/")):
            return
        raise SystemExit(f"DEPLOY_MANIFEST_INVALID outside_root={resolved} source={source}")
    for directory in ("cloudlab", "local"):
        link = root / directory
        target = f"thirdparty_libs/cxl_vm_infra/{directory}"
        if link.is_symlink() and (root / target) in resolved.parents:
            if os.readlink(link) != target:
                raise SystemExit(f"DEPLOY_MANIFEST_INVALID unsafe_symlink={link}")
            record_symlink(link, target, source)
    digest = hashlib.sha256(resolved.read_bytes()).hexdigest()
    record_file(resolved, digest, source)

def add_manifest(path):
    path = Path(path)
    if not path.is_file():
        raise SystemExit(f"DEPLOY_MANIFEST_INVALID manifest_missing={path}")
    for line in path.read_text(errors="strict").splitlines():
        if not line.strip():
            continue
        if line.startswith("SYMLINK\t"):
            _, target, name = line.split("\t", 2)
            link = Path(name)
            if not link.is_symlink() or os.readlink(link) != target:
                raise SystemExit(f"DEPLOY_MANIFEST_INVALID changed={link}")
            if link in (root / "cloudlab", root / "local"):
                if target != f"thirdparty_libs/cxl_vm_infra/{link.name}":
                    raise SystemExit(f"DEPLOY_MANIFEST_INVALID unsafe_symlink={link}")
                record_symlink(link, target, str(path))
            else:
                add_path(link, str(path))
            continue
        parts = line.split("  ", 1)
        if len(parts) != 2:
            parts = line.split("\t", 1)
        if len(parts) != 2:
            raise SystemExit(f"DEPLOY_MANIFEST_INVALID malformed={path}")
        add_path(parts[1], str(path))

for path in manifest_paths:
    if path:
        add_manifest(path)
add_path(config_path, "experiment-config")
add_path(sys.argv[6], "experiment-config-base")

if not files:
    raise SystemExit("DEPLOY_MANIFEST_INVALID empty")
temporary = output.with_name(output.name + f".new.{os.getpid()}")
lines = []
for path, (kind, value) in sorted(files.items()):
    if kind == "symlink":
        lines.append(f"SYMLINK\t{value}\t{path}\n")
    else:
        lines.append(f"{value}  {path}\n")
temporary.write_text("".join(lines))
os.replace(temporary, output)
print(f"DEPLOY_MANIFEST_FILES={len(files)}")
PY
}

harness_freeze_participants() {
  local closure_variant=$1
  local participant_manifest_path=$2 closure_manifest_path=$3
  shift 3
  freeze_start_ms=$(harness_now_ms)
  if ! harness_manifest "$participant_manifest_path" "$@" >"$out_dir/logs/freeze.log" 2>&1; then
    harness_fail freeze participant-manifest
  fi
  participant_sha="$(harness_manifest_sha "$participant_manifest_path")"
  if [[ ! -s "$participant_manifest_path" ]]; then
    harness_fail freeze participant-manifest
  fi
  closure_start_ms=$(harness_now_ms)
  if ! harness_closure_manifest "$runtime" "$closure_variant" "$closure_manifest_path" "$@" \
      >"$out_dir/logs/closure.log" 2>&1; then
    harness_fail closure closure
  fi
  closure_sha="$(harness_manifest_sha "$closure_manifest_path")"
  if [[ -z "${closure_sha:-}" ]]; then
    harness_fail closure closure
  fi
  harness_mark_timing "$out_dir/run_meta.json" closure_ms "$closure_start_ms"
}

harness_cleanup() {
  if [[ -n ${ssh_control_path:-} && -n ${vm_count:-} ]]; then
    harness_close_ssh_masters "$vm_count" "$base_port" "$ssh_control_path" || true
  fi
  if [[ -n ${harness_scratch:-} ]]; then rm -rf -- "$harness_scratch"; fi
}

harness_prepare_scope() {
  reuse_lock=0
  if [[ ${CXL_VM_INFRA_PREFLIGHT_DONE:-0} == 1 || ${SHARED_VM_LOCK_HELD:-0} == 1 ]]; then
    harness_inherited_vm_lock_valid || { echo "HARNESS_INVALID reason=invalid-inherited-vm-lock" >&2; return 125; }
    reuse_lock=1
    if [[ ${CXL_VM_INFRA_PREFLIGHT_DONE:-0} == 1 && $config != "${CXLKV_EXPERIMENT_CONFIG_JSONC:-}" ]]; then
      echo "HARNESS_INVALID reason=inherited-config-mismatch" >&2
      return 125
    fi
  fi
  local parent="$PROJECT_ROOT/.cxlkv/e2e/derived_configs"
  mkdir -p "$parent" || return 2
  harness_scratch=$(mktemp -d "$parent/run.XXXXXXXX") || return 2
  HARNESS_DERIVED_DIR=$harness_scratch
  trap harness_cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
}

harness_preflight() {
  local mode=$1 minimum=$2 utils="$INFRA_ROOT/xz_scripts/fish_utils" data parsed
  shift 2
  if ((reuse_lock)) && [[ ${CXL_VM_INFRA_PREFLIGHT_DONE:-0} == 1 && " $* " != *" --matrix-tier "* ]]; then
    : "${CXL_SWCC_TRIM_STATUS:=OK}"
    return 0
  fi
  data=$(python3 "$utils/numa_swcc_preflight.py" --mode "$mode" --config "$config" \
    --min-swcc-mb "$minimum" --derived-dir "$HARNESS_DERIVED_DIR" "$@") || return 2
  parsed=$(python3 -c 'import json,shlex,sys
d=json.load(sys.stdin)
for key, field in zip(("CXL_SWCC_TRIM_STATUS","CXL_ORIGINAL_SWCC_SIZE_MB","CXL_EFFECTIVE_SWCC_SIZE_MB","CXL_SWCC_TRIM_REASON","config"),
                      ("status","original_swcc_size_mb","effective_swcc_size_mb","reason","effective_config")):
    print(f"{key}={shlex.quote(str(d[field]))}")' <<<"$data") || return 2
  eval "$parsed"
  export CXL_SWCC_TRIM_STATUS CXL_ORIGINAL_SWCC_SIZE_MB CXL_EFFECTIVE_SWCC_SIZE_MB CXL_SWCC_TRIM_REASON
  if [[ $CXL_SWCC_TRIM_STATUS == NOT_SUPPORT ]]; then return 0; fi
  if [[ -n ${TIGON_FROZEN_SWCC_MB:-} && $CXL_EFFECTIVE_SWCC_SIZE_MB != "$TIGON_FROZEN_SWCC_MB" ]]; then
    echo "HARNESS_INVALID reason=baseline-swcc-changed" >&2
    return 125
  fi
  harness_resolve_experiment_config "$config" || return 2
  export CXLKV_EXPERIMENT_CONFIG_JSONC="$config"
  local -a check_args=()
  if [[ " $* " == *" --dry-run "* ]]; then check_args+=(--dry-run); fi
  python3 "$utils/check_host_memory.py" --mode "$mode" --config "$config" "${check_args[@]}" || return 2
  export CXL_VM_INFRA_PREFLIGHT_DONE=1
}

harness_fixed_latency() {
  local src=${CXL_FIXED_LATENCY_JSONC:-} rel
  fixed_latency_enabled=0 fixed_latency_remote_path=none fixed_latency_sha256=none
  fixed_latency_local_path=
  if [[ -n $src ]]; then
    [[ $src != *$'\n'* && $remote_root != *$'\n'* ]] || return 2
    if [[ $src != /* && ! -f $src ]]; then src=$PROJECT_ROOT/$src; fi
    [[ -f $src ]] || { echo "missing CXL_FIXED_LATENCY_JSONC: $src" >&2; return 2; }
    src=$(realpath -e -- "$src") || return 2
    fixed_latency_sha256=$(harness_hash_file "$src") || return 2
    fixed_latency_enabled=1
    if [[ $src == "$PROJECT_ROOT/"* ]]; then
      rel=${src#"$PROJECT_ROOT/"}
    else
      rel=".cxlkv/e2e/fixed_latency/$fixed_latency_sha256.jsonc"
      if ((${execute:-0})); then
        mkdir -p "$PROJECT_ROOT/${rel%/*}" || return 2
        cp -- "$src" "$HARNESS_DERIVED_DIR/latency" || return 2
        mv -fT "$HARNESS_DERIVED_DIR/latency" "$PROJECT_ROOT/$rel" || return 2
      fi
    fi
    fixed_latency_local_path="$PROJECT_ROOT/$rel"
    fixed_latency_remote_path="$remote_root/$rel"
    export CXL_FIXED_LATENCY_JSONC="$src"
  else
    unset CXL_FIXED_LATENCY_JSONC
  fi
  export CXL_FIXED_LATENCY_REMOTE_PATH="$fixed_latency_remote_path"
  if [[ -n ${out_dir:-} && -f $out_dir/run_meta.json ]]; then
    harness_update_meta "$out_dir/run_meta.json" "fixed_latency_enabled_json=$fixed_latency_enabled" \
      "fixed_latency_remote_path=$fixed_latency_remote_path" "fixed_latency_sha256=$fixed_latency_sha256"
  fi
  latency_state=("fixed_latency_enabled=$fixed_latency_enabled" "fixed_latency_remote_path=$fixed_latency_remote_path" "fixed_latency_sha256=$fixed_latency_sha256")
}

harness_latency_manifest() {
  local manifest=$1
  if ((fixed_latency_enabled)); then
    [[ $(harness_hash_file "$fixed_latency_local_path") == "$fixed_latency_sha256" ]] || return 1
    printf '%s  %s\n' "$fixed_latency_sha256" "$fixed_latency_local_path" >>"$manifest"
  fi
  printf '# %s\n' "${latency_state[@]}" >>"$manifest"
}

harness_latency_probe() {
  printf 'fixed_latency_enabled=%q\nfixed_latency_remote_path=%q\nfixed_latency_sha256=%q\n' \
    "$fixed_latency_enabled" "$fixed_latency_remote_path" "$fixed_latency_sha256"
  cat <<'SH'
if [ "$fixed_latency_enabled" = 1 ]; then
  test -f "$fixed_latency_remote_path" || exit 91
  observed=$(sha256sum <"$fixed_latency_remote_path") || exit 91
  test "${observed%% *}" = "$fixed_latency_sha256" || exit 92
fi
SH
}
