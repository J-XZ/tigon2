#pragma once

#include <immintrin.h>
#include <latency_sim/bulk_access.h>
#include <latency_sim/scope.h>

#include <array>
#include <cstddef>
#include <mutex>
#include <unordered_map>

#include "core/Context.h"
#include "cxl_shm/allocator.h"
#include "cxl_shm/pool.h"

namespace star {
using cxl_shm::MemoryPool;
using latency_sim::MemoryDomain;
using Scope = latency_sim::ScopeGuard;
inline constexpr auto hw = MemoryDomain::kHwcc;
inline constexpr auto sw = MemoryDomain::kSwcc;
inline constexpr auto priv = MemoryDomain::kOwnerPrivateSwcc;

LATENCY_SIM_FORCE_INLINE uint64_t FixedLatencyAtomicFetchAddRaw(
    uint64_t *word, uint64_t delta, std::memory_order order, MemoryDomain domain) {
  auto old = latency_sim::FixedLatencyAtomicLoadRaw(word, std::memory_order_relaxed, domain);
  while (!latency_sim::FixedLatencyAtomicCompareExchangeRaw(
      word, old, old + delta, order, std::memory_order_relaxed, domain)) _mm_pause();
  return old;
}

struct HwScalar {
  uint64_t value;
  LATENCY_SIM_FORCE_INLINE uint64_t load(std::memory_order order = std::memory_order_acquire) const {
    return latency_sim::FixedLatencyAtomicLoadRaw(&value, order, hw);
  }
  LATENCY_SIM_FORCE_INLINE void store(uint64_t v, std::memory_order order = std::memory_order_release) {
    latency_sim::FixedLatencyAtomicStoreRaw(&value, v, order, hw);
  }
  LATENCY_SIM_FORCE_INLINE bool cas(uint64_t &expected, uint64_t desired) {
    return latency_sim::FixedLatencyAtomicCompareExchangeRaw(
        &value, expected, desired, std::memory_order_acq_rel, std::memory_order_acquire, hw);
  }
  LATENCY_SIM_FORCE_INLINE uint64_t fetch_add(uint64_t delta, std::memory_order order) {
    return FixedLatencyAtomicFetchAddRaw(&value, delta, order, hw);
  }
  LATENCY_SIM_FORCE_INLINE uint64_t exchange(uint64_t v, std::memory_order order) {
    uint64_t old = 0;
    while (!latency_sim::FixedLatencyAtomicCompareExchangeRaw(
        &value, old, v, order, std::memory_order_relaxed, hw)) _mm_pause();
    return old;
  }
};
struct alignas(64) HwWord : HwScalar {};
static_assert(sizeof(HwWord) == 64);

struct Bootstrap {
  HwScalar init_state, layout_version, key_bytes, fixed_value_size, mode;
  HwScalar partition_boundaries_hash, node_count, workers_per_host, max_value_bytes;
  HwScalar root_hwcc_offset, priv_root_offsets[16];
  HwScalar ebr_offset, ring_meta_offset, resp_meta_offset, ring_data_offset, resp_data_offset;
  HwScalar control_page_offset;
};
static_assert(sizeof(Bootstrap) <= 320);
static_assert(sizeof(Bootstrap) + sizeof(cxl_shm::Superblock) <= 448);

struct alignas(64) ControlPage {
  HwWord moveout_hint[16];
  HwWord node_chunk_free_hwcc_bytes[16];
  HwWord node_chunk_free_swcc_bytes[16];
  HwWord phase_start_sync;
  std::byte reserved[4096 - 49 * sizeof(HwWord)];
};
static_assert(sizeof(ControlPage) == 4096);

class CXLMemory;
class FixedChunkPool {
 public:
  FixedChunkPool(CXLMemory &memory, MemoryPool domain);
  void *TryAllocate(size_t slot_bytes);
  void Free(void *ptr, size_t slot_bytes);
  void ReserveRecoveredSlot(size_t slot_bytes, void *ptr);

 private:
  struct Chunk {
    char *base;
    size_t slot_bytes, available;
    std::array<uint64_t, 4> free_bits;
    Chunk *prev, *next;
  };
  size_t Index(size_t bytes) const;
  char *Base(void *ptr) const;
  Chunk &Register(char *base, size_t bytes, size_t index);
  void Link(Chunk &chunk, size_t index);
  void Unlink(Chunk &chunk, size_t index);
  void Take(Chunk &chunk, size_t index, size_t slot);
  void Account(int64_t bytes);

  CXLMemory &memory_;
  const MemoryPool domain_;
  const size_t chunk_bytes_;
  std::mutex mutex_;
  std::unordered_map<char *, Chunk> chunks_;
  std::array<Chunk *, 7> partial_{};
};

class CXLMemory {
 public:
  explicit CXLMemory(const MemoryConfig &config);
  void Publish();
  void *base() const { return pool.bar2_base(); }

  LATENCY_SIM_FORCE_INLINE uint64_t pointer_to_offset(MemoryPool domain, const void *p,
                                                     size_t bytes = 1) const {
    const auto off = reinterpret_cast<uintptr_t>(p) - reinterpret_cast<uintptr_t>(base());
    Validate(domain, off, bytes);
    return off;
  }
  template <class T = void>
  LATENCY_SIM_FORCE_INLINE T *resolve(MemoryPool domain, uint64_t off, size_t bytes = 1) const {
    Validate(domain, off, bytes);
    return reinterpret_cast<T *>(static_cast<char *>(base()) + off);
  }

  FixedChunkPool &Chunks(MemoryPool domain);
  void ReserveRecoveredSlot(MemoryPool domain, size_t slot_bytes, void *ptr);
  void *TryAllocate(MemoryPool domain, size_t slot_bytes);
  void Free(MemoryPool domain, void *ptr, size_t slot_bytes);
  void *TryAllocatePage(MemoryPool domain);
  void DebugSetFailHwccPageAllocAfter(int countdown);

  uint64_t AllocatorFreeHwcc() const { return allocator.GetFreeMemory(MemoryPool::kHwcc); }
  uint64_t AllocatorFreeSwcc() const { return allocator.GetFreeMemory(MemoryPool::kSwcc); }
  uint64_t ClusterChunkFreeHwcc() const;
  uint64_t ClusterChunkFreeSwcc() const;
  uint64_t TotalFreeHwcc() const { return AllocatorFreeHwcc() + ClusterChunkFreeHwcc(); }
  uint64_t TotalFreeSwcc() const { return AllocatorFreeSwcc() + ClusterChunkFreeSwcc(); }
  uint64_t HwccSoftBudgetPerNode() const { return usable_hwcc_ * 4 / 5 / config.node_count; }
  uint64_t HwccGlobalLowWatermark() const { return usable_hwcc_ / 5; }
  void HintMoveout(uint32_t node) {
    CX_CHECK(node < config.node_count);
    control->moveout_hint[node].store(1, std::memory_order_release);
  }
  bool TakeMoveoutHint() {
    return control->moveout_hint[config.node_id].exchange(0, std::memory_order_acquire) != 0;
  }
  void PhaseStartSync();

  const MemoryConfig config;
  cxl_shm::CxlMemoryPool pool;
  cxl_shm::SharedAllocator allocator;
  Bootstrap *const bootstrap;
  ControlPage *control;
  void *ebr_table;
  bool fresh_init = false;
  FixedChunkPool SmetaChunkPool, PrivChunkPool, SharedChunkPool;

 private:
  LATENCY_SIM_FORCE_INLINE void Validate(MemoryPool domain, uint64_t off, size_t bytes) const {
    const auto h = config.hwcc_bytes;
    const auto upper = domain == MemoryPool::kHwcc ? h : h + config.swcc_bytes;
    CX_CHECK(bytes && off >= (domain == MemoryPool::kHwcc ? 1 : h) &&
             off < upper && bytes <= upper - off);
  }
  uint64_t usable_hwcc_;
#ifndef NDEBUG
  std::atomic<int> fail_after_{-1};
#endif
};
}
