#pragma once

#include <memory>
#include <optional>

#include "core/Table.h"
#include "protocol/Pasha/PolicyClock.h"
#include "protocol/TwoPLPasha/TwoPLPashaSCCWriteThrough.h"

namespace star {
enum class RowAccessStatus { kOk, kNotFound, kRetry, kBusy };
enum class PutStatus { kOk, kRetry, kNeedOwnerGrowth, kOutOfMemory };
enum class MigrationStatus { kOk, kNotFound, kHwccFull, kSwccFull };

struct TwoPLPashaMetadataShared {
  uint64_t word0;
  uint32_t lock_ref;
  uint8_t second_chance;
  uint8_t reserved;
  uint16_t value_len;

  static constexpr uint64_t kLatch = 1ull << 63, kModified = 1ull << 40;
  static constexpr uint64_t kNext = 1ull << 39, kPrev = 1ull << 38;
  static constexpr uint64_t kValid = 1ull << 37, kOffset = kValid - 1;
  static constexpr uint32_t kWriteLockMask = 1u << 31, kReaderUnit = 1u << 16;
  static constexpr uint32_t kReaders = kWriteLockMask - kReaderUnit;
  static constexpr auto relaxed = std::memory_order_relaxed;

  void initialize(uint64_t word, uint16_t size) {
    latency_sim::FixedLatencyAtomicStoreRaw(&lock_ref, 0u, relaxed, hw);
    touch();
    latency_sim::FixedLatencyMemoryStore(hw, &reserved, uint8_t{0});
    set_length(size);
    unlock(word);
  }

  LATENCY_SIM_FORCE_INLINE uint64_t load() const {
    return latency_sim::FixedLatencyAtomicLoadRaw(&word0, std::memory_order_acquire, hw);
  }
  LATENCY_SIM_FORCE_INLINE uint64_t lock() {
    for (;;) {
      auto w = latency_sim::FixedLatencyAtomicLoadRaw(&word0, relaxed, hw);
      if (!(w & kLatch) && latency_sim::FixedLatencyAtomicCompareExchangeRaw(
          &word0, w, w | kLatch, std::memory_order_acquire, relaxed, hw)) return w;
      _mm_pause();
    }
  }
  LATENCY_SIM_FORCE_INLINE void publish_locked(uint64_t word) {
    latency_sim::FixedLatencyAtomicStoreRaw(&word0, word | kLatch, std::memory_order_release, hw);
  }
  LATENCY_SIM_FORCE_INLINE void unlock(uint64_t word) {
    latency_sim::FixedLatencyAtomicStoreRaw(&word0, word & ~kLatch, std::memory_order_release, hw);
  }
  void set_bit(uint64_t bit, bool set) {
    auto word = lock();
    unlock(set ? word | bit : word & ~bit);
  }
  LATENCY_SIM_FORCE_INLINE uint16_t length() const {
    return latency_sim::FixedLatencyMemoryLoad(hw, &value_len);
  }
  LATENCY_SIM_FORCE_INLINE void set_length(uint16_t size) {
    latency_sim::FixedLatencyMemoryStore(hw, &value_len, size);
  }
  LATENCY_SIM_FORCE_INLINE void touch() {
    latency_sim::FixedLatencyAtomicStoreRaw(&second_chance, uint8_t{1}, relaxed, hw);
  }
  LATENCY_SIM_FORCE_INLINE uint32_t locks() const {
    return latency_sim::FixedLatencyAtomicLoadRaw(&lock_ref, std::memory_order_acquire, hw);
  }
  LATENCY_SIM_FORCE_INLINE bool cas(uint32_t &expected, uint32_t desired, std::memory_order order) {
    return latency_sim::FixedLatencyAtomicCompareExchangeRaw(&lock_ref, expected, desired,
                                                            order, relaxed, hw);
  }
  LATENCY_SIM_FORCE_INLINE void add(uint32_t delta, std::memory_order order) {
    auto lr = latency_sim::FixedLatencyAtomicLoadRaw(&lock_ref, relaxed, hw);
    while (!cas(lr, lr + delta, order)) _mm_pause();
  }
  void write_lock() {
    auto lr = locks();
    while (!cas(lr, lr | kWriteLockMask, std::memory_order_acquire)) _mm_pause();
    while (locks() & kReaders) _mm_pause();
  }
  void write_lock_release(uint64_t word) {
    publish_locked(word);
    touch();
    auto lr = locks();
    while (!cas(lr, lr & ~kWriteLockMask, std::memory_order_release)) _mm_pause();
    unlock(word);
  }

  RowAccessStatus PinRef() {
    auto lr = locks();
    for (;;) {
      if (lr & kWriteLockMask) {
        if (!(load() & kValid)) return RowAccessStatus::kRetry;
        lr = locks();
      } else if ((lr & UINT16_MAX) == UINT16_MAX) {
        return RowAccessStatus::kBusy;
      } else if (cas(lr, lr + 1, std::memory_order_acquire)) {
        if (load() & kValid) return RowAccessStatus::kOk;
        add(-1u, std::memory_order_release);
        return RowAccessStatus::kRetry;
      }
      _mm_pause();
    }
  }
};

static_assert(sizeof(TwoPLPashaMetadataShared) == 16);
static_assert(offsetof(TwoPLPashaMetadataShared, lock_ref) == 8 &&
              offsetof(TwoPLPashaMetadataShared, second_chance) == 12 &&
              offsetof(TwoPLPashaMetadataShared, value_len) == 14);

class SmetaRefGuard {
 public:
  explicit SmetaRefGuard(TwoPLPashaMetadataShared *s) : row_(s), status_(s->PinRef()) {}
  SmetaRefGuard(const SmetaRefGuard &) = delete;
  ~SmetaRefGuard() {
    if (status_ == RowAccessStatus::kOk) row_->add(-1u, std::memory_order_release);
  }
  RowAccessStatus status() const { return status_; }

 private:
  TwoPLPashaMetadataShared *row_;
  RowAccessStatus status_;
};

struct TwoPLPashaMetadataLocal {
  uint32_t latch;
  uint16_t value_len;
  uint8_t priv_class_idx;
  uint8_t flags_and_scc_class;
  cxl_shm::CxlOffsetPtr<TwoPLPashaMetadataShared, priv> migrated_row;
  cxl_shm::CxlOffsetPtr<void, priv> scc_data;
  ClockTrackerNode *clock_node;
  char data[];

  static constexpr uint8_t kMigrated = 1, kDirty = 2, kHasData = 4, kDetached = 8;
  static constexpr size_t bytes(uint8_t idx) { return size_t{64} << idx; }
  static uint8_t size_class(size_t length) {
    uint8_t idx = 0;
    while (bytes(idx) < length + sizeof(TwoPLPashaMetadataLocal)) ++idx;
    return idx;
  }
  LATENCY_SIM_FORCE_INLINE void lock() {
    constexpr auto relaxed = std::memory_order_relaxed;
    for (;;) {
      auto v = latency_sim::FixedLatencyAtomicLoadRaw(&latch, relaxed, priv);
      if (!v && latency_sim::FixedLatencyAtomicCompareExchangeRaw(
          &latch, v, 1u, std::memory_order_acquire, relaxed, priv)) return;
      _mm_pause();
    }
  }
  LATENCY_SIM_FORCE_INLINE void unlock() {
    latency_sim::FixedLatencyAtomicStoreRaw(&latch, 0u, std::memory_order_release, priv);
  }
  LATENCY_SIM_FORCE_INLINE uint8_t flags() const {
    return latency_sim::FixedLatencyMemoryLoad(priv, &flags_and_scc_class);
  }
  LATENCY_SIM_FORCE_INLINE void set_flags(uint8_t v) {
    latency_sim::FixedLatencyMemoryStore(priv, &flags_and_scc_class, v);
  }
  LATENCY_SIM_FORCE_INLINE uint8_t index() const {
    return latency_sim::FixedLatencyMemoryLoad(priv, &priv_class_idx);
  }
  size_t slot_bytes() const { return bytes(index()); }
  size_t data_capacity() const { return slot_bytes() - sizeof(*this); }
  size_t scc_capacity() const { return bytes(flags() >> 4); }
  LATENCY_SIM_FORCE_INLINE uint16_t length() const {
    return latency_sim::FixedLatencyMemoryLoad(priv, &value_len);
  }
  LATENCY_SIM_FORCE_INLINE void set_length(uint16_t size) {
    latency_sim::FixedLatencyMemoryStore(priv, &value_len, size);
  }
  LATENCY_SIM_FORCE_INLINE ClockTrackerNode *node() const {
    return latency_sim::FixedLatencyMemoryLoad(priv, &clock_node);
  }
  LATENCY_SIM_FORCE_INLINE void set_node(ClockTrackerNode *node) {
    latency_sim::FixedLatencyMemoryStore(priv, &clock_node, node);
  }
  void update(std::string_view value, uint8_t state) {
    if (!value.empty()) latency_sim::FixedLatencyCopyLocalToShared(priv, data, value.data(), value.size());
    set_length(value.size());
    set_flags(state | kDirty);
  }
  void initialize(uint8_t idx, std::string_view value) {
    latency_sim::FixedLatencyMemoryStore(priv, &priv_class_idx, idx);
    migrated_row.Reset();
    scc_data.Reset();
    set_node(nullptr);
    update(value, 0);
    unlock();
  }
};

static_assert(sizeof(TwoPLPashaMetadataLocal) == 32);
static_assert(offsetof(TwoPLPashaMetadataLocal, value_len) == 4 &&
              offsetof(TwoPLPashaMetadataLocal, priv_class_idx) == 6 &&
              offsetof(TwoPLPashaMetadataLocal, flags_and_scc_class) == 7 &&
              offsetof(TwoPLPashaMetadataLocal, migrated_row) == 8 &&
              offsetof(TwoPLPashaMetadataLocal, scc_data) == 16 &&
              offsetof(TwoPLPashaMetadataLocal, clock_node) == 24 &&
              offsetof(TwoPLPashaMetadataLocal, data) == 32);

#ifndef NDEBUG
struct TigonDebugHooks {
  using Hook = void (*)(TwoPLPashaMetadataShared *);
  inline static std::atomic<Hook> after_invalidate{}, before_remove{}, after_insert{},
                                  fast_reader{}, scan_inspect{};
  inline static std::atomic<bool> fail_migration{}, fail_growth{};
  static void run(const std::atomic<Hook> &hook, TwoPLPashaMetadataShared *row) {
    if (auto fn = hook.load(std::memory_order_acquire)) fn(row);
  }
};
#endif

template <size_t N>
class TwoPLPashaHelper {
  using Local = TwoPLPashaMetadataLocal;
  using Shared = TwoPLPashaMetadataShared;
  using Key = FixedBytesKey<N>;
  using Entry = typename TableBTreeOLC<N>::ScanEntry;
  using LocalValue = BTreeOLCValue<priv>;
  using SharedValue = BTreeOLCValue<hw>;
  using Kind = CXL_EBR::Kind;
  static constexpr auto local_pool = MemoryPool::kOwnerPrivateSwcc;
  static constexpr auto shared_pool = MemoryPool::kSwcc;
  static constexpr auto meta_pool = MemoryPool::kHwcc;
  static constexpr auto relaxed = std::memory_order_relaxed;

  struct LockedRows {
    Local *prev, *cur, *next;
    LockedRows(Local *p, Local *c, Local *n) : prev(p), cur(c), next(n) {
      if (prev) prev->lock();
      cur->lock();
      if (next) next->lock();
    }
    LockedRows(const LockedRows &) = delete;
    ~LockedRows() {
      if (next) next->unlock();
      cur->unlock();
      if (prev) prev->unlock();
    }
  };

  class Slot {
    CXLMemory &memory_;
    MemoryPool domain_;
    size_t size_;
    void *ptr_;

   public:
    Slot(CXLMemory &m, MemoryPool pool, size_t bytes)
        : memory_(m), domain_(pool), size_(bytes), ptr_(bytes ? m.TryAllocate(pool, bytes) : nullptr) {}
    Slot(const Slot &) = delete;
    ~Slot() { if (ptr_) memory_.Free(domain_, ptr_, size_); }
    void *get() const { return ptr_; }
    void publish() { ptr_ = nullptr; }
  };

 public:
  TwoPLPashaHelper(CXLMemory &m, CXL_EBR &e, bool optimize = true)
      : memory(m), ebr(e), table(m, e), shared(m, e), scc(m.config.node_id),
        clock(m, CXLTableBTreeOLC<N>::BTreeLeaf::maxEntries), optimize_(optimize) {}

  CXLMemory &memory;
  CXL_EBR &ebr;
  TableBTreeOLC<N> table;
  CXLTableBTreeOLC<N> shared;
  TwoPLPashaSCCWriteThrough scc;
  PolicyClock clock;
  std::atomic<uint64_t> priv_local_read_hits{0}, shared_fast_read_hits{0}, move_out_count{0};

  Local *resolve(LocalValue v) const {
    return memory.resolve<Local>(local_pool, v.offset(), sizeof(Local));
  }
  Shared *resolve(SharedValue v) const {
    return memory.resolve<Shared>(meta_pool, v.offset(), sizeof(Shared));
  }

  void Recover() {
    table.for_each_live([&](auto key, LocalValue v) {
      auto *l = resolve(v);
      const auto flags = l->flags();
      CX_CHECK(l->index() <= 11 && !(flags & Local::kDetached) && l->length() <= l->data_capacity());
      memory.ReserveRecoveredSlot(local_pool, l->slot_bytes(), l);
      if (flags & Local::kHasData) {
        CX_CHECK((flags >> 4) <= 11 && l->scc_capacity() >= l->data_capacity());
        memory.ReserveRecoveredSlot(shared_pool, l->scc_capacity(), l->scc_data.get(memory.base()));
      }
      if (flags & Local::kMigrated) {
        auto *s = l->migrated_row.get(memory.base());
        memory.ReserveRecoveredSlot(meta_pool, sizeof(Shared), s);
        CX_CHECK((flags & Local::kHasData) && (s->load() & Shared::kValid) &&
                 (s->load() & Shared::kOffset) == l->scc_data.LoadOffset() &&
                 s->length() <= l->data_capacity());
        clock.TrackRecovered(l, s, key);
      } else {
        l->set_node(nullptr);
      }
    });
  }

  RowAccessStatus remote_read(Shared *s, std::string *out) {
    uint64_t word;
    for (;;) {
      auto lr = s->locks();
      if (lr & Shared::kWriteLockMask) {
        if (!(s->load() & Shared::kValid)) return RowAccessStatus::kRetry;
      } else if ((lr & Shared::kReaders) != Shared::kReaders &&
                 s->cas(lr, lr + Shared::kReaderUnit, std::memory_order_acquire)) {
        word = s->load();
        if ((word & Shared::kValid) && (word & scc.self_bit)) {
          shared_fast_read_hits.fetch_add(1, relaxed);
#ifndef NDEBUG
          TigonDebugHooks::run(TigonDebugHooks::fast_reader, s);
#endif
          break;
        }
        s->add(-Shared::kReaderUnit, std::memory_order_release);
        if (!(word & Shared::kValid)) return RowAccessStatus::kRetry;
        word = s->lock();
        if (!(word & Shared::kValid)) {
          s->unlock(word);
          return RowAccessStatus::kRetry;
        }
        if (!(word & scc.self_bit)) {
          word = scc.prepare_read(word, payload(word), s->length());
          s->publish_locked(word);
        }
        s->add(Shared::kReaderUnit, std::memory_order_acquire);
        s->unlock(word);
        break;
      }
      _mm_pause();
    }
    struct Reader {
      Shared *row;
      ~Reader() {
        row->touch();
        row->add(-Shared::kReaderUnit, std::memory_order_release);
      }
    } reader{s};
    scc.do_read(payload(word), s->length(), out);
    return RowAccessStatus::kOk;
  }

  RowAccessStatus read(Local *l, std::string *out, bool prism_fallback = false) {
    std::unique_lock lock(*l);
    auto state = l->flags();
    if (state & Local::kDetached) return RowAccessStatus::kRetry;
    if (state & Local::kMigrated) {
      if (prism_fallback) return RowAccessStatus::kRetry;
      auto *shared_row = l->migrated_row.get(memory.base());
      lock.unlock();
      return remote_read(shared_row, out);
    }
    if (out) {
      latency_sim::FixedLatencySharedReadView view(priv, l->data, l->length());
      out->assign(view.sv());
    }
    priv_local_read_hits.fetch_add(1, relaxed);
    return RowAccessStatus::kOk;
  }

  RowAccessStatus local_get(std::string_view key, std::string *out, bool prism_fallback = false) {
    EbrGuard guard(ebr);
    LocalValue v;
    if (!table.lookup(key, v)) return RowAccessStatus::kNotFound;
    return read(resolve(v), out, prism_fallback);
  }

  PutStatus remote_update(Shared *s, std::string_view value, bool owner = false,
                          void *replacement = nullptr) {
    auto word = s->lock();
    if (!(word & Shared::kValid)) {
      s->unlock(word);
      return PutStatus::kRetry;
    }
    if (!owner && value.size() > s->length()) {
      s->unlock(word);
      return PutStatus::kNeedOwnerGrowth;
    }
    s->write_lock();
    auto *data = replacement ? replacement : payload(word);
    scc.do_write(data, value);
    s->set_length(value.size());
    word = scc.finish_write(word, data, value.size());
    if (replacement)
      word = (word & ~Shared::kOffset) | memory.pointer_to_offset(shared_pool, replacement);
    s->write_lock_release(word | Shared::kModified);
    return PutStatus::kOk;
  }

  PutStatus upsert(const Key &key, std::string_view value, bool prism_fallback = false) {
    for (;;) {
      EbrGuard guard(ebr);
      LocalValue v;
      if (!table.lookup(key.view(), v)) {
        auto result = insert_and_update_next_key_info(key, value);
        if (result == InsertResult::kInserted) return PutStatus::kOk;
        if (result == InsertResult::kOutOfMemory) return PutStatus::kOutOfMemory;
        continue;
      }
      auto *l = resolve(v);
      {
        std::lock_guard lock(*l);
        auto flags = l->flags();
        if (flags & Local::kDetached) continue;
        if (prism_fallback && (flags & Local::kMigrated)) return PutStatus::kRetry;
        if (value.size() <= l->data_capacity()) return update(l, flags, value);
      }
      auto status = grow(key.view(), value, prism_fallback);
      if (status != PutStatus::kRetry || prism_fallback) return status;
      _mm_pause();
    }
  }

  MigrationStatus move_row_in(std::string_view key) {
    for (unsigned attempt = 0; ; ++attempt) {
      MigrationStatus result = MigrationStatus::kNotFound;
      bool inserted = false;
      {
        EbrGuard guard(ebr);
        std::lock_guard lock(clock.tracker);
        table.lookup_with_adjacent(key, [&](auto *p, const Entry &cur, auto *n) {
          LockedRows rows(local(p), resolve(cur.value), local(n));
          if (rows.cur->flags() & Local::kMigrated) {
            rows.cur->migrated_row.get(memory.base())->touch();
            result = MigrationStatus::kOk;
          } else {
            result = move_from_btree_to_shared_region(cur.key, rows);
            inserted = result == MigrationStatus::kOk;
          }
          return true;
        });
      }
      if (inserted && clock.pressure()) move_row_out(1);
      if (result != MigrationStatus::kHwccFull || attempt >= 2) return result;
      ebr.SealAndTryReclaim();
      if (!attempt) {
        memory.allocator.DrainAllCaches();
      } else {
        const auto evicted = move_row_out(128);
        ebr.SealAndTryReclaim();
        if (evicted < 128 || memory.AllocatorFreeHwcc() < memory.HwccGlobalLowWatermark()) {
          for (uint32_t i = 0; i < memory.config.node_count; ++i)
            if (i != memory.config.node_id) memory.HintMoveout(i);
        }
      }
    }
  }

  size_t move_row_out(size_t limit) {
    EbrGuard guard(ebr);
    const auto count = clock.move_row_out(limit, [&](ClockTrackerNode &victim) {
      return move_from_btree_to_partition(victim) == RowAccessStatus::kOk;
    });
    move_out_count.fetch_add(count, relaxed);
    return count;
  }

  bool delete_and_update_next_key_info(std::string_view key) {
    for (;;) {
      {
        EbrGuard guard(ebr);
        auto status = erase(key);
        if (status == RowAccessStatus::kOk) return true;
        if (status == RowAccessStatus::kNotFound) return false;
      }
      _mm_pause();
    }
  }

 private:
  const bool optimize_;
  TwoPLPashaSharedDataSCC *payload(uint64_t word) const {
    return memory.resolve<TwoPLPashaSharedDataSCC>(shared_pool, word & Shared::kOffset, 64);
  }
  Local *local(const Entry *entry) const { return entry ? resolve(entry->value) : nullptr; }
  static bool real(Local *l) { return !l || (l->flags() & Local::kMigrated); }

  void neighbor(Local *l, uint64_t bit, bool set) {
    if (l && (l->flags() & Local::kMigrated))
      l->migrated_row.get(memory.base())->set_bit(bit, set);
  }

  void adjacent(const LockedRows &rows, bool migrated) {
    neighbor(rows.prev, Shared::kNext, migrated);
    neighbor(rows.next, Shared::kPrev, migrated);
  }

  InsertResult insert_and_update_next_key_info(const Key &key, std::string_view value) {
    return table.insert_and_process_adjacent_tuples(key, [&](auto *prev, LocalValue &out, auto *next) {
      const auto idx = Local::size_class(value.size());
      Slot slot(memory, local_pool, Local::bytes(idx));
      if (!slot.get()) return false;
      auto *l = new (slot.get()) Local;
      l->initialize(idx, value);
      LockedRows rows(local(prev), l, local(next));
      adjacent(rows, false);
      out = LocalValue::stage(memory.pointer_to_offset(local_pool, l));
      slot.publish();
      return true;
    });
  }

  PutStatus update(Local *l, uint8_t flags, std::string_view value) {
    if (flags & Local::kMigrated)
      return remote_update(l->migrated_row.get(memory.base()), value, true);
    l->update(value, flags);
    return PutStatus::kOk;
  }

  void retire_local(Local *l, bool deleted) {
    if (l->flags() & Local::kHasData)
      ebr.Retire(Kind::kSharedRow, l->scc_data.get(memory.base()), l->scc_capacity(), deleted);
    ebr.Retire(Kind::kPrivRow, l, l->slot_bytes(), deleted);
  }

  PutStatus grow(std::string_view key, std::string_view value, bool prism_fallback) {
    std::lock_guard lock(clock.tracker);
    PutStatus status = PutStatus::kRetry;
    LocalValue old;
    if (table.update_value(key, old, [&](LocalValue v, LocalValue &out) {
      auto *l = resolve(v);
      std::lock_guard row(*l);
      auto flags = l->flags();
      bool migrated = flags & Local::kMigrated;
      if (migrated && prism_fallback) return false;
      if (value.size() <= l->data_capacity()) {
        status = update(l, flags, value);
        return false;
      }
      const auto idx = Local::size_class(value.size());
      const auto bytes = Local::bytes(idx);
      Slot slot(memory, local_pool, bytes);
#ifndef NDEBUG
      if (TigonDebugHooks::fail_growth.load(relaxed)) {
        status = PutStatus::kOutOfMemory;
        return false;
      }
#endif
      Slot data(memory, shared_pool, migrated ? bytes : 0);
      if (!slot.get() || (migrated && !data.get())) {
        status = PutStatus::kOutOfMemory;
        return false;
      }
      auto *fresh = new (slot.get()) Local;
      fresh->initialize(idx, value);
      if (migrated) {
        auto *s = l->migrated_row.get(memory.base());
        status = remote_update(s, value, true, data.get());
        if (status != PutStatus::kOk) return false;
        fresh->scc_data.Store(memory.base(), data.get());
        fresh->migrated_row.Store(memory.base(), s);
        fresh->set_flags(Local::kMigrated | Local::kHasData | (idx << 4));
        auto *node = l->node();
        fresh->set_node(node);
        node->lmeta = fresh;
        data.publish();
      }
      l->set_flags(flags | Local::kDetached);
      out = LocalValue::stage(memory.pointer_to_offset(local_pool, fresh));
      slot.publish();
      status = PutStatus::kOk;
      return true;
    })) retire_local(resolve(old), false);
    return status;
  }

  MigrationStatus move_from_btree_to_shared_region(const Key &key, LockedRows &rows) {
    auto *l = rows.cur;
    const auto flags = l->flags();
    const auto len = l->length();
    const bool reuse = (flags & Local::kHasData) && l->scc_capacity() >= l->data_capacity();
    const auto idx = reuse ? flags >> 4 : l->index();
    Slot meta(memory, meta_pool, sizeof(Shared));
    if (!meta.get()) return MigrationStatus::kHwccFull;
    Slot fresh(memory, shared_pool, reuse ? 0 : Local::bytes(idx));
    auto *data = reuse ? l->scc_data.get(memory.base()) : fresh.get();
    if (!data) return MigrationStatus::kSwccFull;
    auto *s = new (meta.get()) Shared;
    auto node = std::make_unique<ClockTrackerNode>(
        ClockTrackerNode{l, s, FixedBytesKey<32>::from(key.view())});
    auto word = memory.pointer_to_offset(shared_pool, data) | Shared::kValid |
                (real(rows.prev) ? Shared::kPrev : 0) | (real(rows.next) ? Shared::kNext : 0);
    if (!reuse || !optimize_ || (flags & Local::kDirty)) {
      scc.copy_from_private(data, l->data, len);
      word = scc.finish_write(word, data, len);
    } else {
      word |= scc.self_bit;
    }
    s->initialize(word, len);
#ifndef NDEBUG
    if (TigonDebugHooks::fail_migration.load(relaxed)) return MigrationStatus::kHwccFull;
#endif
    auto result = shared.insert(key, SharedValue::stage(memory.pointer_to_offset(meta_pool, s)));
    if (result == InsertResult::kOutOfMemory) return MigrationStatus::kHwccFull;
    CX_CHECK(result == InsertResult::kInserted);
    fresh.publish();
    meta.publish();
#ifndef NDEBUG
    TigonDebugHooks::run(TigonDebugHooks::after_insert, s);
#endif
    adjacent(rows, true);
    if (!reuse && (flags & Local::kHasData))
      ebr.Retire(Kind::kSharedRow, l->scc_data.get(memory.base()), l->scc_capacity());
    l->scc_data.Store(memory.base(), data);
    l->migrated_row.Store(memory.base(), s);
    l->set_flags(Local::kMigrated | Local::kHasData | (idx << 4));
    l->set_node(node.get());
    clock.tracker.track(node.release());
    return MigrationStatus::kOk;
  }

  struct Snapshot {
    uint64_t word;
    uint16_t length;
  };

  static RowAccessStatus invalidate(Shared *s, Snapshot &snapshot) {
    auto word = s->lock();
    uint32_t expected = 0;
    if (!(word & Shared::kValid) ||
        !s->cas(expected, Shared::kWriteLockMask, std::memory_order_acquire)) {
      s->unlock(word);
      return RowAccessStatus::kBusy;
    }
    snapshot = {word, s->length()};
    s->unlock(word & ~Shared::kValid);
#ifndef NDEBUG
    TigonDebugHooks::run(TigonDebugHooks::after_invalidate, s);
#endif
    return RowAccessStatus::kOk;
  }

  RowAccessStatus move_from_btree_to_partition(ClockTrackerNode &node) {
    auto key = node.key.view();
    RowAccessStatus status = RowAccessStatus::kBusy;
    const bool found = table.lookup_with_adjacent(key, [&](auto *prev, const Entry &cur, auto *next) {
      LockedRows rows(local(prev), resolve(cur.value), local(next));
      auto *l = rows.cur;
      CX_CHECK(l == node.lmeta && l->node() == &node);
      Snapshot snap;
      status = invalidate(node.smeta, snap);
      if (status != RowAccessStatus::kOk) return true;
      adjacent(rows, false);
#ifndef NDEBUG
      TigonDebugHooks::run(TigonDebugHooks::before_remove, node.smeta);
#endif
      if ((snap.word & Shared::kModified) || !optimize_) {
        auto *data = payload(snap.word);
        CX_CHECK(snap.length <= l->data_capacity());
        scc.prepare_read(snap.word, data, snap.length);
        latency_sim::FixedLatencyMemcpySharedToShared(priv, l->data, sw, data, snap.length);
        l->set_length(snap.length);
      }
      CX_CHECK(shared.remove(key));
      l->migrated_row.Reset();
      l->set_flags(l->flags() & ~(Local::kMigrated | Local::kDirty));
      l->set_node(nullptr);
      return true;
    });
    CX_CHECK(found);
    if (status == RowAccessStatus::kOk) ebr.Retire(Kind::kSmeta, node.smeta);
    return status;
  }

  RowAccessStatus erase(std::string_view key) {
    Local *l = nullptr;
    Shared *s = nullptr;
    {
      std::lock_guard lock(clock.tracker);
      std::optional<LockedRows> rows;
      const bool removed = table.remove_and_process_adjacent_tuples(key,
          [&](auto *prev, const Entry &cur, auto *next) {
            l = resolve(cur.value);
            rows.emplace(local(prev), l, local(next));
            if (l->flags() & Local::kMigrated) {
              s = l->migrated_row.get(memory.base());
              Snapshot snap;
              if (invalidate(s, snap) != RowAccessStatus::kOk) return false;
              CX_CHECK(shared.remove(key, true));
            }
            return true;
          }, [&] {
            neighbor(rows->prev, Shared::kNext, real(rows->next));
            neighbor(rows->next, Shared::kPrev, real(rows->prev));
            if (s) {
              clock.tracker.untrack(l->node());
              l->set_node(nullptr);
            }
            l->set_flags(l->flags() | Local::kDetached);
            rows.reset();
          });
      if (!removed) return l ? RowAccessStatus::kBusy : RowAccessStatus::kNotFound;
    }
    if (s) ebr.Retire(Kind::kSmeta, s, sizeof(Shared), true);
    retire_local(l, true);
    return RowAccessStatus::kOk;
  }
};
}
