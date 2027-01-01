#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$script_dir/../.." && pwd)"
export CXLKV_PROJECT_ROOT="$root"
unset CXL_VM_INFRA_ROOT CXL_FIXED_LATENCY_JSONC CXL_FIXED_LATENCY_REMOTE_PATH
source "$script_dir/harness_common.sh"

unset CXLKV_PERF_INSTR CXLKV_N_VM_E2E_BUILD_BIN_REL
tmp="$(mktemp -d "/tmp/tigon-harness-test.XXXXXX")"
trap 'rm -rf -- "$tmp"' EXIT

elf="$tmp/minimal"
printf "int main(void) { return 0; }\n" | cc -x c - -o "$elf"

first="$(harness_closure_manifest "$tmp/runtime" profile-a "$tmp/closure-a" "$elf")"
second="$(harness_closure_manifest "$tmp/runtime" profile-a "$tmp/closure-b" "$elf")"
[[ "$first" == *CLOSURE_CACHE_MISS* && "$second" == *CLOSURE_CACHE_HIT* ]]
cp -- "$elf" "$tmp/changed.elf"
printf '\0' >>"$tmp/changed.elf"
third="$(harness_closure_manifest "$tmp/runtime" profile-a "$tmp/closure-c" "$tmp/changed.elf")"
[[ "$third" == *CLOSURE_CACHE_MISS* ]]
set_changed="$(harness_closure_manifest "$tmp/runtime" profile-a-set "$tmp/closure-set" "$elf" "$tmp/changed.elf")"
[[ "$set_changed" == *CLOSURE_CACHE_MISS* ]]

freeze_elf="$tmp/freeze.elf"; printf 'pre-build\n' >"$freeze_elf"; before_sha="$(harness_hash_file "$freeze_elf")"
printf 'post-build\n' >"$freeze_elf"; after_sha="$(harness_hash_file "$freeze_elf")"
harness_manifest "$tmp/freeze.manifest" "$freeze_elf"
grep -q "^$after_sha  " "$tmp/freeze.manifest"; ! grep -q "^$before_sha  " "$tmp/freeze.manifest"

unset CXL_KV_BENCH_KEY_BYTES CXL_KV_BENCH_VALUE_BYTES CXL_KV_BENCH_LATENCY_HIST
unset CXLKV_E2E_KV_BENCH_KEY_BYTES CXLKV_E2E_KV_BENCH_VALUE_BYTES E2E_VALUE_SIZE_BYTES
export TIGON_MODE=original
selector=cloudlab/c6525_100g/experiment_config_1_numa_functional.jsonc
export CXLKV_EXPERIMENT_CONFIG_JSONC=$selector
bash "$script_dir/test_remote_env.sh"
for entry in run_vm_e2e.sh run_vm_trace.sh; do
  for options in '--vms 17' '--workers 64' '--vms 16 --workers 33'; do
    plan=$(bash "$script_dir/$entry" --dry-run $options)
    [[ $plan == 'not support: '*status=NOT_SUPPORT ]]
  done
done
plan=$(bash "$script_dir/run_vm_trace.sh" --dry-run --workloads delete)
[[ $plan == *selected_phases=load,delete* ]]
plan=$(bash "$script_dir/run_vm_e2e.sh" --dry-run --workload large --vms 2 --workers 1)
[[ $plan == *extra_swcc_size_mb=0* ]]
plan=$(bash "$script_dir/run_vm_trace.sh" --tigon-mode prism --dry-run --workloads a,delete)
[[ $plan == *tigon_mode=prism*extra_swcc_size_mb=0*selected_phases=load,workloada,delete* ]]
echo WORKER_AND_DELETE_GATE_OK

foreground_workers=2 vm_count=4
[[ $(harness_min_swcc_mb small 262144 32 8) == 240 ]]
[[ $(harness_min_swcc_mb small 262144 33 8) == 272 ]]
[[ $(harness_min_swcc_mb large 16384) == 288 ]]
if harness_min_swcc_mb large 100 65536 32 2>/dev/null; then exit 1; fi
start=$(n_vm_e2e_now_ms)
(( $(harness_now_ms) >= start ))
echo '{}' >"$tmp/time.json"
for ms in 0 1 -1 null 0.5; do
  echo '{"kind":"pool_reset","status":"success","count":1,"elapsed_ms":'"$ms"'}' >"$tmp/resets"
  if harness_record_pool_reset_meta "$tmp/time.json" "$tmp/resets" 1; then
    [[ $ms == 0 || $ms == 1 ]]
  else
    [[ $ms != 0 && $ms != 1 ]]
  fi
done
echo MONOTONIC_POOL_RESET_OK
echo TIGON_MIN_SWCC_OK

mkdir "$tmp/session-logs"
split_session() {
  local index=$1 phase=$2
  printf 'load\t1\tmeasured\n%s\t1\tmeasured\n' "$phase" >"$tmp/plan"
  python3 "$root/$TRACE_SUMMARIZER_SCRIPT" --session-plan "$tmp/plan" --session-log-dir "$tmp/session-logs" \
    --trace-run-root "$tmp/trace-runs" --session-index "$index" --vm-count 2 --reset-pool 1 --events "$tmp/events"
}
for node in 0 1; do
  index=0
  for phase in load workloada; do
    fields="index=$index phase=$phase round=1 sample=measured node=$node"
    echo "E2E_TRACE_PHASE_BEGIN $fields"
    echo "E2E_TRACE_TIME_US phase=$phase node=$node ops=3 duration_us=7 trace_first=$node trace_workers=1 batch_ops=64"
    echo "e2e_trace_runner[node$node]: passed."
    echo "E2E_TRACE_PHASE_DONE $fields elapsed_ms=1"
    index=1
  done >"$tmp/session-logs/e2e_trace_session_node$node.log"
done
split_session 1 workloada >"$tmp/normal"
echo 'not support: MaxHosts' >"$tmp/session-logs/e2e_trace_session_node1.log"
if split_session 2 delete 2>"$tmp/partial"; then exit 1; fi
grep -q 'partial not support' "$tmp/partial"
[[ $(harness_classify_status 1) == HARNESS_INVALID ]]
echo 'not support: MaxHosts' >"$tmp/session-logs/e2e_trace_session_node0.log"
split_session 2 delete >"$tmp/refused"
grep -qx NOT_SUPPORT "$tmp/refused"
summary=(python3 "$root/$TRACE_SUMMARIZER_SCRIPT" --out-dir "$tmp")
[[ $("${summary[@]}" --events "$tmp/events") == CHECK_CLEAN ]]
tail -2 "$tmp/events" >"$tmp/refused-events"
[[ $("${summary[@]}" --events "$tmp/refused-events") == NOT_SUPPORT ]]
python3 - "$tmp/events" <<'PY'
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1])]
assert [(r["phase"], r["status"]) for r in rows] == [
    ("load", "CHECK_CLEAN"), ("workloada", "CHECK_CLEAN"), ("load", "NOT_SUPPORT"), ("delete", "NOT_SUPPORT")]
PY
echo TIGON_MIXED_SESSION_OK

fixture="$tmp/tigon"
export TIGON_TEST_ROOT="$root"
mkdir -p "$fixture/thirdparty_libs" "$fixture/tools" "$fixture/scripts" "$fixture/基线性能"
cp "$root"/{.gitignore,experiment_config*.jsonc} "$fixture/"
cp "$root"/tools/{*.py,*.sh,trace_config_example.jsonc} "$fixture/tools/"
cp -r "$root/scripts/e2e" "$fixture/scripts/"
cp "$root"/scripts/*.{sh,py,fish} "$fixture/scripts/"
cp "$root/CMakePresets.json" "$fixture/"
sed -i 's/source = repository_identity(ROOT)/source = read(ROOT \/ "identity.json")/' "$fixture/scripts/e2e/baseline_summary.py"
cp "$root/基线性能/示例.md" "$fixture/基线性能/"
for module in cxl_vm_infra cxl_kv_bench; do
  mkdir "$fixture/thirdparty_libs/$module"
  git -C "$root/thirdparty_libs/$module" archive HEAD | tar -x -C "$fixture/thirdparty_libs/$module"
done
for module in latency_sim cxl_shm_runtime; do
  ln -s "$root/thirdparty_libs/$module" "$fixture/thirdparty_libs/$module"
done
for dir in cloudlab local xz_scripts; do
  ln -s "thirdparty_libs/cxl_vm_infra/$dir" "$fixture/$dir"
done
for preset in bench bench-sim; do
  mkdir -p "$fixture/build/$preset/bin"
  for bin in vm0_e2e_kv_bench vm1_e2e_kv_bench cxl_pool_initer e2e_trace_runner; do
    cp "$elf" "$fixture/build/$preset/bin/$bin"
  done
done
export CXLKV_PROJECT_ROOT="$fixture" CXL_VM_PROJECT_ROOT="$fixture"
root=$fixture
script_dir=$fixture/scripts/e2e
cd "$fixture"
source "$script_dir/harness_common.sh"
export PYTHONPATH="$script_dir"
python3 - "$root" <<'PY'
import sys
from pathlib import Path
from baseline_summary import repository_identity, git_output, storage_only, file_sha
import os
from unittest.mock import patch
from tigon_contract import slab_estimate
root = Path(sys.argv[1])
actual = Path(os.environ["TIGON_TEST_ROOT"])
import json
(root / "identity.json").write_text(json.dumps(repository_identity(actual)))
assert slab_estimate("large",1000000,1000,32,4,2)["row_bytes"] == 2048
for module in ("cxl_vm_infra", "cxl_kv_bench"):
    path = "thirdparty_libs/" + module
    repo = root / path
    sha = git_output(actual / path, "rev-parse", "HEAD").decode().strip()
    def inspect(_, *args):
        return git_output(actual / path, "--work-tree=" + str(repo), *args)
    def dirty(expected=sha):
        with patch("baseline_summary.git_output", inspect), patch("baseline_summary.storage_only", lambda _, status: storage_only(repo, status)):
            return repository_identity(actual, path, expected)["repo_dirty"]
    assert not dirty() and dirty("0" * 40)
    if module == "cxl_vm_infra":
        file = repo / "cloudlab/c6525_100g/experiment_config_1_numa_functional.jsonc"
        assert file.resolve().is_relative_to(root)
        original = file.read_text()
        file.write_text(original.replace("/dev/nvme1n1p2", "/dev/nvme0n1p2"))
        assert file.read_text() != original and not dirty()
        file.write_text(file.read_text() + "\n")
        assert dirty()
        file.write_text(original.replace("/dev/nvme1n1p2", "/dev/nvme0n1p2"))
    else:
        file = repo / "CMakeLists.txt"
        original = file.read_text()
        file.write_text(original + "\n")
        assert dirty()
        file.write_text(original)
    extra = repo / "extra-file"
    extra.touch()
    with patch("baseline_summary.file_sha", lambda p: file_sha(repo / p.name)):
        assert dirty()
    extra.unlink()
    assert not dirty()
print("TIGON_SUBMODULE_IDENTITY_OK")
PY

mkdir -p .cxlkv/e2e/derived_configs
HARNESS_DERIVED_DIR=$fixture/.cxlkv/e2e/derived_configs
one=$(harness_derive_config "$fixture/$selector" "" "" 64)
two=$(harness_derive_config "$fixture/$selector" "" "" 64)
[[ $one != "$two" ]]
python3 - "$two" <<'PY'
from pathlib import Path
import json, sys
p = Path(sys.argv[1])
d = json.loads(p.read_text())
del d["shared_memory"]["swcc_size_mb"]
p.write_text(json.dumps(d))
PY
harness_write_common_meta "$tmp/first.json" tigon trace production 7 "$one" source latency refreshed
harness_write_common_meta "$tmp/run_meta.json" tigon trace production 7 "$two" source latency refreshed
[[ $(harness_hash_file "$one") != "$(harness_hash_file "$two")" ]]
python3 - "$tmp" <<'PY'
from pathlib import Path
import json, sys
root = Path(sys.argv[1])
assert json.loads((root/"first.json").read_text())["config_sha256"] == json.loads((root/"run_meta.json").read_text())["config_sha256"]
PY
echo TIGON_CONFIG_SHA_OK

export TEST_NUMA_ROOT=$tmp/memory
mkdir -p "$TEST_NUMA_ROOT/node0"
set_capacity() {
  printf 'MemAvailable: %s kB\n' "$(($1 * 1024))" >"$TEST_NUMA_ROOT/meminfo"
  printf 'MemFree: %s kB\nActive(file): 0 kB\nInactive(file): 0 kB\nSReclaimable: 0 kB\n' "$(($1 * 1024))" >"$TEST_NUMA_ROOT/node0/meminfo"
}
cat >>"$script_dir/harness_common.sh" <<'SH'
python3() {
  case $1 in
    */numa_swcc_preflight.py|*/check_host_memory.py)
      command python3 "$@" --sys-node-root "$TEST_NUMA_ROOT" --proc-meminfo "$TEST_NUMA_ROOT/meminfo" ;;
    *) command python3 "$@" ;;
  esac
}
SH
set_capacity 131072
cat >"$tmp/layout" <<'SH'
#!/usr/bin/env bash
echo '{"metadata_bytes":4096,"hwcc_slabs":1,"swcc_slabs":1}'
SH
chmod +x "$tmp/layout"
bash "$script_dir/run_hwcc_matrix.sh" --dry-run --layout-check-bin "$tmp/layout" >"$tmp/matrix" 2>"$tmp/preflight" || { cat "$tmp/preflight"; exit 1; }
[[ $(awk '$2=="|" && $1+0 {print $7}' "$tmp/matrix" | paste -sd,) == 0,0,0,0,0,0 ]]
grep -q 'PASS=6 NOT_SUPPORT=0 FAIL=0' "$tmp/matrix"
set_capacity 1200
bash "$script_dir/run_hwcc_matrix.sh" --dry-run --hwcc-sizes 1024 --layout-check-bin "$tmp/layout" >"$tmp/rejected" 2>"$tmp/reason"
grep -q 'PASS=0 NOT_SUPPORT=1 FAIL=0' "$tmp/rejected"
grep -q 'not support:' "$tmp/reason"
set_capacity 49152
bash "$script_dir/run_baseline_perf.sh" --dry-run --out-dir "$tmp/trimmed" --only small-hwcc >"$tmp/plan" 2>"$tmp/trim-log"
python3 - "$tmp/trimmed/baseline_state.json" <<'PY'
import json, sys
state = json.load(open(sys.argv[1]))
assert state["environment"]["shared_memory"]["swcc_size_mb"] == state["small_hwcc_shared_memory"]["swcc_size_mb"] == 47872, state["environment"]["shared_memory"]
assert state["node_config_rel"] == "cloudlab/c6525_100g/experiment_config_1_numa_functional.jsonc"
PY
set_capacity 131072
echo TIGON_MATRIX_OK

python3 - "$tmp" "$root" <<'PY'
import json, os, shutil, subprocess, sys
from pathlib import Path
tmp, root = map(Path, sys.argv[1:])
sys.path.insert(0, str(root / "scripts/e2e"))
from baseline_summary import jobs, plan, file_sha, read, write, SIM_FIELDS, phase_name_for_workload, archive_sha, summarize
driver = root / "scripts/e2e/run_baseline_perf.sh"
summarizer = root / "tools/summarize_e2e_perf.py"
full, steps = tmp / "all", tmp / "steps"


def run(out, *args, error=None):
    result = subprocess.run(["bash", driver, "--dry-run", "--out-dir", out,
                             "--microbench-rounds", "2", "--ycsb-rounds", "2", *args],
                            capture_output=True, text=True)
    if error:
        assert result.returncode and error in result.stderr, (error, result)
    else:
        assert result.returncode == 0, result.stderr
    return result.stdout


commands = run(full)
assert commands.count("HIST=") == 14 and commands.count("--preset bench-sim") == 2
assert commands.count("--workloads a,b,c,d,e,f,a-uniform,delete") == 2
assert commands.count("--load-policy per-workload") == 6
assert "暂未测试" in (full / "baseline_summary.md").read_text()
state = read(full / "baseline_state.json")
assert state["regular_config_sha256"] != state["small_hwcc_config_sha256"]
assert {"cxl_kv_bench", "cxl_shm_runtime", "latency_sim", "cxl_vm_infra"} <= set(state["submodule_sha"]) and all(len(s) == 40 for s in state["submodule_sha"].values())
assert state["node_config_rel"] == "cloudlab/c6525_100g/experiment_config_1_numa_functional.jsonc"
assert state["small_hwcc_config_sha256"] == read(tmp/"run_meta.json")["config_sha256"]
assert state["environment"]["shared_memory"]["swcc_size_mb"] == state["small_hwcc_shared_memory"]["swcc_size_mb"]
nodes = state["vm_count"]
shutil.copytree(full, steps)
def make_manifest(workloads):
    trace = tmp / ("trace-" + "-".join(workloads))
    hashes = {}
    for phase in ["load", *(phase_name_for_workload(w) for w in workloads)]:
        (trace / phase).mkdir(parents=True, exist_ok=True)
        hashes[phase] = {}
        for i in range(nodes * len(state["environment"]["guest_cpu"]["foreground"])):
            worker = trace / phase / f"worker{i}.txt"
            worker.write_text("DELETE 1 0x\n" if phase == "delete" else "PUT 1 32x\n")
            hashes[phase][worker.name] = file_sha(worker)
    manifest = trace / "trace_manifest.json"
    write(manifest, dict(phase_worker_sha256=hashes, source_trace_config_sha256=state["trace_config_sha256"],
                         record_count=state["ycsb_record_count"], operation_count=state["ycsb_operation_count"],
                         workloads=workloads, value_size_bytes=32, request_distribution="zipfian",
                         delete_proportion="1.0", vm_count=nodes))
    return manifest, hashes


def log(phase, hist, rnd, node, micro, sim, index):
    extra = 0
    op = "PUT" if phase in ("fill", "hotread_fill", "load", "update") else "DELETE" if phase == "delete" else "GET"
    duration = 10 * rnd + node + (index if phase == "load" else 0)
    if micro:
        tag = "E2E_KV_BENCH"
        text = f"{tag}_PHASE_TIME_US node={node} phase={phase} duration_us={duration} op_count=10000\n"
    else:
        tag = "E2E_TRACE"
        text = (f"{tag}_TIME_US phase={phase} node={node} ops=10000 duration_us={duration} "
                f"trace_first={node} trace_workers=1 batch_ops=4096\ne2e_trace_runner[node{node}]: passed.\n")
    if hist:
        slow = rnd == 2 and node == nodes - 1
        bins = "100-200:9000,200-300:900,300-400:90,400-500:10" if slow else "0-100:10000"
        text += (f"{tag}_OP_LATENCY_HIST phase={phase} node={node} op={op} count=10000 "
                 f"max_ns={499 if slow else 99} round={rnd} index=0 bins={bins}\n")
    text += (f"E2E_SYSTEM_STATS suite={tag} phase={phase} round={rnd} index=0 node={node} hist={hist} "
             f"vm_rss_bytes=9 hwcc_bytes=88 swcc_bytes=100 extra_swcc_bytes={extra} hwcc_used_bytes=44 "
             f"swcc_used_bytes=4 swcc_free={96 if phase == 'delete' else 80} health=ok "
             f"tigon_mode=original partition_boundaries_sha256={meta['partition_boundaries_sha256']} "
             f"delete_requests_total=2 delete_succeeded_total={int(node == 0)} delete_not_found_total={2-int(node == 0)} "
             "move_out_count=4 migration_rpc_count=6 scc_clwb_count=7 scc_clflush_count=2 phase_start_sync_us=1")
    if sim:
        text += "".join(f" {k}=0 phase_{k}={0 if phase == 'workloadc' else 10000*(i+1)}" for i,k in enumerate(SIM_FIELDS))
    return text + "\n"


for job in jobs(2, 2):
    name, hist, rounds, workloads, small = job
    micro = name.startswith("microbench/")
    sim = name.startswith("cacheline/")
    wl = workloads[0]
    preset = "bench-sim" if sim else "bench"
    path = full / "chapters" / name
    path.mkdir(parents=True)
    manifest, hashes = make_manifest(workloads if not micro else ["a"])
    meta = dict(profile="production", build_preset=preset, rounds=rounds, latency_hist=hist, vm_count=nodes,
                participant_elf_sha256={k:v for k,v in state["participant_elf_sha256"][preset].items()
                                        if k == "cxl_pool_initer" or ("kv_bench" in k) == micro},
                config_sha256=state["small_hwcc_config_sha256" if small else "regular_config_sha256"],
                tigon_mode=state["tigon_mode"],
                partition_boundaries_sha256=state["partition_boundaries_sha256"][wl if micro else "trace"],
                load_policy="once" if micro else "per-workload", warmup_rounds=0, fixed_latency_enabled=0,
                fixed_latency_sha256="none", workload=wl, workloads=workloads,
                record_count=state["microbench_record_counts"][wl] if micro else state["ycsb_record_count"],
                operation_count=state["ycsb_operation_count"], value_size_bytes=32, request_distribution="zipfian",
                delete_proportion="1.0", trace_manifest=str(manifest), trace_manifest_sha256=file_sha(manifest),
                phase_worker_sha256=hashes)
    if micro:
        meta.update(key_size_bytes=32 if wl == "large" else 8, value_size_bytes=1000 if wl == "large" else 8)
    write(path/"run_meta.json", meta)
    write(path/"run_result.json", {"status":"CHECK_CLEAN"})
    events = []
    for index, session in enumerate(plan(job), 1):
        rnd = session["round"]
        events.append(dict(kind="pool_reset", elapsed_ms=0, count=1, status="success", round=rnd))
        for k, phase in enumerate(session["phases"]):
            logs = path/"round_logs"
            if not micro:
                logs = path/"trace_runs"/f"{index}-{k}"/"round_logs"
                events.append(dict(kind="trace_phase", session_index=index, phase_index=k, phase=phase,
                                   round=rnd, reset_pool=k == 0, sample="measured", status="CHECK_CLEAN",
                                   exit_code=0, out_dir=str(logs.parent)))
            logs.mkdir(parents=True, exist_ok=True)
            for node in range(nodes):
                with (logs/f"run_{rnd:03d}_ok_node{node}.log").open("a") as stream:
                    stream.write(log(phase, hist, rnd, node, micro, sim, index))
    write(path/"actual_events.jsonl", "".join(json.dumps(e)+"\n" for e in events))
    if micro and wl == "small":
        subprocess.run(["python3", summarizer, "--suite", "kv_bench", logs, "--out-dir", path], check=True)
        result = read(path/"e2e_kv_bench_summary.json")
        assert len(result["system_stats"]) == 4*nodes
        assert result["throughput"]["fill"]["cluster_throughput_ops_s"] == 2*nodes*10000*1e6/(28+2*nodes)
        if hist:
            h = result["latency_summary_ns"][0]
            assert len(h["bins"]) == 2981 and h["count"] == 2*nodes*10000
            assert [h[k] for k in ("p50","p99","p999","p9999","max")] == [100,300,400,500,499]
        else:
            assert not result["latency_summary_ns"]
print("KV_HISTOGRAM_MERGE_OK")
run(full)
for chapter in ("cacheline","small_hwcc","ycsb","microbench"):
    shutil.copytree(full/"chapters"/chapter, steps/"chapters"/chapter)
    run(steps, "--only", chapter.replace("_","-"))
subprocess.run(["python3", driver.with_name("baseline_summary.py"), "--out-dir", steps], check=True)
for suffix in ("json","md"):
    file = "baseline_summary." + suffix
    assert (full/file).read_bytes() == (steps/file).read_bytes(), file
summary = read(full/"baseline_summary.json")
md = (full/"baseline_summary.md").read_text()
id_state = summary["identity"]
assert f'| 节点类型与配置 overlay | {id_state["node_config_rel"]} |' in md
assert f'| 实测代码完整 40 位 commit SHA | {id_state["repo_commit_sha"]}' in md
assert f'| `latency_sim` SHA | {id_state["submodule_sha"]["latency_sim"]} |' in md
assert f'| 阶段 2 起 `cxl_kv_bench` SHA | {id_state["submodule_sha"]["cxl_kv_bench"]} |' in md
assert "Load (A)" in md and "Load (Delete)" in md and "tigon_mode=original" in md
assert len(summary["identity"]["completed"]) == 14
assert len(summary["delete_audit"]) == 4 and all(r["delta_bytes"] == 16 for r in summary["delete_swcc_free_delta_bytes"])
assert "migration_rpc_count" in md
assert len(summary["chapters"]["cacheline"]["system_stats"]) == 4 * nodes
assert all(r["phase_barrier_extra_delta"]["sim_hwcc_read"] == r["phase_sim_hwcc_read"]
           for r in summary["chapters"]["cacheline"]["system_stats"])
run(steps, "--tigon-mode", "prism", error="tigon_mode")
load = summary["chapters"]["ycsb"]["throughput"][0]
assert load["ops_sum"] == 16*nodes*10000 and load["duration_us_sum"] == 16*(15+nodes-1)+136
for row in summary["chapters"]["cacheline"]["counters"]:
    assert [row["per_op"][k] for k in SIM_FIELDS] == ([0]*15 if row["workload"] == "C" else list(range(1,16)))
assert len(summary["chapters"]["cacheline"]["counters"]) == 4
print("BASELINE_BYTE_EQUIVALENCE_OK")
for name, phase, before, after, error in [
    ("ycsb/hist0", "delete", "delete_succeeded_total=1", "delete_succeeded_total=2", "delete totals"),
    ("ycsb/hist0", "delete", "swcc_free=96", "swcc_free=80", "delete_swcc_free_delta_bytes"),
    ("cacheline/regular_ace", "workloadc", " sim_hwcc_read=0", " sim_hwcc_read=1", "phase_sim"),
]:
    folder = full / "chapters" / name
    job = next(j for j in jobs(2, 2) if j[0] == name)
    path = next(p for p in folder.glob("trace_runs/*/round_logs/*node0.log") if f"phase={phase} " in p.read_text())
    saved = path.read_text()
    assert before in saved
    path.write_text(saved.replace(before, after))
    try:
        summarize(full, dict(id_state, completed={name: archive_sha(folder)}), [job])
    except ValueError as exc:
        assert error in str(exc), exc
    else:
        raise AssertionError(error)
    finally:
        path.write_text(saved)
print("BASELINE_COUNTER_REJECTION_OK")
worker = tmp / "trace-a/load/worker0.txt"
original = worker.read_bytes()
worker.write_bytes(b"changed")
run(steps, error="phase_worker_sha256")
worker.write_bytes(original)
path = steps/"chapters/ycsb/hist0"
for key, value in (("tigon_mode","prism"), ("partition_boundaries_sha256","changed"), ("load_policy","once"), ("warmup_rounds",1)):
    p = path/"run_meta.json"
    original = p.read_bytes()
    write(p, dict(read(p), **{key:value}))
    run(steps, error=key)
    p.write_bytes(original)
p = path/"run_result.json"
saved = p.read_bytes()
write(p, {"status":"NOT_SUPPORT"})
run(steps, error="incomplete run")
p.write_bytes(saved)
p = path/"actual_events.jsonl"
events = p.read_text().splitlines(keepends=True)
events[1],events[2] = events[2],events[1]
p.write_text("".join(events))
run(steps, error="canonical_session_plan_sha256")
print("BASELINE_IDENTITY_REJECTION_OK")
PY
printf 'TIGON_HARNESS_CONTRACT_OK\n'
