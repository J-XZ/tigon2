# 双版本 Tigon 对比目标说明（单分支双模式）

本文档用通俗语言说明我们如何基于 **Tigon 官方真实源码**（[对比目标/tigon](file:///Users/xuzhenjiang/Downloads/cxlkv/对比目标/tigon)，`compare` 分支）构建 **两个运行时模式**——**`Tigon-Original`** 与 **`Tigon-Prism`**——以实现与 **CXLKV** 在学术层面相对公平、经得起不同角度审稿人检验的对比。

---

## 一、为什么要做“双模式” Tigon？（一句话说清动机）

原版 Tigon（OSDI '25）是一个**分布式 OLTP 事务数据库**，本身不是为“纯内存池化单键 KV”设计的。如果直接拿原版来比，不管怎么改，单版本都容易被某一派审稿人挑刺：

1. **如果不剥离事务和 WAL**：审稿人会质疑“你拿单键易失 KV 去欺负带多键 2PL 事务和 Group-Commit 日志的数据库，不公平”。
2. **如果保留原版“每台 VM 用本地大 DRAM 存全量主表”**：CXLKV 是真内存池化（每台 VM 仅 2 GiB 本地 RAM，数据全在共享 CXL 池），让 Tigon 用本地 DRAM 存全量主表属于“白嫖本地大容量 + 本地低延迟”，反而对 CXLKV 不公平。
3. **只按 Prism 论文 §7.12 硬改 vs. 只按 Tigon 原版按需迁移**：
   - 懂 **Tigon** 的审稿人会说：*“原版 Tigon 的精髓是‘单节点私有访问不占 HWCC、只有跨节点共享时才迁入’，你强行把全量索引塞进 HWCC 是故意把 Tigon 往 HWCC 溢出的坑里推！”*
   - 懂 **Prism / 池化索引** 的审稿人会说：*“在无状态池化 KV 场景里，计算节点对键空间应该是平等的，不应该让主节点靠本地私有树抄近道；而且按 Prism §7.12 的定义，Tigon 就是把 B+Tree 索引和元数据放进 HWCC、溢出再驱逐！”*

**我们的解法**：在**同一个代码库、同一个分支（`compare`）**里，先共用一套完全公平的底座改造，再通过一个运行时参数 `--tigon_mode=original | prism` 同时跑出两个版本。两派审稿人的关切一次全覆盖，且代码维护成本几乎不增加。

---

## 二、两个模式的共同底座（先拉齐起跑线）

无论哪种模式，我们都会先对 Tigon 做三项共同的基础改造：

### 1. 剥离事务与持久化“外衣”，只留 KV 核心“骨头”
- **去掉的东西**：多键事务上下文、读写集管理、2PL 跨行事务回滚/退避重试、10 ms Group-Commit WAL 日志。直接对外提供标准的单键 `Put / Get / Delete / Scan` 接口。
- **原汁原味保留的东西**：
  - HWCC 中的共享 B+Tree 索引（`CXLTableBTreeOLC`）与每行 8 B 共享元数据 `smeta`（含自旋锁、读写锁、16-bit 节点缓存有效位图、SWCC 数据偏移）；
  - SWCC 中的行数据载荷（`TwoPLPashaSharedDataSCC`）与 `WriteThrough` 软件缓存一致性（读过期 `clflushopt` 失效重读、写完 `clwb` 刷回并清其他节点有效位）；
  - HWCC 预算记账（`hw_cc_budget`）与 Clock 淘汰迁移机制（`move_row_in` / `move_row_out`）及 CXL 环形缓冲区跨节点迁移请求。

### 2. 用“互不相交的独占 SWCC 分区”替代本地 DRAM 主表（核心公平设计）
这是最关键的一步改造。我们**不允许** Tigon 把主表或 HWCC 溢出数据塞进计算节点本地 DRAM，而是把总容量与 CXLKV 严格对齐的 CXL 共享内存池，在逻辑上切成三块：

```text
|<-------------- HWCC (与 CXLKV 等大) -------------->|<------------------- SWCC (与 CXLKV 等大) ------------------->|
+----------------------------------------------------+---------------------------+-----------+-----------+-----------+
| 全局单棵共享 B+Tree 索引 (CXLTableBTreeOLC)        | SWCC_shared               | SWCC_priv | SWCC_priv | ...       |
| + 每行共享元数据 smeta (8 B)                       | 共享态行数据载荷          | [VM 0]    | [VM 1]    | [VM N-1]  |
| + 环形队列描述头 + 分配器元 + EBR 元数据           | + 环形队列载荷            | 仅 VM0    | 仅 VM1    | 仅 VM N-1 |
| (受 hw_cc_budget 软硬双保险约束)                   | (WriteThrough clwb/inval) | 独占读写  | 独占读写  | 独占读写  |
+----------------------------------------------------+---------------------------+-----------+-----------+-----------+
```

- **为什么合法？** SWCC 只是**跨节点**没有硬件缓存一致性，但**同一个节点内部的多核之间**天然是硬件缓存一致的。只要保证 `SWCC_priv[i]` 严格只由节点 `i` 独占读写、绝不跨节点访问，节点 `i` 读写自己的 `SWCC_priv[i]` 就**完全不需要跨节点 `clwb`/`clflushopt` 维护**。
- **为什么公平？**
  - 计算节点本地 DRAM 占用被压到极低（与 CXLKV 同为 2 GiB/VM，不藏数据、不藏全量索引）；
  - 节点访问未共享或已溢出的数据时，真实承担远端 CXL（SWCC）访问延迟，而不是白嫖本地 DRAM 的低延迟和巨额容量；
  - `HWCC` 总大小、`SWCC_shared + ∑SWCC_priv[i]` 总大小，都严格不超出 CXLKV 的 `hwcc_size_mb` 与 `swcc_size_mb`。

### 3. 保留原版合理优化、统一全局共享树、替换底层分配器并修掉上游 Bug（不故意削弱竞品）
- **HWCC 全局单树 + 私有范围分区**：把 HWCC 共享索引合并为**全局 1 棵 `CXLTableBTreeOLC`**（与 CXLKV、XTRA 全局单树 100% 同构；`BTreeOLC_CXL` 为跨进程 OLC 并发安全树且各 VM 迁入键区间互不重叠，几乎无额外根锁争用），仅在各节点的独占 `SWCC_priv[0..N-1]` 保留 1 分区/VM 的范围归属；
- **保留原版迁移优化与内存回收**：保留 `enable_migration_optimization`（行被驱逐出 HWCC 时，只要 `SWCC_shared` 空间够用就保留其数据槽复用，未改过的数据下次迁回免重复 `memcpy`）；内存回收**完全尊重原版代码**（沿用原版异步 `CXL_EBR`，不做额外同步/异步改动）；
- **统一底层底座与分配器**：淘汰不兼容 `0.2-wb` 驱动与 `latency_sim` 的预编译 Rust `libcxlalloc_static.a`，改用连续 `mmap` 三区物理隔离 + 与 CXLKV 同源的 C++ 分区 Slab 分配器（`SWCC_priv[i]` 用单节点独占分配器），并把原版混在同行的 `MPSCRingBuffer` 拆分为 HWCC 描述头 + `SWCC_shared` 载荷，全面接入 `thirdparty_libs/latency_sim`；
- **补齐接口与修掉上游明确 Bug**：支持定长字节串模板键（8B/16B/32B `memcmp`）+ 运行时可配 Value 大小，补齐单键 `Put / Get / Delete / Scan` 及与 CXLKV 完全相同的 Trace 工作流测试接口；修复 `write_lock_release` 刷回长度少算 32 B 头部、`CXL_EBR` 线程数硬编码为 5、`remote_insert_response_handler` 断言错写等上游 Bug。

---

## 三、人话讲透：两种模式到底有什么区别？

两套模式共用上面同一套底座，唯一的区别就是**“数据默认放哪”**以及**“自己访问自己分区时先查哪棵树”**。

### 模式 1：`Tigon-Original`（`--tigon_mode=original`，贴近原版 Tigon 哲学）

- **一句话概括**：“**能不共享就不共享；谁被跨节点访问到了，再把谁按需搬进 HWCC**。”
- **具体怎么跑**：
  1. **初始加载（`pre_migrate = None`）**：每个节点把自己分区的数据直接插进自己的 `SWCC_priv[i]` 私有 B+Tree，**不占用 HWCC**。
  2. **本节点访问自己分区（`PrivateFirst`）**：先查自己 `SWCC_priv[i]` 里的私有树：
     - **还没共享过（`is_migrated == false`）**：直接在 `SWCC_priv[i]` 里读或改，**完全不碰 HWCC，零刷回、零失效、零跨节点同步**；
     - **已经共享过（`is_migrated == true`）**：顺着私有元数据里的快捷指针 `migrated_row` 直接跳到 HWCC 的 `smeta` 加锁，并走 `WriteThrough` 读写 `SWCC_shared`（**跳过查 HWCC B+Tree**）。
  3. **访问别的节点分区**：先查全局 HWCC 共享 B+Tree：
     - **命中**：直接通过 `smeta` 读写 `SWCC_shared`（无需发消息）；
     - **未命中**：通过 CXL 环形队列给目标节点发 `DATA_MIGRATION_REQUEST`，让对方把这条记录从 `SWCC_priv[owner]` 迁入全局 HWCC 共享 B+Tree + `SWCC_shared`；如果对方 HWCC 预算满了，对方立刻用 Clock 把一条冷记录驱逐回 `SWCC_priv[owner]` 并从 HWCC B+Tree 删掉。
  4. **新写入去哪 & 为什么全集群立即可见？**
     - **本节点新插/更新自己未共享键**：直接写进自己的 `SWCC_priv[i]`（不碰 HWCC，零刷缓存）；
     - **只要涉及跨节点（远端新插委托 owner、远端更新、或更新已共享的键）**：索引/`smeta` 在 HWCC，数据本体在 `SWCC_shared` 并 `clwb`（Value 本体永远不进 HWCC）；
     - **强一致保证**：在 Tigon 里，“查 HWCC B+Tree 未命中”绝不等于“键不存在”，远端必须发请求问 `owner` 的权威主表 `SWCC_priv[owner]`，因此即使本节点新写只落 `SWCC_priv[i]`，其他节点 1 微秒后也能立刻读到最新值，100% 对齐线性一致 KV 语义。

### 模式 2：`Tigon-Prism`（`--tigon_mode=prism`，贴近 Prism 论文 §7.12 描述）

- **一句话概括**：“**把 Tigon 当成纯共享 CXL 索引来用——加载时尽量全塞进 HWCC，所有节点一视同仁先查 HWCC，装不下才溢到独占 SWCC**。”
- **具体怎么跑**：
  1. **初始加载（`pre_migrate = All`）**：加载时尽量把所有键都放进 HWCC 共享 B+Tree + `SWCC_shared`；一旦撞上 `hw_cc_budget` 上限，就由 Clock 自动把溢出的冷记录取消共享、落到对应 owner 的 `SWCC_priv[owner]`。
  2. **无论本机还是远端，一律先查 HWCC 共享 B+Tree（`HwccFirst`）**：取消“本节点先查私有树 / 走快捷指针抄近道”的特权，所有计算节点对整套共享索引完全平等：
     - **命中 HWCC**：直接通过 `smeta` 读写 `SWCC_shared`（如果大 HWCC 装得下全量索引，只需查 1 棵树，既不碰 `SWCC_priv`，也没有冷启动迁移风暴）；
     - **未命中 HWCC（已被溢出驱逐）**：
       - 若这条键的 `owner == 自己`：直接查自己的 `SWCC_priv[i]`（本地完成或按需迁回 HWCC）；
       - 若这条键的 `owner != 自己`：发 `DATA_MIGRATION_REQUEST` 让 `owner` 从 `SWCC_priv[owner]` 迁回 HWCC + `SWCC_shared`（并顺带 Clock 驱逐一条冷记录回 `SWCC_priv[owner]`）。

---

## 四、一张表对比两个模式

| 对比维度 | **`Tigon-Original`** | **`Tigon-Prism`** |
| --- | --- | --- |
| **启动参数** | `--tigon_mode=original` | `--tigon_mode=prism` |
| **初始放置 (`pre_migrate`)** | `None`：数据先留在各节点 `SWCC_priv[i]`，跨节点访问时按需迁入 HWCC | `All`：优先全部放进 HWCC 共享 B+Tree + `SWCC_shared`，超预算再溢出到 `SWCC_priv[i]` |
| **本机访问自己分区** | **先查 `SWCC_priv[i]` 私有树**：未共享时零一致性直读/写；已共享时走快捷指针直达 `smeta` | **一律先查 HWCC 共享 B+Tree**：命中直读写 `SWCC_shared`；未命中（已溢出）再查自己 `SWCC_priv[i]` |
| **远端访问他人分区** | 先查 HWCC B+Tree → 未命中则发迁移 RPC 从 `SWCC_priv[owner]` 迁入（满则 Clock 驱逐） | 完全相同：先查 HWCC B+Tree → 未命中则发迁移 RPC 从 `SWCC_priv[owner]` 迁入（满则 Clock 驱逐） |
| **本地 DRAM 占用** | 极低（与 CXLKV 一致，仅 2 GiB/VM，无本地数据主表） | 极低（与 CXLKV 一致，仅 2 GiB/VM，无本地数据主表） |
| **对齐的学术口径** | 最忠实原版 Tigon（OSDI'25）双层按需共享哲学 | 最对齐 Prism（SOSP'26 §7.12）的 `Tigon-SWcc` 索引定位（且基于真实源码） |

---

## 五、在不同典型负载下的直观行为预期

有了这两个模式，后续实验结果不仅公平，而且能把故事讲得非常透彻：

| 负载场景 | **`Tigon-Original` 会发生什么？** | **`Tigon-Prism` 会发生什么？** | **相对 CXLKV 的对比看点** |
| --- | --- | --- | --- |
| **强分区局部性写**<br>（如 `e2e_05 small/fill`，各 VM 写自己连续区间） | 几乎 0 跨节点访问，全程在各自 `SWCC_priv[i]` 里写私有树、零软件一致性维护，**吞吐极高**；但随后进入全局随机 `read` 时，75% 跨节点读会立刻触发冷启动迁移潮 | 加载阶段就往 HWCC B+Tree 写，承受完整的 `smeta` 锁 + `WriteThrough` 刷回；若索引超过 HWCC 则加载期就开始 Clock 驱逐 | 看清“利用静态分区局部性免共享”与“真全局平等共享索引”的本质边界 |
| **大 HWCC + 全局跨节点读写**<br>（如 Server 1 GiB HWCC 跑 10M YCSB A–E） | 75% 跨节点访问快速把热点迁入 HWCC；本机访问仍要走私有树 + `lmeta` → `smeta` 两级路径 | 10M 键索引+元数据（~750 MiB）基本能塞进 1 GiB HWCC，几乎零驱逐，**代表 Tigon 无溢出时的最佳性能** | 纯粹对比「HWCC 放全量 B+Tree + 行级 `WriteThrough` 锁」vs「CXLKV HWCC 只放 Delta + SWCC 不可变基础树」的效率 |
| **小 HWCC + 大数据集**<br>（如 128–256 MiB HWCC 跑千万级键 / `e2e_07`） | 跨节点工作集远超 HWCC 预算，同样迅速打满 HWCC 并进入持续 Clock 驱逐 + RPC 迁回 | 立刻复现 Prism §7.12 现象：HWCC 装不下全量索引，频繁在 HWCC 与 `SWCC_priv` 之间来回搬运 | 直接验证 CXLKV **固定小 HWCC 即可承载任意大数据集、绝不发生数据来回驱逐迁移** 的核心架构优势 |
| **大值与高写并发**<br>（如 `e2e_05 large` 1 KB 值、`YCSB-A`） | 共享行写完需 `clwb` 整行 + 清其他节点位图，跨节点读失配需整行 `clflushopt`；溢出时来回搬运大值更痛 | 同上，且加载与更新阶段更早碰触 HWCC 锁争用与溢出 | 对比行级原地更新软件一致性 vs. CXLKV 增量世代 + 后台异步并行 Merge 的写放大与尾延迟差异 |

---

## 六、设计边界与收口约定

1. **单一分支维护**：全部改造落在 [对比目标/tigon](file:///Users/xuzhenjiang/Downloads/cxlkv/对比目标/tigon) 的 `compare` 分支，两模式共用 90% 以上底层代码，消除双分支代码漂移风险。
2. **不做本地 DRAM 消融后门**：私有后备区固定走 `SWCC_priv[0..N-1]`，不引入额外的 `local_dram` 切换开关，保持实现精简、单一且严格遵守统一的内存池化公平假设。
3. **已对齐的完整工程规格**：Key/Value 字节串模板改造、连续 `mmap` 与分区 Slab 分配器替换、VM/`0.2-wb` 驱动底座统一、`thirdparty_libs/latency_sim` 固定延迟注入接入、总 vCPU 对齐（1 核 `IncomingDispatcher` + `C-1` 核前台 worker）、Trace 回放接口及五大实验矩阵，均已定稿并写入总方案 [对比目标改造方案.md](file:///Users/xuzhenjiang/Downloads/cxlkv/对比目标/对比目标改造方案.md)。
