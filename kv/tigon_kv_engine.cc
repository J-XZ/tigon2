#include "kv/tigon_kv_engine.h"

#include <chrono>
#include <cstdio>

#include "core/Dispatcher.h"

#if __has_include(<openssl/sha.h>)
#include <openssl/sha.h>
#else
extern "C" unsigned char *SHA256(const unsigned char *, size_t, unsigned char *);
#endif

namespace star {
PartitionIdentity IdentifyPartitions(const PartitionBoundaries &boundaries) {
  std::string bytes;
  for (const auto &key : boundaries) {
    bytes.push_back(static_cast<char>(key.size()));
    bytes.append(key);
  }
  unsigned char digest[32];
  if (!SHA256(reinterpret_cast<const unsigned char *>(bytes.data()), bytes.size(), digest))
    throw std::runtime_error("SHA256 failed");
  PartitionIdentity id{};
  constexpr char hex[] = "0123456789abcdef";
  for (size_t i = 0; i < sizeof(digest); ++i) {
    if (i < 8) id.hash = (id.hash << 8) | digest[i];
    id.sha256.push_back(hex[digest[i] >> 4]);
    id.sha256.push_back(hex[digest[i] & 15]);
  }
  return id;
}

void ValidatePartitions(const PartitionBoundaries &boundaries, size_t nodes, size_t key_bytes) {
  if (boundaries.size() + 1 != nodes) throw std::invalid_argument("invalid partition_boundaries count");
  std::string_view prev;
  for (const auto &key : boundaries) {
    if (key.size() > key_bytes || key <= prev)
      throw std::invalid_argument("partition_boundaries must be nonempty, ordered and fit key_bytes");
    prev = key;
  }
}

namespace {
thread_local const TigonKvEngine *registered = nullptr;
using Type = TwoPLPashaMessage;
using Shared = TwoPLPashaMetadataShared;
constexpr auto relaxed = std::memory_order_relaxed;

template <size_t N>
class Engine final : public TigonKvEngine {
  using Key = FixedBytesKey<N>;
  using Clock = std::chrono::steady_clock;

  const PartitionBoundaries boundaries_;
  const std::string sha_;
  CXLMemory memory_;
  CXL_EBR ebr_;
  TwoPLPashaHelper<N> rows_;
  MPSCRingBuffer ring_;
  const uint32_t self_;
  const bool prism_;
  IncomingDispatcher<N> dispatcher_;
  std::atomic<uint64_t> delete_requests_total_{0}, delete_succeeded_total_{0}, delete_not_found_total_{0};
  std::atomic<uint64_t> migration_rpc_count_{0}, scan_hole_rpc_count_{0};
  uint64_t phase_start_sync_us_ = 0;
  bool has_phase_end_mem_ = false;
  uint64_t end_ah_ = 0, end_as_ = 0, end_ch_ = 0, end_cs_ = 0;
#ifndef LATENCY_SIM_COMPILE_OFF
  latency_sim::CounterSnapshot phase_start_sim_{}, phase_end_sim_{};
#endif

  uint32_t owner(std::string_view key) const {
    return std::upper_bound(boundaries_.begin(), boundaries_.end(), key) - boundaries_.begin();
  }
  std::string_view upper(uint32_t p) const {
    return p == boundaries_.size() ? std::string_view{} : std::string_view(boundaries_[p]);
  }
  static void validate(std::string_view key) {
    if (key.empty() || key.size() > N) throw std::invalid_argument("invalid Tigon key length");
  }
  void check_worker() const {
    if (registered != this) throw std::logic_error("unregistered Tigon worker");
  }
  void rpc(uint32_t target, Type type, std::string_view key, ResponsePacket &response,
           std::string_view value = {}, std::string_view end = {}, bool strict_gt = false,
           uint64_t remaining = 0, bool direct = false) {
    CX_CHECK(!ebr_.active());
    if (type == Type::DATA_MIGRATION_REQUEST_FOR_SCAN) scan_hole_rpc_count_.fetch_add(1, relaxed);
    if (type != Type::REMOTE_DELETE_REQUEST) migration_rpc_count_.fetch_add(1, relaxed);
    TwoPLPashaMessageFactory::send(ring_, target, ebr_.slot(), type, key, response,
                                  value, end, strict_gt, remaining, direct);
  }

 public:
  Engine(const MemoryConfig &config, PartitionBoundaries boundaries, std::string sha,
         const std::vector<int> &cores, bool optimize)
      : boundaries_(std::move(boundaries)), sha_(std::move(sha)), memory_(config), ebr_(memory_),
        rows_(memory_, ebr_, optimize), ring_(memory_), self_(config.node_id),
        prism_(config.mode == TigonMode::kPrism), dispatcher_(rows_, ring_, upper(self_)) {
    if (!memory_.fresh_init) {
      Scope scope(latency_sim::ExecutionClass::kBackground);
      {
        EbrGuard guard(ebr_, CXL_EBR::kDispatcherSlot);
        rows_.Recover();
      }
      ebr_.Unregister();
    }
    dispatcher_.start(cores);
  }
  ~Engine() override {
    UnregisterWorkerThread();
    dispatcher_.stop();
  }

  void RegisterWorkerThread(uint32_t global_id, uint32_t local_idx) override {
    if (registered || global_id >= MaxTotalWorkers() || local_idx >= MaxWorkersPerHost() ||
        local_idx >= memory_.config.workers_per_host)
      throw std::invalid_argument("invalid Tigon worker");
    ebr_.Register(local_idx);
    registered = this;
  }
  void UnregisterWorkerThread() override {
    if (registered == this) {
      ebr_.Unregister();
      registered = nullptr;
    }
  }

  void Put(std::string_view key, std::string_view value) override {
    validate(key);
    if (value.size() > memory_.config.max_value_bytes)
      throw std::invalid_argument("oversized Tigon value");
    check_worker();
    Scope scope(latency_sim::ExecutionClass::kForeground);
    auto target = owner(key);
    for (;;) {
      bool fallback = prism_;
      if (target != self_ || prism_) {
        EbrGuard guard(ebr_);
        BTreeOLCValue<hw> v;
        if (rows_.shared.lookup(key, v)) {
          auto status = rows_.remote_update(rows_.resolve(v), value);
          if (status == PutStatus::kOk) return;
          if (status == PutStatus::kRetry) {
            _mm_pause();
            continue;
          }
          fallback = false;
        }
      }
      if (target != self_) {
        ResponsePacket response;
        rpc(target, Type::REMOTE_UPSERT_REQUEST, key, response, value);
        const auto &r = response.header;
        if (r.status == RpcStatus::FAIL_OOM && !r.committed) throw std::bad_alloc();
        if (!r.committed) throw std::runtime_error("uncommitted Tigon upsert");
        return;
      }
      auto result = rows_.upsert(Key::from(key), value, fallback);
      if (result == PutStatus::kOutOfMemory) throw std::bad_alloc();
      if (result == PutStatus::kOk) {
        if (prism_) rows_.move_row_in(key);
        return;
      }
      _mm_pause();
    }
  }

  bool Get(std::string_view key, std::string *out) override {
    validate(key);
    check_worker();
    Scope scope(latency_sim::ExecutionClass::kForeground);
    auto target = owner(key);
    bool direct = false;
    for (;;) {
      if (target != self_ || prism_) {
        EbrGuard guard(ebr_);
        BTreeOLCValue<hw> v;
        if (rows_.shared.lookup(key, v)) {
          if (rows_.remote_read(rows_.resolve(v), out) == RowAccessStatus::kOk) return true;
          _mm_pause();
          continue;
        }
      }
      if (target == self_) {
        auto stable = prism_ ? Key::from(key) : Key{};
        auto result = rows_.local_get(key, out, prism_);
        if (result == RowAccessStatus::kNotFound) break;
        if (result == RowAccessStatus::kOk) {
          if (prism_) rows_.move_row_in(stable.view());
          return true;
        }
        _mm_pause();
      } else {
        ResponsePacket response;
        rpc(target, Type::DATA_MIGRATION_REQUEST, key, response, {}, {}, false, 0, direct);
        if (!response.header.key_exists) break;
        if (response.header.delivered_first) {
          if (out) out->assign(response.value(0));
          return true;
        }
        direct = true;
      }
    }
    if (out) out->clear();
    return false;
  }

  bool Delete(std::string_view key) override {
    validate(key);
    check_worker();
    Scope scope(latency_sim::ExecutionClass::kForeground);
    auto target = owner(key);
    delete_requests_total_.fetch_add(1, relaxed);
    bool existed;
    if (target == self_) {
      existed = rows_.delete_and_update_next_key_info(key);
    } else {
      ResponsePacket response;
      rpc(target, Type::REMOTE_DELETE_REQUEST, key, response);
      existed = response.header.existed;
    }
    (existed ? delete_succeeded_total_ : delete_not_found_total_).fetch_add(1, relaxed);
    return existed;
  }

  void Scan(std::string_view start, std::string_view end, uint64_t limit, TigonFields *out) override {
    if (!out) throw std::invalid_argument("null scan output");
    if (!limit || (!end.empty() && end <= start)) {
      out->clear();
      return;
    }
    validate(start);
    auto low = Key::from(start), high = Key::from(end);
    out->clear();
    check_worker();
    Scope scope(latency_sim::ExecutionClass::kForeground);
    end = high.view();
    for (auto p = owner(low.view()); p < memory_.config.node_count && out->size() < limit; ++p) {
      if (!end.empty() && low.view() >= end) break;
      auto bound = upper(p);
      if (!end.empty() && (bound.empty() || end < bound)) bound = end;
      bool strict = false;
      while (out->size() < limit) {
        if ((p != self_ || prism_) && scan_shared(low, strict, bound, limit, *out)) break;
        if (p == self_) {
          scan_private(low, strict, bound, limit, *out);
          break;
        }
        ResponsePacket response;
        rpc(p, Type::DATA_MIGRATION_REQUEST_FOR_SCAN, low.view(), response, {}, bound, strict,
            limit - out->size());
        auto &r = response.header;
        if (!r.delivered_first) break;
        auto first = response.key(r.first_key_len);
        CX_CHECK(first >= low.view() && (!strict || first != low.view()) &&
                 (bound.empty() || first < bound));
        out->emplace_back(first, response.value(r.first_key_len));
        if (!r.has_more_in_partition) break;
        low = Key::from(first);
        strict = true;
      }
      if (upper(p).empty()) break;
      low = Key::from(upper(p));
    }
  }

 private:
  void scan_private(Key &low, bool strict, std::string_view end, uint64_t limit, TigonFields &out) {
    typename TableBTreeOLC<N>::ScanBuffer buffer;
    while (out.size() < limit) {
      bool retry = false;
      const auto before = out.size();
      EbrGuard guard(ebr_);
      rows_.table.scanOCC(low.view(), strict, end, limit - out.size(), buffer,
          [](auto, auto, size_t) { return true; },
          [&](auto key, auto v, size_t) {
            auto &entry = out.emplace_back(key, std::string{});
            if (rows_.read(rows_.resolve(v), &entry.second) != RowAccessStatus::kOk) {
              out.pop_back();
              retry = true;
              return false;
            }
            return true;
          });
      if (!retry) return;
      if (out.size() > before) {
        low = Key::from(out.back().first);
        strict = true;
      }
      _mm_pause();
    }
  }

  bool scan_shared(Key &low, bool &strict, std::string_view end, uint64_t limit, TigonFields &out) {
    typename CXLTableBTreeOLC<N>::ScanBuffer buffer;
    std::array<uint64_t, CXLTableBTreeOLC<N>::BTreeLeaf::maxEntries> words;
    const size_t before = out.size();
    EbrGuard guard(ebr_);
    rows_.shared.scanOCC(low.view(), strict, end, limit - before, buffer,
        [&](auto, auto v, size_t i) {
          auto *s = rows_.resolve(v);
#ifndef NDEBUG
          TigonDebugHooks::run(TigonDebugHooks::scan_inspect, s);
#endif
          words[i] = s->load();
          return (words[i] & Shared::kValid) != 0;
        },
        [&](auto key, auto v, size_t i) {
          if (!(words[i] & Shared::kPrev) && key != low.view()) return false;
          auto &entry = out.emplace_back(key, std::string{});
          if (rows_.remote_read(rows_.resolve(v), &entry.second) != RowAccessStatus::kOk) {
            out.pop_back();
            return false;
          }
          return (words[i] & Shared::kNext) != 0;
        });
    if (out.size() == limit) return true;
    if (out.size() != before) {
      low = Key::from(out.back().first);
      strict = true;
    }
    return false;
  }

 public:
  void OnPhaseBarrierStart() override {
    has_phase_end_mem_ = false;
#ifndef LATENCY_SIM_COMPILE_OFF
    phase_start_sim_ = latency_sim::SnapshotCounters();
#endif
  }
  void PhaseStartSync() override {
    const auto start = Clock::now();
    {
      Scope scope(latency_sim::ExecutionClass::kBackground);
      memory_.PhaseStartSync();
    }
    phase_start_sync_us_ = std::chrono::duration_cast<std::chrono::microseconds>(
        Clock::now() - start).count();
  }
  void OnPhaseBarrierEnd() override {
#ifndef LATENCY_SIM_COMPILE_OFF
    phase_end_sim_ = latency_sim::SnapshotCounters();
#endif
    Scope scope(latency_sim::ExecutionClass::kBackground);
    dispatcher_.quiesce();
    memory_.PublishChunkFreeBytes();
    memory_.PhaseStartSync();
    end_ah_ = memory_.AllocatorFreeHwcc();
    end_as_ = memory_.AllocatorFreeSwcc();
    end_ch_ = memory_.ClusterChunkFreeHwcc();
    end_cs_ = memory_.ClusterChunkFreeSwcc();
    has_phase_end_mem_ = true;
    memory_.PhaseStartSync();
    dispatcher_.resume();
  }

  void PrintRpcLayout() const override {
    std::printf("TIGON_RPC_LAYOUT resp_meta_base=%p resp_meta_stride=%zu resp_payload_base=%p "
                "resp_payload_stride=%zu\n", static_cast<const void *>(ring_.RespSlotMetaBase()),
                ring_.RespSlotMetaStride(), ring_.RespSlotPayloadBase(), ring_.RespSlotPayloadStride());
    std::fflush(stdout);
  }

  void CollectSystemStats(TigonFields *out) const override {
    Scope scope(latency_sim::ExecutionClass::kBackground);
    auto field = [&](const std::string &key, uint64_t n) { out->emplace_back(key, std::to_string(n)); };
    const auto ah = has_phase_end_mem_ ? end_ah_ : memory_.AllocatorFreeHwcc();
    const auto as = has_phase_end_mem_ ? end_as_ : memory_.AllocatorFreeSwcc();
    const auto ch = has_phase_end_mem_ ? end_ch_ : memory_.ClusterChunkFreeHwcc();
    const auto cs = has_phase_end_mem_ ? end_cs_ : memory_.ClusterChunkFreeSwcc();
    out->emplace_back("tigon_mode", prism_ ? "prism" : "original");
    out->emplace_back("partition_boundaries_sha256", sha_);
    field("hwcc_used_bytes", memory_.config.hwcc_bytes - ah - ch);
    field("swcc_used_bytes", memory_.config.swcc_bytes - as - cs);
    field("swcc_free", as + cs);
    field("allocator_hwcc_free_bytes", ah);
    field("chunk_pool_free_hwcc_bytes", ch);
    field("allocator_swcc_free_bytes", as);
    field("chunk_pool_free_swcc_bytes", cs);
    field("delete_reclaimed_bytes", ebr_.DeleteReclaimedBytes());
    field("smeta_live_count", rows_.clock.tracker.size());
    field("delete_requests_total", delete_requests_total_.load(relaxed));
    field("delete_succeeded_total", delete_succeeded_total_.load(relaxed));
    field("delete_not_found_total", delete_not_found_total_.load(relaxed));
    field("priv_local_read_hits", rows_.priv_local_read_hits.load(relaxed));
    field("shared_fast_read_hits", rows_.shared_fast_read_hits.load(relaxed));
    field("migration_rpc_count", migration_rpc_count_.load(relaxed));
    field("move_out_count", rows_.move_out_count.load(relaxed));
    field("scan_hole_rpc_count", scan_hole_rpc_count_.load(relaxed));
    field("scan_leaf_write_locks", 0);
    field("scc_clwb_count", rows_.scc.scc_clwb_count.load(relaxed));
    field("scc_clflush_count", rows_.scc.scc_clflush_count.load(relaxed));
    field("phase_start_sync_us", phase_start_sync_us_);
#ifndef LATENCY_SIM_COMPILE_OFF
    for (auto [domain, name] : {std::pair{hw, "hwcc"}, {sw, "swcc"}, {priv, "priv"}}) {
      auto start = phase_start_sim_.Total(domain), end = phase_end_sim_.Total(domain);
      const std::string prefix = std::string("phase_sim_") + name;
      field(prefix + "_read", end.read - start.read);
      field(prefix + "_write", end.write - start.write);
      field(prefix + "_nt_write", end.nt_write - start.nt_write);
      field(prefix + "_writeback", end.writeback - start.writeback);
      field(prefix + "_invalidate", end.invalidate - start.invalidate);
    }
#endif
  }
#ifndef NDEBUG
  bool DebugMoveIn(std::string_view key) override {
    Scope scope(latency_sim::ExecutionClass::kForeground);
    return rows_.move_row_in(key) == MigrationStatus::kOk;
  }
  size_t DebugMoveOut(size_t limit) override {
    Scope scope(latency_sim::ExecutionClass::kForeground);
    return rows_.move_row_out(limit);
  }
#endif
};
}

std::unique_ptr<TigonKvEngine> OpenTigonEngine(MemoryConfig config, PartitionBoundaries boundaries,
                                             const std::vector<int> &cores, bool optimize) {
  ValidatePartitions(boundaries, config.node_count, config.key_bytes);
  auto id = IdentifyPartitions(boundaries);
  if (config.partition_boundaries_hash && config.partition_boundaries_hash != id.hash)
    throw std::invalid_argument("partition_boundaries_hash mismatch");
  config.partition_boundaries_hash = id.hash;
  if (uint64_t(config.node_count) * config.workers_per_host > StaticCapabilities().max_total_workers)
    throw std::invalid_argument("too many Tigon workers");
  switch (config.key_bytes) {
    case 8: return std::make_unique<Engine<8>>(config, std::move(boundaries), id.sha256, cores, optimize);
    case 16: return std::make_unique<Engine<16>>(config, std::move(boundaries), id.sha256, cores, optimize);
    case 32: return std::make_unique<Engine<32>>(config, std::move(boundaries), id.sha256, cores, optimize);
    default: throw std::invalid_argument("unsupported key_bytes");
  }
}
}
