#!/usr/bin/env python3
import json
import os
import subprocess
import tempfile
from pathlib import Path

from tigon_contract import partition_sha
from trace_contract import ecg

ROOT = Path(__file__).resolve().parents[2]
RUNNER = ROOT / "build/dev/bin/e2e_trace_runner"


def main(directory):
    overlay = ecg.load_jsonc(ROOT / os.environ["CXLKV_EXPERIMENT_CONFIG_JSONC"])
    base = ecg.load_jsonc(ROOT / "experiment_config.jsonc")
    pool = directory / "pool"
    base["shared_memory"].update(size_mb=256, hwcc_size_mb=32, swcc_size_mb=160, device_path=str(pool))
    base["vm"]["first_ip"] = "127.0.0.1"
    (directory / "experiment_config.jsonc").write_text(json.dumps(base))
    config = directory / "trace.jsonc"
    env = dict(os.environ, CXLKV_PROJECT_ROOT=str(directory), CXLKV_EXPERIMENT_CONFIG_JSONC="overlay.jsonc",
               CXLKV_E2E_TRACE_CONFIG_JSONC=str(config), CXLKV_E2E_TRACE_SESSION="0",
               CXLKV_E2E_TRACE_PHASE="check", CXL_KV_BENCH_KEY_BYTES="", CXL_KV_BENCH_VALUE_BYTES="")
    doc = dict(phase="check", trace_workers_per_vm=1, value_size_bytes=8, key_bytes=8,
               phases={"check": {"trace_dir": ".", "ops": ["PUT", "GET", "SCAN", "DELETE"]}})
    for node, key in enumerate(["zz", "aa"]):
        (directory / f"worker{node}.txt").write_text(
            f"PUT 2 8{key}\nGET 2 0{key}\nSCAN 2 10{key}\nDELETE 2 0{key}\n")

    def run(mode, nodes, changes, error=None, **overrides):
        overlay["vm"]["count"] = nodes
        (directory / "overlay.jsonc").write_text(json.dumps(overlay))
        config.write_text(json.dumps(dict(doc, **changes)))
        with pool.open("wb") as stream:
            stream.truncate(192 << 20)
        procs = []
        try:
            for i in range(1 if error else nodes):
                procs.append(subprocess.Popen([RUNNER, mode], env=dict(env, CXLKV_NODE_ID=str(i), **overrides),
                                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True))
            for proc in procs:
                output = proc.communicate(timeout=15)[0]
                if error:
                    assert proc.returncode == 1 and error in output, output
                else:
                    digest = partition_sha(nodes, 8, boundaries=changes.get("partition_boundaries"))
                    assert proc.returncode == 0 and "passed." in output and f"tigon_mode={mode.split('=')[1]}" in output, output
                    assert "partition_boundaries_sha256=" + digest in output and "delete_succeeded_total=1" in output, output
            print("CLI_OK", mode, nodes, changes, overrides, error or "CHECK_CLEAN", flush=True)
        finally:
            for proc in procs:
                if proc.poll() is None:
                    proc.kill()
                    proc.wait()

    mode = "--tigon_mode=original"
    run("--tigon_mode=other", 1, {}, "invalid tigon_mode")
    run("--unknown", 1, {}, "unknown trace argument")
    for width in [0, 7, "8", None]:
        run(mode, 1, {"key_bytes": width}, "invalid key_bytes")
    run(mode, 1, {"partition_boundaries": []}, "invalid partition_boundaries")
    run(mode, 1, {"key_bytes": 7}, "invalid key_bytes", CXL_KV_BENCH_KEY_BYTES="16")
    for bounds in ["a", [], [""], [12], ["123456789"], ["z", "a"], ["x", "x"]]:
        run(mode, 3 if isinstance(bounds, list) and len(bounds) == 2 else 2,
            {"partition_boundaries": bounds}, "partition_boundaries")
    for var, bad in [("KEY", "9"), ("VALUE", "65536"), ("VALUE", "0"), ("KEY", "-1")]:
        run(mode, 1, {}, "E2E_TRACE_EXCEPTION", **{"CXL_KV_BENCH_" + var + "_BYTES": bad})
    run(mode, 1, {})
    run("--tigon_mode=prism", 1, {"key_bytes": 32}, CXL_KV_BENCH_KEY_BYTES="16", CXL_KV_BENCH_VALUE_BYTES="64")
    errors = []
    for name in ("original", "prism"):
        mode = "--tigon_mode=" + name
        run(mode, 2, {"partition_boundaries": ["m"]}, "invalid CXL_KV_BENCH_VALUE_BYTES",
            CXL_KV_BENCH_VALUE_BYTES="0")
        try:
            run(mode, 2, {"partition_boundaries": ["m"]})
        except (AssertionError, subprocess.TimeoutExpired) as exc:
            errors.append(f"{mode} nodes=2 {exc}")
    if errors:
        raise SystemExit("\n".join(errors))


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir=ROOT / "build/dev") as tmp:
        main(Path(tmp))
