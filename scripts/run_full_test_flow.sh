#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$PWD
export PYTHONDONTWRITEBYTECODE=1
infra=thirdparty_libs/cxl_vm_infra/scripts

usage() {
  echo "usage: scripts/run_full_test_flow.sh [--tigon-mode original|prism] [--fast | --only a,b,... [--only ...]]" >&2
  exit 2
}

args=()
export TIGON_MODE="${TIGON_MODE:-original}"
while (($#)); do
  case $1 in
    --tigon-mode) (($# >= 2)) || usage; TIGON_MODE=$2; shift 2 ;;
    *) args+=("$1"); shift ;;
  esac
done
[[ $TIGON_MODE == original || $TIGON_MODE == prism ]] || usage
set -- "${args[@]}"
declare -A selected=()
if (($# == 0)); then
  set -- --only contracts,harness-contracts,ctest,asan,swcc-coherence,e2e-kv-bench,e2e-latency-canary,trace,hwcc-matrix
elif [[ $1 == --fast && $# == 1 ]]; then
  set -- --only contracts,ctest,swcc-coherence
fi
while (($#)); do
  [[ $1 == --only && $# -ge 2 ]] || usage
  [[ $2 != *$'\n'* && $2 != *, ]] || usage
  IFS=, read -ra items <<< "$2"
  ((${#items[@]} > 0)) || usage
  for item in "${items[@]}"; do
    case "$item" in
      contracts|harness-contracts|ctest|asan|swcc-coherence|latencycheck|checker|e2e-kv-bench|e2e-latency-canary|trace|hwcc-matrix) ;;
      *) echo "unknown --only item: '$item'" >&2; exit 2 ;;
    esac
    selected[$item]=1
  done
  shift 2
done

mkdir -p "$ROOT/.cxlkv"
lock=$ROOT/.cxlkv/tigon-full-test-flow.lock
if [[ -e $lock ]]; then
  exec 9<"$lock"
else
  exec 9>>"$lock"
fi
flock 9

ensure_preset_configured() {
  local p=$1
  if [[ ! -f "build/$p/build.ninja" ]] || ! cmp -s CMakePresets.json "build/$p/.preset_snapshot"; then
    cmake --preset "$p" && cp -f CMakePresets.json "build/$p/.preset_snapshot"
  fi
}

checker() {
  local dir=.cxlkv/latency_sim_checker
  export CCACHE_DIR="$ROOT/.cxlkv/ccache" CCACHE_TEMPDIR="$ROOT/.cxlkv/tmp/ccache"
  export CCACHE_MAXSIZE=20G CCACHE_COMPRESS=1 CCACHE_BASEDIR="$ROOT"
  export CCACHE_NOHASHDIR=1 CCACHE_SLOPPINESS=pch_defines,time_macros
  mkdir -p "$CCACHE_DIR" "$CCACHE_TEMPDIR"
  bash scripts/build_tigon_latencycheck.sh
  if [[ ! -f $dir/build.ninja ]] ||
     ! grep -Eq '^CMAKE_C_COMPILER_LAUNCHER:[^=]+=(.*/)?ccache$' "$dir/CMakeCache.txt" ||
     ! grep -Eq '^CMAKE_CXX_COMPILER_LAUNCHER:[^=]+=(.*/)?ccache$' "$dir/CMakeCache.txt"; then
    cmake -S .cxlkv/latency_sim -B "$dir" -G Ninja -DCMAKE_BUILD_TYPE=Debug \
      -DCMAKE_C_COMPILER=clang -DCMAKE_CXX_COMPILER=clang++ \
      -DCMAKE_C_COMPILER_LAUNCHER=ccache -DCMAKE_CXX_COMPILER_LAUNCHER=ccache \
      -DCMAKE_CXX_FLAGS=-fdelayed-template-parsing \
      -DLATENCY_SIM_BUILD_TESTING=ON -DLATENCY_SIM_VALGRIND_CHECK=ON
  fi
  cmake --build "$dir" --parallel
  ctest --test-dir "$dir" -j"$(nproc)" --output-on-failure --no-tests=error
}

e2e() {
  bash scripts/e2e/run_vm_e2e.sh --execute --profile fixed-latency --suite "$@" --rounds 1
}

run_step() {
  local out
  case $1 in
    contracts)
      python3 scripts/validate_project_configs.py ;;
    harness-contracts)
      python3 "$infra/test_check_host_memory.py"
      python3 "$infra/test_experiment_config_affinity.py"
      source scripts/e2e/harness_common.sh
      CXLKV_SYNC_FILES_BINARY=$(harness_resolve_host_tool sync_files_2_vms CXLKV_SYNC_FILES_BINARY)
      export CXLKV_SYNC_FILES_BINARY
      bash "$infra/e2e/sync_files_2_vms_contract_test.sh"
      unset CXLKV_SYNC_FILES_BINARY
      bash scripts/e2e/harness_contract_test.sh
      bash scripts/e2e/trace_contract_test.sh ;;
    ctest)
      ensure_preset_configured dev
      cmake --build --preset dev --target unit_tests
      ctest --preset dev -j"$(nproc)" ;;
    asan)
      ensure_preset_configured asan
      cmake --build --preset asan --target unit_tests
      ASAN_OPTIONS="${ASAN_OPTIONS:-}:detect_leaks=1" ctest --preset asan -j"$(nproc)" ;;
    swcc-coherence)
      ensure_preset_configured coherence
      cmake --build --preset coherence --target unit_tests
      ctest --preset coherence -j"$(nproc)" ;;
    latencycheck)
      bash scripts/build_tigon_latencycheck.sh
      ensure_preset_configured valgrind
      cmake --build --preset valgrind --target unit_tests
      VALGRIND_OPTS="${VALGRIND_OPTS:---fair-sched=yes}" ctest --preset valgrind -j"$(nproc)" ;;
    checker) checker ;;
    e2e-kv-bench)
      export CXLKV_N_VM_E2E_CLEAR_CACHES=0
      e2e kv_bench --workload small --record-count 200000
      e2e kv_bench --workload large --record-count 20000 ;;
    e2e-latency-canary) CXLKV_N_VM_E2E_CLEAR_CACHES=0 e2e latency_canary ;;
    hwcc-matrix) bash scripts/e2e/run_hwcc_matrix.sh --execute --profile fixed-latency ;;
    trace)
      mkdir -p exp_data
      out=$(mktemp -u exp_data/trace_func_XXXXXX)
      bash scripts/e2e/run_vm_trace.sh --execute --profile fixed-latency --record-count 200000 \
        --operation-count 50000 --workloads a,b,c,d,e --load-policy once --rounds 1 --out-dir "$out" ;;
  esac
}

rc0=0
for name in contracts harness-contracts ctest asan swcc-coherence latencycheck checker e2e-kv-bench e2e-latency-canary trace hwcc-matrix; do
  [[ ${selected[$name]:-} ]] || continue
  start=$SECONDS
  echo "[full-test] start $name"
  set +e
  (set -e; run_step "$name")
  rc=$?
  set -e
  echo "[full-test] done $name seconds=$((SECONDS - start)) exit=$rc"
  if ((rc0 == 0)); then rc0=$rc; fi
done
echo "[full-test] total seconds=$SECONDS exit=$rc0"
exit "$rc0"
