import hashlib
import json
import os
import sys
import tempfile
from pathlib import Path

from trace_contract import ecg


def config_sha256(path):
    effective, _ = ecg.load_experiment_config(path)
    content = json.dumps(effective, sort_keys=True, separators=(",", ":")).encode()
    return hashlib.sha256(content).hexdigest()


def partition_sha(nodes, width, workload=None, count=None, boundaries=None):
    if boundaries is not None:
        keys = [key.encode() for key in boundaries]
    else:
        keys = []
        for i in range(1, nodes):
            if workload:
                n = count // nodes * i + min(i, count % nodes)
                digits = ""
                while n:
                    n, d = divmod(n, 36)
                    digits = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ"[d] + digits
                prefix = {"large": "u", "hotread": "h"}.get(workload, "k")
                key = (prefix + digits.zfill(width-1)).encode()
            elif width == 32:
                key = f"user{(i << 64) // nodes:028d}".encode()
            else:
                key = ((i << (width*8)) // nodes).to_bytes(width, "big")
            keys.append(key)
    if len(keys) != nodes-1 or any(not k or len(k) > width for k in keys) or keys != sorted(set(keys)):
        raise ValueError("invalid partition_boundaries")
    return hashlib.sha256(b"".join(bytes([len(k)]) + k for k in keys)).hexdigest()


def derive(path, directory, vms, workers, hwcc, swcc):
    effective, source = ecg.load_experiment_config(path, allow_excess=True)
    overlay = ecg.load_jsonc(source)
    shared = effective["shared_memory"]
    vms = int(vms or effective["vm"]["count"])
    hwcc = int(hwcc or shared["hwcc_size_mb"])
    swcc = int(swcc or shared["swcc_size_mb"])
    if shared["extra_swcc_size_mb"] != 0:
        raise ValueError("Tigon requires extra_swcc_size_mb=0")
    sizes = dict(hwcc_size_mb=hwcc, swcc_size_mb=swcc, extra_swcc_size_mb=0)
    guest = overlay["guest_cpu"]
    workers = int(workers or len(guest["foreground"]))
    if workers > len(guest["foreground"]):
        raise ValueError(f"--workers {workers} exceeds overlay default {len(guest['foreground'])}")
    if (vms == overlay["vm"]["count"] and workers == len(guest["foreground"])
            and all(shared[k] == v for k, v in sizes.items())
            and source.is_relative_to(ecg.project_root())):
        return source
    overlay["vm"]["count"] = vms
    guest["foreground"] = guest["foreground"][:workers]
    overlay["shared_memory"].update(sizes)
    with tempfile.NamedTemporaryFile(mode="w", dir=directory, suffix=".jsonc", delete=False) as f:
        json.dump(overlay, f, indent=2, sort_keys=True)
        f.write("\n")
        return f.name


def slab_estimate(workload, records, fixed_value_size, key_bytes, vm_count, workers_per_vm):
    if min(records, fixed_value_size, vm_count, workers_per_vm) < 1 or key_bytes not in (8, 16, 32):
        raise ValueError("invalid record, key, value or worker count")
    if fixed_value_size > 65535:
        raise ValueError("value exceeds UINT16_MAX")
    row_bytes = 1 << (fixed_value_size + 31).bit_length()
    rows_per_slab = (16 * 1024 * 1024) // row_bytes
    data_slabs_mb = 2 * ((records + rows_per_slab - 1) // rows_per_slab + vm_count) * 16
    entry_bytes = ((key_bytes + 2 + 7) // 8) * 8 + 8
    fanout = (4096 - 64) // entry_bytes // 2
    pages, level = 0, records
    while True:
        level = (level + fanout - 1) // fanout
        pages += level
        if level == 1:
            break
    index_mb = ((pages + 4095) // 4096 + vm_count - 1) * 16
    stride = max(4096, (fixed_value_size + 319) // 64 * 64)
    update_mb = 16 * (1 + stride * vm_count * (64 + workers_per_vm) // (16 << 20))
    if workload in ("trace", "large"):
        update_mb += ((records + 10 * rows_per_slab - 1) // (10 * rows_per_slab)) * 16
    return dict(row_bytes=row_bytes, rows_per_slab=rows_per_slab, data_slabs_mb=data_slabs_mb,
                index_mb=index_mb, update_mb=update_mb, minimum=data_slabs_mb + index_mb + update_mb)


if __name__ == "__main__":
    try:
        if sys.argv[1] == "derive":
            print(derive(*sys.argv[2:]))
        elif sys.argv[1] == "minimum":
            print(slab_estimate(sys.argv[2], *map(int, sys.argv[3:]))["minimum"])
        else:
            raise ValueError("unknown TIGON contract")
    except (ValueError, ecg.ConfigError) as exc:
        sys.exit(str(exc))
