# Tigon

Tigon 在 CXL 共享内存上运行单分支双模式（`original` / `prism`）单键有序 KV 引擎，支持 `Get`、`Put`、`Delete`、`Scan` 及 8、16、32 B 键。全局 `CXLTableBTreeOLC`、16 B `smeta` 与环形队列头位于 HWCC，`SWCC_shared` 与各节点独占 `SWCC_priv[i]` 动态共享统一的 `swcc_bytes` 池（`extra_swcc_bytes = 0`）。详见[双版本说明](双版本tigon对比目标说明.md)。

## 初始化与构建

从仓库根目录执行。选择与设备匹配的 [CloudLab](cloudlab/) 或 [本地](local/) 配置，脚本的 `--config` 优先于环境变量。

```bash
fish scripts/restore_thirdparty_deps.fish
export CXLKV_EXPERIMENT_CONFIG_JSONC=cloudlab/c6525_100g/experiment_config_1_numa_functional.jsonc
cmake --preset dev && cmake --build --preset dev
```

[构建预设](CMakePresets.json)包括开发用的 `dev`、性能用的 `bench`、零延迟计数用的 `bench-sim`、采样用的 `bench-prof` 和检查用的 `asan`、`coherence`、`valgrind`。产物位于 `build/<preset>/bin/`。用 `fish clean_all.fish` 清理构建与运行缓存，追加 `--ccache` 清理编译缓存。

## 本地门禁

```bash
bash scripts/run_full_test_flow.sh --fast
bash scripts/run_full_test_flow.sh --only harness-contracts,asan
bash scripts/run_full_test_flow.sh --only latencycheck
```

`--fast` 执行配置校验、开发单测和双模式 SWCC 一致性检查。`--only checker` 运行模拟器自测。

## VM 与回归

先按[基础设施说明](cloudlab/readme.md)准备宿主机依赖、存储和 VM 镜像。在单 NUMA 功能机上执行下列命令，多 NUMA 机使用默认启动参数。

```bash
fish xz_scripts/init_scripts_env_1_init_vm.fish --allow-shared-vm-numa-overlap
bash scripts/run_full_test_flow.sh
```

无参回归默认以 `original` 模式依次运行配置、脚本契约、开发单测、ASan、SWCC 一致性、KV 微基准、延迟哨兵、Trace 和六档 HWCC 矩阵（`32–1024 MiB`）。通过 `--tigon-mode original|prism` 切换模式；单项计划用 `--dry-run` 查看，执行时用 `--execute`。外部 Trace 通过 `--skip-ycsb-gen --trace-config PATH` 载入，可用 `--phases` 指定阶段，用 `--trace-source-cache DIR` 复用现成 Trace 分片。

```bash
bash scripts/e2e/run_vm_e2e.sh --execute --profile production --suite kv_bench --workload small --tigon-mode original
bash scripts/e2e/run_vm_e2e.sh --execute --profile production --suite kv_bench --workload small --owner-local-read --tigon-mode original
bash scripts/e2e/run_vm_trace.sh --execute --profile production --workloads a,c,e --load-policy per-workload --tigon-mode prism
bash scripts/e2e/run_hwcc_matrix.sh --execute --profile fixed-latency --tigon-mode prism
```

每次运行支持最多 16 台 VM、每台最多 63 个前台 worker、全集群最多 512 个前台 worker，并要求每台 VM 至少保留 1 颗后台核运行直接执行型 `IncomingDispatcher`（`tigon_disp1`）；超限组合记为 `NOT_SUPPORT`。

## 基线

在同一设备、同一代码版本下按模式分别采集原生全量四章基线。复用归档目录可按部署身份续跑，使用 `--only microbench,ycsb,small-hwcc,cacheline` 选择章节。

```bash
bash scripts/e2e/run_baseline_perf.sh --tigon-mode original --out-dir exp_data/baseline_c6525_100g_tigon_original
bash scripts/e2e/run_baseline_perf.sh --tigon-mode prism --out-dir exp_data/baseline_c6525_100g_tigon_prism
```

核对归档中的 `baseline_state.json`、`baseline_summary.json` 和 `baseline_summary.md`，按[模板](基线性能/示例.md)分模式更新[本机记录](基线性能/c6525_100g.md)。
