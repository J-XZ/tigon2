#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
parser="$root/scripts/e2e/trace_contract.py"
export PYTHONDONTWRITEBYTECODE=1
unset TIGON_TRACE_SOURCE_CACHE E2E_VALUE_SIZE_BYTES E2E_REQUEST_DISTRIBUTION E2E_DELETE_PROPORTION E2E_RECORD_COUNT E2E_OPERATION_COUNT E2E_WORKLOADS E2E_TRACE_WORKERS_PER_VM
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
mkdir -p "$tmp/traces/load" "$tmp/traces/workloada" "$tmp/traces/workloadc"
printf '%s\n' '{"record_count": 7, "operation_count": 9, "phases": {"load": {"trace_dir": "traces/load"}, "workloada": {"trace_dir": "traces/workloada"}, "workloadc": {"trace_dir": "traces/workloadc"}}}' >"$tmp/config.jsonc"

resolved=$(python3 "$parser" resolve --trace-config "$tmp/config.jsonc" \
  --record-count 11 --operation-count 13 --workloads a,c --load-policy once)
python3 - "$resolved" "$tmp" <<'PY'
import json
import sys
from pathlib import Path

data = json.loads(sys.argv[1])
root = Path(sys.argv[2]).resolve()
assert data["values"]["record_count"] == 11
assert data["values"]["operation_count"] == 13
assert data["values"]["workloads"] == ["a", "c"]
assert data["values"]["load_policy"] == "once"
assert data["sources"]["record_count"] == "cli"
assert data["sources"]["load_policy"] == "cli"
assert data["values"]["trace_workers_per_vm"] > 0
assert data["sources"]["trace_workers_per_vm"] == "experiment_config"
assert data["phase_trace_dirs"]["load"] == str((root / "traces/load").resolve())
PY

env_value=$(E2E_RECORD_COUNT=17 E2E_OPERATION_COUNT=19 E2E_WORKLOADS=a \
  python3 "$parser" resolve --trace-config "$tmp/config.jsonc")
python3 - "$env_value" <<'PY'
import json
import sys

data = json.loads(sys.argv[1])
assert data["values"]["record_count"] == 17
assert data["values"]["operation_count"] == 19
assert data["values"]["workloads"] == ["a"]
assert data["sources"]["record_count"] == "env"
PY

if python3 "$parser" resolve --trace-config "$tmp/config.jsonc" --load-policy invalid >/dev/null 2>&1; then
  echo "invalid load policy was accepted" >&2
  exit 1
fi
if python3 "$parser" resolve --trace-config "$tmp/config.jsonc" --workloads A >/dev/null 2>&1; then
  echo "uppercase workload was accepted" >&2
  exit 1
fi

mkdir -p "$tmp/traces/load"
printf 'PUT 1 1x\n' >"$tmp/traces/load/worker0.txt"
printf 'PUT 1 1y\n' >"$tmp/traces/load/worker1.txt"
phase_cfg="$tmp/phase.jsonc"
cat >"$phase_cfg" <<'EOF'
{
  "phase": "load",
  "phase_barrier_base_port": 31000,
  "trace_workers_per_vm": 1,
  "batch_ops": 1,
  "value_seed": 1,
  "phases": {"load": {"trace_dir": "traces/load"}}
}
EOF
phase_rows="$(python3 "$parser" phase --trace-config "$phase_cfg" --phase load --vm-count 2 --repo-root "$tmp")"
python3 - "$phase_rows" "$tmp/traces/load" <<'PY'
import sys
from pathlib import Path
rows = [line.split("\t") for line in sys.argv[1].splitlines() if line]
root = Path(sys.argv[2]).resolve()
assert rows == [
    ["0", "0", "1", str(root)],
    ["1", "1", "1", str(root)],
], rows
PY
if python3 "$parser" phase --trace-config "$phase_cfg" --phase missing --vm-count 2 --repo-root "$tmp" >/dev/null 2>"$tmp/phase.err"; then
  echo "missing phase was accepted" >&2
  exit 1
fi
grep -q "phase 'missing' not found" "$tmp/phase.err"
rm -f "$tmp/traces/load/worker1.txt"
if python3 "$parser" phase --trace-config "$phase_cfg" --phase load --vm-count 2 --repo-root "$tmp" >/dev/null 2>"$tmp/phase.err"; then
  echo "missing worker file was accepted" >&2
  exit 1
fi
grep -q "missing trace file" "$tmp/phase.err"
example="$root/tools/trace_config_example.jsonc"
python3 "$parser" resolve --trace-config "$example" --workloads a,f,delete >"$tmp/extended.json"
python3 - "$tmp/extended.json" <<'PY'
import json, sys
doc = json.load(open(sys.argv[1]))
assert doc["workload_phases"] == ["workloada", "workloadf", "delete"]
assert set(doc["phase_trace_dirs"]) == {"load", "workloada", "workloadf", "delete"}
PY
for invalid in a,z a,a delete,delete; do
  if python3 "$parser" resolve --trace-config "$example" --workloads "$invalid" 2>/dev/null; then exit 1; fi
done
server="$root/cloudlab/r6525/experiment_config_2_numa_version.jsonc"
pc="$root/local/pc_i7_32g/experiment_config_pc_i7_32g.jsonc"
phase_args=(phase --trace-config "$tmp/config.jsonc" --phase load --vm-count 2 --repo-root "$tmp")
if env -u CXLKV_EXPERIMENT_CONFIG_JSONC python3 "$parser" "${phase_args[@]}" 2>"$tmp/no-workers.err"; then exit 1; fi
grep -q 'missing required key: trace_workers_per_vm' "$tmp/no-workers.err"
for ((i=0; i<8; ++i)); do
  printf 'PUT 1 1x\n' >"$tmp/traces/load/worker$i.txt"
done
for overlay in "$server" "$pc"; do
  resolved=$(python3 "$parser" resolve --experiment-config "$overlay" --trace-config "$example")
  rows=$(python3 "$parser" "${phase_args[@]}" --experiment-config "$overlay")
  [[ "$rows" == "$(CXLKV_EXPERIMENT_CONFIG_JSONC="$overlay" python3 "$parser" "${phase_args[@]}")" ]]
  python3 - "$root" "$overlay" "$resolved" "$rows" <<'PY'
import json, sys
from pathlib import Path

sys.path.insert(0, str(Path(sys.argv[1]) / "xz_scripts/fish_utils"))
from experiment_config_get import load_experiment_config

cfg, _ = load_experiment_config(sys.argv[2])
workers = len(cfg["guest_cpu"]["foreground"])
resolved = json.loads(sys.argv[3])
expected = dict(cfg["tests"]["ycsb"], trace_workers_per_vm=workers)
expected["workloads"] = expected["workloads"].split(",")
for key, value in expected.items():
    assert resolved["values"][key] == value
    assert resolved["sources"][key] == "experiment_config"
rows = [list(map(int, line.split("\t")[:3])) for line in sys.argv[4].splitlines()]
assert rows == [[0, 0, workers], [1, workers, workers]]
PY
done
for override in '"trace_workers_per_vm":3' '"nodes":[{"node_id":1,"trace_workers":3}]'; do
  printf '{%s,"phases":{"load":{"trace_dir":"traces/load"}}}\n' "$override" >"$tmp/config.jsonc"
  if python3 "$parser" "${phase_args[@]}" --experiment-config "$pc" 2>"$tmp/limit.err"; then exit 1; fi
  grep -q 'exceeds guest_cpu.foreground count 2' "$tmp/limit.err"
  if python3 "$parser" resolve --trace-config "$tmp/config.jsonc" --experiment-config "$pc" \
      2>"$tmp/resolve-limit.err"; then exit 1; fi
  grep -q 'exceeds guest_cpu.foreground count 2' "$tmp/resolve-limit.err"
done
if python3 "$parser" resolve --profile latencycheck --trace-config "$example" >"$tmp/bad" 2>&1; then exit 1; fi
grep -q 'invalid choice' "$tmp/bad"
if bash "$root/scripts/e2e/run_vm_trace.sh" --profile latencycheck --config "$pc" >"$tmp/bad" 2>&1; then exit 1; fi
grep -q 'profile must be' "$tmp/bad"
python3 -B - "$parser" <<'PY'
import runpy, sys
assert runpy.run_path(sys.argv[1])["DEFAULTS"] == {
    "value_size_bytes": 32, "request_distribution": "zipfian", "delete_proportion": "1.0",
    "record_count": 10000000, "operation_count": 2000000,
    "trace_workers_per_vm": 4, "workloads": [*list("abcdef"), "a-uniform", "delete"],
    "load_policy": "per-workload", "warmup_rounds": 0, "rounds": 1,
    "round_timeout_sec": 7200, "total_timeout_sec": 14400,
    "batch_ops": 4096, "value_seed": 4851300051586183745,
}
PY

for invalid in '--value-size-bytes 0' '--request-distribution latest' '--delete-proportion 0' '--delete-proportion 1.1' '--delete-proportion nan'; do
  if python3 "$parser" resolve --trace-config "$example" $invalid 2>/dev/null; then exit 1; fi
done
E2E_VALUE_SIZE_BYTES=256 E2E_REQUEST_DISTRIBUTION=uniform E2E_DELETE_PROPORTION=.200 \
  python3 "$parser" resolve --trace-config "$example" --workloads a-uniform >"$tmp/options"
python3 - "$tmp/options" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["values"]["value_size_bytes"] == 256 and d["values"]["delete_proportion"] == "0.2"
assert d["values"]["request_distribution"] == "uniform" and d["workload_phases"] == ["workloada_uniform"]
PY

source "$root/scripts/e2e/run_vm_trace.sh"
(
  queue_trace_phase() { printf '%s:%s:%s:%s\n' "$1" "$2" "$3" "$4"; }
  flush_trace_session() { :; }
  selected_phases=(load workloadf delete)
  warmup_rounds=0 rounds=2 load_policy=once
  [[ $(run_trace_sequence) == $'load:1:measured:1\nworkloadf:1:measured:0\ndelete:1:measured:0\nworkloadf:2:measured:0\ndelete:2:measured:0' ]]
  rounds=1 load_policy=per-workload
  [[ $(run_trace_sequence) == $'load:1:measured:1\nworkloadf:1:measured:0\nload:1:measured:1\ndelete:1:measured:0' ]]
  selected_phases=(load)
  rounds=2 load_policy=once
  [[ $(run_trace_sequence) == $'load:1:measured:1\nload:2:measured:0' ]]
  selected_phases=(prep.v2 verify)
  warmup_rounds=1 rounds=1 load_policy=per-round
  [[ $(run_trace_sequence) == $'prep.v2:1:warmup:1\nverify:1:warmup:0\nprep.v2:1:measured:1\nverify:1:measured:0' ]]
)
fixture="$tmp/repo"
script_dir="$fixture/scripts/e2e"
runtime="$fixture/.cxlkv"
run_runtime="$runtime/e2e/test"
generator="$fixture/thirdparty_libs/YCSB-cpp/scripts/generate_cxlkv_trace.sh"
mkdir -p "$script_dir" "${generator%/*}" "$fixture/build-ycsb"
ln -s "$root/xz_scripts" "$fixture/xz_scripts"
ln -s "$parser" "$script_dir/trace_contract.py"
cp "$root/scripts/e2e/prepare_ycsb_traces.sh" "$script_dir/"
TRACE_PREPARE_SCRIPT=$script_dir/prepare_ycsb_traces.sh
printf 'CMAKE_CXX_COMPILER_LAUNCHER:STRING=\n' >"$fixture/build-ycsb/CMakeCache.txt"
cat >"$generator" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
[[ -d $CCACHE_DIR && -d $CCACHE_TEMPDIR && $CCACHE_MAXSIZE == 20G && $CCACHE_COMPRESS == 1 ]]
[[ $CCACHE_NOHASHDIR == 1 && $CCACHE_SLOPPINESS == pch_defines,time_macros ]]
[[ $CMAKE_C_COMPILER_LAUNCHER == ccache && $CMAKE_CXX_COMPILER_LAUNCHER == ccache ]]
[[ ! -e "$CCACHE_BASEDIR/build-ycsb/CMakeCache.txt" ]]
while (($#)); do
  case $1 in
    --output-dir) out=$2; shift ;;
    --phase) phase=$2; shift ;;
    --run-name) name=$2; shift ;;
    --nodes) nodes=$2; shift ;;
    --workload) file=${2##*/}; shift ;;
    --operation-count) ops=$2; shift ;;
    --record-count) records=$2; shift ;;
    --field-length) size=$2; shift ;;
    --request-distribution) dist=$2; shift ;;
    --delete-proportion) prop=$2; shift ;;
    --property) property=$2; shift ;;
    --update-read-before-write) exit 31 ;;
    --threads-per-node) workers=$2; shift ;;
  esac
  shift
done
if [[ -n ${YCSB_BINARY:-} ]]; then
  [[ $size == 256 ]]
  mix=()
  case $name in
    workloadc) [[ $phase == load && $file == workloadc ]]; name=load ;;
    workloada|workloada_uniform)
      [[ $file == workloada ]]
      if [[ $name == workloada_uniform ]]; then [[ $dist == uniform ]]; else [[ $dist == zipfian ]]; fi
      mix=(-p readproportion=0.5 -p updateproportion=0.5) ;;
    workloadf)
      [[ $file == workloadf && $property == writeallfields=true ]]
      mix=(-p readproportion=0.5 -p updateproportion=0 -p readmodifywriteproportion=0.5 -p "$property") ;;
    delete)
      [[ $file == workload_delete && $dist == "${EXPECTED_DELETE_DIST:-uniform}" ]]
      mix=(-p "deleteproportion=$prop" -p "readproportion=$(awk -v p="$prop" 'BEGIN{print 1-p}')" -p updateproportion=0) ;;
    *) exit 31 ;;
  esac
  mkdir -p "$out/$name"
  exec "$YCSB_BINARY" -db trace "-$phase" -threads "$((nodes*workers))" -p "trace.output_dir=$out/$name" \
    -p "recordcount=$records" -p "operationcount=$ops" -p fieldcount=1 -p "fieldlength=$size" \
    -p keyprefix=user -p zeropadding=28 -p "requestdistribution=$dist" "${mix[@]}"
fi
case $name in
  delete) [[ $file == workload_delete && $phase == run && $prop == 1.0 && $dist == uniform ]] ;;
  workloada_uniform) [[ $file == workloada && $dist == uniform ]] ;;
  workloadd) [[ $dist == latest ]] ;;
  workloadf) [[ $property == writeallfields=true && $file == workloadf ]] ;;
  *) [[ $file == "$name" && $dist == zipfian ]] ;;
esac
[[ $size == 32 ]]
if [[ $phase == load ]]; then name=load; fi
mkdir -p "$out/$name"
for ((i=0;i<nodes*workers;++i)); do
  if [[ $phase == load ]]; then
    printf 'PUT 5 4key%02d\n' "$i" >"$out/$name/worker$i.txt"
  elif [[ $name == delete ]]; then
    printf 'DELETE 5 0key%02d\n' "$i" >"$out/$name/worker$i.txt"
    if ((i == 0 && ops == 3)); then printf 'DELETE 5 0key00\n' >>"$out/$name/worker$i.txt"; fi
  elif [[ $name == workloada && $i == 1 ]]; then
    printf 'PUT 5 4key%02d\n' "$i" >"$out/$name/worker$i.txt"
  else
    printf 'GET 5 0key%02d\n' "$i" >"$out/$name/worker$i.txt"
    if [[ $name == workloadf && $i == 1 ]]; then printf 'PUT 5 4key%02d\n' "$i" >>"$out/$name/worker$i.txt"; fi
  fi
done
SH
chmod +x "$generator"
export CXLKV_EXPERIMENT_CONFIG_JSONC="$pc"
(
  cmake -S "$root/thirdparty_libs/YCSB-cpp" -B "$tmp/native-build" -G Ninja >"$tmp/cmake.log"
  cmake --build "$tmp/native-build" --target ycsb --parallel 4 >>"$tmp/cmake.log" || { tail -40 "$tmp/cmake.log"; exit 1; }
  export YCSB_BINARY="$tmp/native-build/ycsb"
  native=(bash "$TRACE_PREPARE_SCRIPT" --trace-config "$example" --record-count 2000 --operation-count 10000
          --workers 1 --value-size-bytes 256)
  "${native[@]}" --workloads a,f,a-uniform,delete --out-dir "$tmp/native" >"$tmp/native.log"
  EXPECTED_DELETE_DIST=zipfian "${native[@]}" --workloads delete --out-dir "$tmp/mixed" \
    --delete-proportion 0.20 --request-distribution zipfian >>"$tmp/native.log"
  python3 - "$tmp/native" "$tmp/mixed" <<'PY'
from pathlib import Path
from collections import Counter
import json, sys
native, mixed = map(Path, sys.argv[1:])
for root in (native, mixed):
    manifest = json.loads((root/"trace_manifest.json").read_text())
    config = json.loads((root/"trace_config.jsonc").read_text())
    assert manifest["value_size_bytes"] == 256
    for phase, num in manifest["phase_physical_command_counts"].items():
        counts = Counter()
        for file in (root/phase).glob("worker*.txt"):
            previous = None
            for line in file.read_text().splitlines():
                if line.startswith("#") or not line.strip():
                    continue
                op, length, payload = line.split()
                counts[op] += 1
                assert length == "32" and payload.startswith("256user" if op == "PUT" else "0user")
                if phase == "workloadf" and op == "PUT":
                    assert previous == ("GET", payload[-32:])
                previous = op, payload[-32:]
        assert sorted(counts) == config["phases"][phase]["ops"] == manifest["phase_op_kinds"][phase]
        assert sum(counts.values()) == num
        if phase in ("workloada", "workloada_uniform"):
            assert num == 10000 and 4500 < counts["PUT"] < 5500 and set(counts) == {"GET","PUT"}
        if phase == "workloadf":
            assert counts["GET"] == 10000 and 4500 < counts["PUT"] < 5500
        if phase == "delete":
            if root == native:
                assert counts == {"DELETE":10000} and manifest["delete_proportion"] == "1.0"
            else:
                assert num == 10000 and 1500 < counts["DELETE"] < 2500 and set(counts) == {"DELETE","GET"}
                assert manifest["delete_proportion"] == "0.2"
        print("YCSB",phase,dict(counts))
PY
)
source_trace_config="$example"
value_size_bytes=32 request_distribution=zipfian delete_proportion=1.0 delete_distribution=uniform
record_count=2 operation_count=2 vm_count=2 trace_workers=1 workloads=a,b,c,d,e,f,a-uniform,delete batch_ops=4096 value_seed=4851300051586183745
prepare_trace_set >"$tmp/first.log"
[[ $trace_generation_mode == generated && $trace_source_root =~ /trace_cache/[a-f0-9]{64}$ ]]
original=$trace_source_root
(
  export TIGON_TRACE_SOURCE_CACHE="$tmp/source cache"
  mkdir "$TIGON_TRACE_SOURCE_CACHE"
  cp -a "$original" "$TIGON_TRACE_SOURCE_CACHE/set"
  echo corrupt >>"$TIGON_TRACE_SOURCE_CACHE/set/load/worker0.txt"
  if prepare_trace_set >"$tmp/import" 2>&1; then exit 1; fi
  grep -q "phase_worker_sha256 mismatch" "$tmp/import"
  cp "$original/load/worker0.txt" "$TIGON_TRACE_SOURCE_CACHE/set/load/"
  prepare_trace_set >"$tmp/import"
  [[ $trace_generation_mode == imported && $trace_source_root != "$original" ]]
  cmp "$trace_source_root/load/worker0.txt" "$original/load/worker0.txt"
  grep -q "$(harness_hash_file "$TIGON_TRACE_SOURCE_CACHE/set/trace_manifest.json")" "$trace_manifest"
  echo TRACE_SOURCE_CACHE_OK
)
[[ -s $original/workloadf/worker0.txt && -s $original/delete/worker0.txt ]]
check_delete() {
  python3 - "$trace_source_root" "$operation_count" <<'PY'
from pathlib import Path
import json, sys
root, count = Path(sys.argv[1]), int(sys.argv[2])
files = sorted((root / "delete").glob("worker*.txt"))
assert [f.name for f in files] == ["worker0.txt", "worker1.txt"]
lines = [line for f in files for line in f.read_bytes().splitlines(keepends=True)]
assert len(lines) == count and set(lines) <= {b"DELETE 5 0key00\n", b"DELETE 5 0key01\n"}
assert json.loads((root / "trace_manifest.json").read_text())["phase_physical_command_counts"]["delete"] == count
PY
}
check_delete
(
  trace_spec=("$(harness_hash_file "$source_trace_config")" 2 2 2 1 "$workloads" "$batch_ops" "$value_seed" 32 zipfian 1.0 uniform)
  [[ $(trace_spec_key "${trace_spec[@]}") == "${original##*/}" ]]
  for change in 8:256 9:uniform 10:0.2; do
    (
      trace_spec[${change%:*}]=${change#*:}
      [[ $(trace_spec_key "${trace_spec[@]}") != "${original##*/}" ]]
      for mode in cache external; do
        if validate_trace_set "$mode" "$original/trace_config.jsonc" "$original" 2>"$tmp/mismatch"; then exit 1; fi
        grep -q 'mismatch' "$tmp/mismatch"
      done
    )
  done
  foreground_workers=$trace_workers
  [[ $(harness_min_swcc_mb trace 10000000 32) == "$(harness_min_swcc_mb trace 10000000)" ]]
  (( $(harness_min_swcc_mb trace 10000000 256) > $(harness_min_swcc_mb trace 10000000) + 2000 ))
)
cat "$original"/delete/worker*.txt >"$tmp/deletes"
prepare_trace_set >"$tmp/second.log"
[[ $trace_generation_mode == reused && $original == "$trace_source_root" ]]
grep -q TRACE_CACHE_HIT "$tmp/second.log"
worker="$original/workloada/worker1.txt"
worker_hash=$(harness_hash_file "$worker")
: >"$worker"
prepare_trace_set >"$tmp/repair.log" 2>&1
grep -q 'phase_worker_sha256 mismatch phase=workloada file=worker1.txt' "$tmp/repair.log"
[[ $trace_generation_mode == generated && $trace_source_root == "$original" ]]
cat "$original"/delete/worker*.txt | cmp - "$tmp/deletes"
[[ $(harness_hash_file "$worker") == "$worker_hash" && ! -e "$original.stale.$$" ]]
mv "$worker" "$original/workloada/worker2.txt"
prepare_trace_set >"$tmp/gap.log" 2>&1
grep -q 'worker-file-set' "$tmp/gap.log"
[[ -f $worker && ! -e "$original/workloada/worker2.txt" ]]
operation_count=3
prepare_trace_set >"$tmp/changed.log"
check_delete
[[ $trace_generation_mode == generated && $trace_source_root != "$original" ]]
grep -q TRACE_CACHE_MISS "$tmp/changed.log"
operation_count=2
workloads=a,c
external="$tmp/external"
cp -a "$original" "$external"
source_trace_config="$external/trace_config.jsonc"
prepare_trace_set >"$tmp/reuse.log"
[[ $trace_generation_mode == reused && $trace_source_root == "$external" && $trace_config == "$run_runtime/trace_meta/trace_config.jsonc" ]]
payload="$runtime/e2e/trace_payload"
trace_contract_json=$(python3 "$parser" resolve --trace-config "$example" --workloads "$workloads" --trace-workers-per-vm "$trace_workers")
stage_trace_payload "$external" "$trace_config" "$payload"
python3 - "$external" "$trace_manifest" "$payload" <<'PY'
import json, os, sys
from pathlib import Path
source, manifest, payload = map(Path, sys.argv[1:])
data = json.loads(manifest.read_text())
assert data["workloads"] == ["a", "c"]
assert data["phase_physical_command_counts"] == {"load": 2, "workloada": 2, "workloadc": 2}
assert data["physical_operation_count"] == 4
assert data["physical_trace_command_count"] == 6
config = Path(data["replay_trace_config"])
deployed = json.loads((payload / "trace_config.jsonc").read_text())
assert set(json.loads(config.read_text())["phases"]) == set(data["phase_worker_sha256"]) == {"load", "workloada", "workloadc"}
assert not (payload / "workloadb").exists()
for i, phase in enumerate(["load", "workloada", "workloadc"]):
    directory = deployed["phases"][phase]["trace_dir"]
    assert directory == f"phase_{i:03d}"
    for worker in ["worker0.txt", "worker1.txt"]:
        assert os.path.samefile(source / phase / worker, payload / directory / worker)
assert len(list(manifest.parent.iterdir())) == 2
PY
mkdir "$tmp/escape"
mv "$payload/phase_000" "$payload/safe"
ln -s "$tmp/escape" "$payload/phase_000"
if stage_trace_payload "$external" "$trace_config" "$payload" 2>/dev/null; then exit 1; fi
[[ -z $(ls -A "$tmp/escape") ]]
unlink "$payload/phase_000"
mv "$payload/safe" "$payload/phase_000"
ln -s "$tmp/escape" "$external/unsafe"
cp -a "$external/load" "$tmp/escape/bad"
sed 's!"trace_dir": "load"!"trace_dir": "unsafe/bad"!' "$trace_config" >"$tmp/escape.jsonc"
if stage_trace_payload "$external" "$tmp/escape.jsonc" "$payload" 2>/dev/null; then exit 1; fi
sed 's!"trace_dir": "load"!"trace_dir": "../external/load"!' "$trace_config" >"$tmp/escape.jsonc"
if stage_trace_payload "$external" "$tmp/escape.jsonc" "$payload" 2>/dev/null; then exit 1; fi
[[ -f "$tmp/escape/bad/worker0.txt" ]]
unlink "$external/unsafe"
printf 'corrupt\n' >>"$external/workloadc/worker0.txt"
prepare_trace_set >"$tmp/external-bad.log" 2>&1
grep -q 'phase_worker_sha256 mismatch phase=workloadc' "$tmp/external-bad.log"
[[ $trace_generation_mode == generated && $trace_source_root != "$external" ]]
python3 - "$external/trace_manifest.json" <<'PY'
import json, sys
from pathlib import Path
path = Path(sys.argv[1])
data = json.loads(path.read_text())
del data["phase_worker_sha256"]
path.write_text(json.dumps(data))
PY
snapshot_external() {
  find "$external" -type f -printf '%p %i %T@ %s\n' | sort
  find "$external" -type f -exec sha256sum {} + | sort
}
snapshot_external >"$tmp/before"
prepare_trace_set >"$tmp/external-missing.log" 2>&1
grep -q 'missing phase_worker_sha256' "$tmp/external-missing.log"
[[ $trace_generation_mode == reused && $trace_source_root != "$external" ]]
grep -q TRACE_CACHE_HIT "$tmp/external-missing.log"
snapshot_external >"$tmp/after"
cmp "$tmp/before" "$tmp/after"
custom="$tmp/custom"
mkdir -p "$custom" "$tmp/override" "$fixture/bin" "$fixture/tools"
for phase in prep.v2 prepare load verify; do
  mkdir -p "$tmp/files/$phase"
  printf '# ignored\n \t\nGET 5 0key00\n' >"$tmp/files/$phase/worker0.txt"
done
printf 'PUT 5 4key00\n' >>"$tmp/files/load/worker0.txt"
printf '  # ignored\nGET 5 0key01\n' >"$tmp/override/worker7.txt"
cat >"$custom/trace_config.jsonc" <<'JSON'
{
  "phases": {
    "prep.v2": {"trace_dir": "../files/prep.v2"},
    "prepare": {"trace_dir": "../files/prepare"},
    "load": {"trace_dir": "../files/load"},
    "verify": {"trace_dir": "../files/verify"}
  },
  "partition_boundaries": ["key01"],
  "nodes": [{"node_id": 1, "trace_first": 7, "trace_workers": 1, "trace_dir": "../override"}]
}
JSON
custom_args=(--trace-config "$custom/trace_config.jsonc" --skip-ycsb-gen)
resolve_custom=(python3 "$parser" resolve "${custom_args[@]}" --vm-count 2 --trace-workers-per-vm 1)
mv "$tmp/files/verify/worker0.txt" "$tmp/valid-worker.txt"
printf 'UPDATE 5 0key00\n' >"$tmp/files/verify/worker0.txt"
if "${resolve_custom[@]}" --phases verify 2>"$tmp/invalid"; then exit 1; fi
grep -q 'unknown operation' "$tmp/invalid"
mv "$tmp/valid-worker.txt" "$tmp/files/verify/worker0.txt"
"${resolve_custom[@]}" >"$tmp/custom.json"
python3 - "$tmp/custom.json" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
assert data["skip_ycsb_gen"] and not data["has_load_first"]
assert data["selected_phases"] == ["prep.v2", "prepare", "load", "verify"]
assert data["phase_physical_command_counts"] == {"prep.v2": 2, "prepare": 2, "load": 3, "verify": 2}
assert data["physical_trace_command_count"] == 9
assert data["physical_operation_count"] == 6 and data["load_physical_command_count"] == 3
PY
for invalid in . .. -warmup ../x 'prep.v2,prep.v2'; do
  if "${resolve_custom[@]}" --phases="$invalid" 2>"$tmp/invalid"; then exit 1; fi
  grep -Eq 'invalid phase|duplicates' "$tmp/invalid"
done
if "${resolve_custom[@]}" --phases prep.v2 --workloads a 2>"$tmp/invalid"; then exit 1; fi
grep -q 'not allowed with' "$tmp/invalid"
if "${resolve_custom[@]}" --vm-count 3 2>"$tmp/invalid"; then exit 1; fi
grep -q 'invalid partition_boundaries' "$tmp/invalid"
for invalid in '[]' '[""]' '["b","a"]' '["a","a"]' '[3]' '"a"' '["123456789"]'; do
  sed "s/\[\"key01\"\]/$invalid/" "$custom/trace_config.jsonc" >"$custom/bad.jsonc"
  if CXL_KV_BENCH_KEY_BYTES=8 "${resolve_custom[@]}" --trace-config "$custom/bad.jsonc" 2>"$tmp/invalid"; then exit 1; fi
  grep -q 'invalid partition_boundaries' "$tmp/invalid"
done
sed 's/"trace_first": 7/"trace_first": 0/' "$custom/trace_config.jsonc" >"$custom/overlap.jsonc"
cp "$tmp/override/worker7.txt" "$tmp/override/worker0.txt"
if "${resolve_custom[@]}" --trace-config "$custom/overlap.jsonc" 2>"$tmp/invalid"; then exit 1; fi
grep -q 'assigned to both' "$tmp/invalid"
if python3 "$parser" phase --repo-root "$fixture" --phase prep.v2 --vm-count 2 \
    --trace-config "$custom/trace_config.jsonc" 2>"$tmp/invalid"; then exit 1; fi
grep -q 'inside the repository' "$tmp/invalid"
bash "$root/scripts/e2e/run_vm_trace.sh" "${custom_args[@]}" --config "$root/cloudlab/r6615/experiment_config_4_numa_version.jsonc" \
  --dry-run --vms 2 --workers 1 --phases prep.v2 >"$tmp/topology"
grep -q 'records=2 ' "$tmp/topology"
grep -q 'vm_count=2 trace_workers=1 operations=2 selected_phases=prep.v2' "$tmp/topology"

cp "$root"/scripts/e2e/{harness_common.sh,n_vm_ssh_e2e_common.sh,run_vm_trace.sh,tigon_contract.py} "$script_dir/"
cp "$root/$TRACE_RUNNER_SCRIPT" "$root/$TRACE_SUMMARIZER_SCRIPT" "$fixture/tools/"
cp "$root/tools/summarize_e2e_perf.py" "$fixture/tools/"
mkdir -p "$fixture/thirdparty_libs/cxl_kv_bench/scripts"
ln -s "$root/thirdparty_libs/cxl_kv_bench/scripts/histogram_merge.py" "$fixture/thirdparty_libs/cxl_kv_bench/scripts/"
cp "$root/experiment_config_pc.jsonc" "$fixture/"
ln -s "$INFRA_ROOT" "$fixture/thirdparty_libs/cxl_vm_infra"
ln -s thirdparty_libs/cxl_vm_infra/local "$fixture/local"
mkdir -p "$fixture/build/dev/bin"
cp /bin/true "$fixture/build/dev/bin/e2e_trace_runner"
cp /bin/true "$fixture/build/dev/bin/cxl_pool_initer"
cp -a "$fixture/build/dev" "$fixture/build/bench"
cat >>"$script_dir/harness_common.sh" <<'MOCK'
shared_vm_resources_validate() { :; }
harness_acquire_lock() { printf 'lock %s %s\n' "$record_count" "$operation_count" >"$out_dir/capacity"; }
harness_preflight() {
  printf 'preflight %s %s %s\n' "$record_count" "$operation_count" "$2" >>"$out_dir/capacity"
  CXL_SWCC_TRIM_STATUS=OK
}
harness_run_build() { source_fingerprint=fixture; }
harness_validate_participants() { :; }
harness_probe_guest() { echo fixture; }
MOCK
cat >"$fixture/bin/ssh" <<'SSH'
#!/usr/bin/env bash
set -eu
case "$*" in
  *CXLKV_E2E_TRACE_SESSION=1*)
    [[ $* == *TIGON_MODE=prism* && $* == *--tigon_mode=prism* ]] || exit 34
    [[ $* =~ CXLKV_NODE_ID=([0-9]+) ]]
    node=${BASH_REMATCH[1]}
    if [[ -n ${GATE:-} ]]; then
      [[ $* == *CXLKV_E2E_TRACE_LATENCY_HIST=1* && $* == *CXL_KV_BENCH_LATENCY_HIST=1* ]] || exit 5
      if [[ $GATE == all || $node == 1 ]]; then
        echo 'not support: MaxHosts'
        echo "E2E_TRACE_REMOTE_EXIT node=$node rc=0"
        exit 0
      fi
    fi
    echo 'E2E_BARRIER_TIME_US node=0 role=leader'
    index=0
    while IFS=$'\t' read -r phase round sample; do
      if ((index == 0)); then [[ $* == *"CXLKV_E2E_TRACE_PHASE=$phase "* ]]; fi
      fields="index=$index phase=$phase round=$round sample=$sample node=$node"
      echo "E2E_TRACE_PHASE_BEGIN $fields"
      echo "E2E_TRACE_TIME_US phase=$phase node=$node ops=1 duration_us=2 trace_first=$node trace_workers=1 batch_ops=4096"
      echo "E2E_TRACE_OP_LATENCY_HIST phase=$phase node=$node op=GET count=1 max_ns=$((round*100+9)) round=$round index=$index bins=$((round*100))-$((round*100+100)):1"
      echo "E2E_SYSTEM_STATS suite=trace phase=$phase node=$node round=$round index=$index hist=1 vm_rss_bytes=12 hwcc_used_bytes=23 swcc_used_bytes=45 hwcc_bytes=100 swcc_bytes=200 extra_swcc_bytes=0 swcc_free=155 health=ok"
      echo "e2e_trace_runner[node$node]: passed."
      echo "E2E_TRACE_PHASE_DONE $fields elapsed_ms=1"
      index=$((index+1))
    done
    ((index > 0))
    echo "E2E_TRACE_REMOTE_EXIT node=$node rc=0" ;;
  *ldd*) echo warm >>"$CACHE_LOG" ;;
  *cxl_pool_initer*|*n_vm_e2e_guest_pids*|*'-O exit'*) exit 0 ;;
  *) echo "unexpected mock SSH" >&2; exit 9 ;;
esac
SSH
cat >"$fixture/bin/clear" <<'SH'
#!/usr/bin/env bash
echo "$*" >>"$CACHE_LOG"
SH
chmod +x "$fixture/bin/"*
export CACHE_LOG="$tmp/clear.log" CXLKV_N_VM_E2E_CLEAR_CACHES_SCRIPT="$fixture/bin/clear"
run_custom() {
  local dest=$1
  shift
  PATH="$fixture/bin:$PATH" CXLKV_N_VM_E2E_FAST_POOL_RESET=0 CXLKV_SYNC_FILES_BINARY=/bin/true \
    bash "$script_dir/run_vm_trace.sh" --config "$fixture/${pc#"$root/"}" "${custom_args[@]}" \
    --execute --tigon-mode prism --out-dir "$dest" --vms 2 --workers 1 --rounds 2 --total-timeout 60 "$@" >"$tmp/custom.out" || {
      cat "$tmp/custom.out" >&2
      find "$dest" -name '*.log' -type f -exec tail -n 15 {} + >&2
      return 1
    }
  grep -q "${expected_status:-CHECK_CLEAN}" "$tmp/custom.out"
}
export CXL_KV_BENCH_LATENCY_HIST=1
run_custom "$tmp/once" --phases prepare,load,verify --load-policy once
grep -qx 'lock 3 4' "$tmp/once/capacity"
grep -qx "preflight 3 4 $(harness_min_swcc_mb trace 3 32 32 2 1)" "$tmp/once/capacity"
python3 - "$tmp/once" "$payload" "$fixture/tools" <<'PY'
import json, sys
from pathlib import Path
out, payload, helpers = map(Path, sys.argv[1:])
sys.path.insert(0, str(helpers))
from summarize_e2e_trace_rounds import read_session_plan
plans = sorted(out.glob("session_runs/*/plan.tsv"))
assert len(plans) == 1
assert [r["phase"] for r in read_session_plan(plans[0])] == ["prepare", "load", "verify"] * 2
assert "PHASE=prepare\n" in plans[0].with_name("session.env").read_text()
meta = json.loads((out / "run_meta.json").read_text())
summary = json.loads((out / "e2e_trace_summary.json").read_text())
assert len(summary["system_stats"]) == 12
assert {row["session_index"] for row in summary["system_stats"]} == {1}
assert {row["health"] for row in summary["system_stats"]} == {"ok"}
for h in summary["latency_summary_ns"]:
    assert (h["count"],h["p50"],h["p9999"],h["max"]) == (4,200,300,209)
assert meta["record_count"] == 3 and meta["operation_count"] == 4
assert meta["physical_trace_command_count"] == 7 and meta["trace_manifest"] is None
assert meta["phase_physical_command_counts"] == {"prepare": 2, "load": 3, "verify": 2}
assert meta["skip_ycsb_gen"] and not meta["has_load_first"]
config = json.loads((payload / "trace_config.jsonc").read_text())
assert config["trace_workers_per_vm"] == 1 and config["batch_ops"] == 4096
assert config["phase_barrier_base_port"] == 31000 and config["value_seed"] == 4851300051586183745
assert config["partition_boundaries"] == ["key01"]
assert len(meta["partition_boundaries_sha256"]) == 64 and meta["tigon_mode"] == "prism"
assert config["nodes"] == [{"node_id": 1, "trace_first": 7, "trace_workers": 1}]
for index, name in enumerate(("prepare", "load", "verify")):
    directory = f"phase_{index:03d}"
    assert config["phases"][name] == {"trace_dir": directory, "ops": ["GET","PUT"] if name == "load" else ["GET"]}
    assert sorted(p.name for p in (payload / directory).iterdir()) == ["worker0.txt", "worker7.txt"]
    assert (payload / directory / "worker7.txt").read_bytes().endswith(b"GET 5 0key01\n")
    assert (payload / directory / "worker0.txt").read_bytes() == (out.parent / "files" / name / "worker0.txt").read_bytes()
for invalid in (".", "..", "-warmup", "a/b"):
    path = out / "bad.tsv"
    path.write_text(f"{invalid}\t1\tmeasured\n")
    try:
        read_session_plan(path)
    except ValueError:
        continue
    raise AssertionError(invalid)
PY
run_custom "$tmp/dotted" --phases prep.v2,verify --load-policy per-workload --record-count 13 --operation-count 11
grep -qx 'lock 13 11' "$tmp/dotted/capacity"
for round in 001 002; do
  [[ $(cut -f1 "$tmp/dotted/session_runs/$round/plan.tsv" | paste -sd,) == prep.v2,verify ]]
  grep -qx 'PHASE=prep.v2' "$tmp/dotted/session_runs/$round/session.env"
done
printf 'DELETE 5 0key01\n' >"$tmp/override/worker7.txt"
rejected=$(bash "$script_dir/run_vm_trace.sh" --config "$fixture/${pc#"$root/"}" "${custom_args[@]}" \
  --dry-run --workers 1 --phases prep.v2,verify)
[[ $rejected == *selected_phases=prep.v2,verify* ]]
printf 'GET 5 0key01\n' >"$tmp/override/worker7.txt"
export GATE=all CXL_KV_BENCH_LATENCY_HIST=1 CXLKV_E2E_TRACE_LATENCY_HIST=1
expected_status=NOT_SUPPORT
gate_args=(--profile production --phases prep.v2,verify --rounds 1 --value-size-bytes 256)
unset CXLKV_N_VM_E2E_CLEAR_CACHES
run_custom "$tmp/gated" "${gate_args[@]}"
[[ $(wc -l <"$CACHE_LOG") == 4 ]]
python3 - "$tmp/gated" "$payload" "$fixture" <<'PY'
import hashlib, json, sys
from pathlib import Path
out, payload, fixture = map(Path, sys.argv[1:])
for path in ["run_result.json","e2e_trace_summary.json"]:
    assert json.loads((out/path).read_text())["status"] == "NOT_SUPPORT"
meta = json.loads((out/"run_meta.json").read_text())
assert meta["value_size_bytes"] == 256 and meta["latency_hist"] == 1
config = json.loads((payload/"trace_config.jsonc").read_text())
for phase in ["prep.v2","verify"]:
    assert config["phases"][phase]["ops"] == meta["phase_op_kinds"][phase] == ["GET"]
    assert meta["trace_contract"]["phase_op_kinds"][phase] == ["GET"]
PY
: >"$CACHE_LOG"
export CXLKV_N_VM_E2E_CLEAR_CACHES=0
run_custom "$tmp/skip-clear" "${gate_args[@]}"
[[ ! -s $CACHE_LOG ]]
grep -q 'TRACE_CACHE_CLEAR status=skipped' "$tmp/skip-clear/session_runs/001/runner.log"
if GATE=partial run_custom "$tmp/partial" "${gate_args[@]}" 2>"$tmp/partial.err"; then exit 1; fi
grep -q 'partial not support' "$tmp/partial.err"
echo TRACE_GATE_OK
cp "$root/scripts/e2e/run_vm_e2e.sh" "$script_dir/"
echo "n_vm_e2e_stop_guests_and_check_ports() { :; }" >>"$script_dir/n_vm_ssh_e2e_common.sh"
for node in 0 1; do cp /bin/true "$fixture/build/bench/bin/vm${node}_e2e_kv_bench"; done
cat >>"$script_dir/harness_common.sh" <<'MOCK'
harness_acquire_lock() { :; }
harness_preflight() { CXL_SWCC_TRIM_STATUS=OK; }
harness_probe_matches() { :; }
harness_record_probe_meta() { :; }
harness_state_matches() { :; }
MOCK
cat >"$fixture/bin/ssh" <<'SSH'
#!/usr/bin/env bash
set -eu
case "$*" in
  *CXLKV_NODE_ID=*)
    [[ $* == *TIGON_MODE=prism* && $* == *--tigon_mode=prism* && $* == *--owner-local-read* ]] || exit 35
    [[ $* == *CXLKV_E2E_KV_BENCH_LATENCY_HIST=1* && $* == *CXLKV_E2E_KV_BENCH_KEY_BYTES=8* &&
       $* == *CXLKV_E2E_KV_BENCH_VALUE_BYTES=256* && $* == *CXL_KV_BENCH_LATENCY_HIST=1* &&
       $* == *CXLKV_E2E_TRACE_LATENCY_HIST=1* ]] || exit 33
    if [[ $GATE == partial && $* == *CXLKV_NODE_ID=0* ]]; then
      echo "vm0_e2e_kv_bench: passed."
    else
      echo "not support: put"
    fi ;;
  *cxl_pool_initer*|*n_vm_e2e_guest_pids*|*'-O exit'*) exit 0 ;;
  *) exit 9 ;;
esac
SSH
export CXLKV_E2E_KV_BENCH_LATENCY_HIST=1 CXLKV_E2E_KV_BENCH_KEY_BYTES=8 CXLKV_E2E_KV_BENCH_VALUE_BYTES=256
for gate in all partial; do
  dest="$tmp/kv-$gate"
  rc=0
  PATH="$fixture/bin:$PATH" CXLKV_N_VM_E2E_FAST_POOL_RESET=0 GATE="$gate" \
    bash "$script_dir/run_vm_e2e.sh" --config "$fixture/${pc#"$root/"}" --suite kv_bench \
      --profile production --execute --tigon-mode prism --owner-local-read --out-dir "$dest" >"$tmp/kv.log" 2>&1 || rc=$?
  if [[ $gate == all ]]; then
    if ((rc)); then cat "$tmp/kv.log" "$dest/logs/runner.log" >&2; exit 1; fi
    grep -q NOT_SUPPORT "$dest/run_result.json"
    grep -q NOT_SUPPORT "$dest/e2e_kv_bench_summary.json"
    grep -q '"value_size_bytes": 256' "$dest/run_meta.json"
  else
    [[ $rc == 125 ]]
    grep -q HARNESS_INVALID "$dest/run_result.json"
    grep -q 'partial not support' "$dest/logs/runner.log"
  fi
done
echo KV_GATE_OK
echo DELETE_GENERATION_OK
echo EXTERNAL_TRACE_SEQUENCE_OK
echo TIGON_TRACE_CONTRACT_OK
