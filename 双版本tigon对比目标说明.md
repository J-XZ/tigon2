# 双版本 Tigon 对比目标说明（单分支双模式）

本仓库（`compare` 分支）基于 OSDI '25 Tigon 官方源码构建单分支双模式易失单键有序 KV 对比目标，通过运行时参数 `--tigon_mode=original | prism`（宿主机脚本为 `--tigon-mode original | prism`）同时覆盖原版按需迁移视角与 Prism §7.12 急迁入视角。

## 一、共同底座

两套模式共用同一套共享内存、索引、一致性与评测底座：

1. **剥离事务与持久化**：移除多键事务上下文、2PL 跨行读写集与退避休眠、10 ms Group-Commit WAL 及非 Pasha 协议，保留单键 `Put`、`Get`、`Delete`、`Scan`、`CXLTableBTreeOLC`、`WriteThrough` 软件缓存一致性、`PolicyClock` 与环形队列迁移机制。
2. **统一 `swcc_bytes` 动态共享池与域隔离**：主表与溢出数据全部位于 CXL 共享内存池，计算节点仅保留 2 GiB 本地 DRAM 预算。`HWCC` 承载全局单棵 `CXLTableBTreeOLC`、精确 16 B `TwoPLPashaMetadataShared`（`smeta`）、`MPSCRingBuffer` 请求头与 `RingSlotMeta`、每 worker 64 B `RespSlotMeta[N][W]`、`ControlPage`（含 `moveout_hint` 与阶段末/重连/析构同步发布的节点块空闲字节账本）及 `SharedEbr` 纪元表；`SWCC_shared` 与各节点独占 `SWCC_priv[0..N-1]` 动态共享同一个 `swcc_bytes` 的 16 MiB Slab 池（`extra_swcc_bytes = 0`），按需在 `SlabDesc` 中绑定为跨节点 `kSwcc` 或节点独占 `kOwnerPrivateSwcc` 并在整 Slab 腾空后归还，再由域隔离的 `FixedChunkPool` 切分 16 B `smeta`（4 KiB HWCC 块）与 64–4096 B 行槽（8 KiB 块），运行期在本地 DRAM 维护块空闲字节并仅在阶段末静默屏障、重连恢复与析构边界发布至 `ControlPage` 供全集群汇总。
3. **16 B HWCC `smeta` 与 32 B `lmeta`**：`smeta` 由 `word0`（自旋锁、16-bit 节点缓存有效位图、`modified_since_moved_in`、`is_next_key_real`、`is_prev_key_real`、`valid` 与 37-bit SWCC 偏移）、独立 `lock_ref`（1-bit `write_lock` + 15-bit `reader_count` + 16-bit `ref_cnt`）、独立 `second_chance` 与 `uint16_t value_len` 组成，消除原版在 SWCC 裸写元数据及并发位踩踏。快路 `Get` 无锁递增 `reader_count` 并校验 `valid && scc_bit`；原地更新在持有 `word0` 锁与 `write_lock` 并等待 `reader_count == 0` 后写 `SWCC_shared`、刷 `clwb + flush_writeback_fence()`；失效路径使用 `clflushopt + flush_invalidate_fence()`（`_mm_mfence()`）。
4. **拆分式 `MPSCRingBuffer` 与独立响应槽**：每台 VM 的请求环拆为 HWCC 描述符与 64 B 对齐的 `SWCC_shared` 载荷槽（单消费者在本地缓存 `local_head_` 避免空转读 HWCC）；全集群每前台 worker 拥有独立 64 B `RespSlotMeta` 与按 `AlignUp64(max(4096, max_value_bytes + 256))` 64 B 对齐分配的 `RespSlotPayload`，彻底避免双向复用请求环死锁与相邻生产者伪共享。
5. **线程与 CPU 拓扑**：每 VM 绑定与 CXLKV 相同的总 vCPU `C` 和前台 worker 数 `W`，另在 `background[1]`（`tigon_disp1`）绑定 1 颗直接执行型 `IncomingDispatcher`，余核空转；引擎支持最多 16 节点、每节点 63 前台 worker、全集群 512 worker，及 8 / 16 / 32 B 定长模板键与最高 65535 B 可变值长。
6. **上游缺陷修复与公共底座**：接入平铺的 `latency_sim`、`cxl_shm_runtime`、`cxl_kv_bench`、`cxl_vm_infra` 与 `YCSB-cpp`；修复 `write_lock_release` 漏刷尾字节、失效误用 `_mm_sfence()`、页级 OLC 扫描替换有竞态的迭代器、`CXL_EBR` 接入 `SharedEbr` 批量回收、节点分裂预分配原子性与跨分区 `Scan` 空洞补齐。

## 二、两种模式对比

| 维度 | `Tigon-Original`（`--tigon_mode=original`） | `Tigon-Prism`（`--tigon_mode=prism`） |
| --- | --- | --- |
| 初始放置 | 本地新插先落本机 `SWCC_priv[i]`（不占 HWCC），跨节点访问时按需迁入 HWCC + `SWCC_shared` | 本地新插写完 `SWCC_priv[i]` 并维护相邻空洞位后立即 `move_row_in` 进 HWCC + `SWCC_shared` |
| 本机访问自有分区 | 先查 `SWCC_priv[i]`：未迁入直接读写（零刷缓存）；已迁入沿 `lmeta->migrated_row` 直达 `smeta` | 一律先查全局 HWCC `CXLTableBTreeOLC`；未命中再回退 `SWCC_priv[i]` 并尝试迁回 HWCC |
| 远端访问他人分区 | 先查全局 HWCC 树；未命中发迁移或远端写 RPC 委托属主处理，HWCC 不足时触发 `PolicyClock` 驱逐 | 与 `Tigon-Original` 相同 |
| 本地 DRAM 约束 | 2 GiB/VM，无主表与业务数据缓存 | 2 GiB/VM，无主表与业务数据缓存 |

## 三、典型负载行为

- **强分区局部性写/读**（如 `small/fill`、`owner_local_read`）：`Tigon-Original` 全程走 `SWCC_priv[i]`，零跨节点同步与刷缓存；`Tigon-Prism` 加载阶段即承担全局 HWCC 索引写入与 `clwb`。
- **大 HWCC（1024 MiB）全局跨节点负载**（如 10M YCSB A–F、Delete）：`Tigon-Prism` 预先把工作集迁入 HWCC，跨节点读与 `Scan` 空洞 RPC 更少；`Tigon-Original` 随跨节点访问按需迁入热点。
- **小 HWCC（32–128 MiB）高压负载**：两模式均在 `PolicyClock` 软预算（每节点 `80% / N`）与全局低水位（`20%`）下持续驱逐冷行回 `SWCC_priv[owner]` 并经 `moveout_hint` 协同各节点回收，保持稳定吞吐且不触发 OOM。
