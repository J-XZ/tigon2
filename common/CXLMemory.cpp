#include "common/CXLMemory.h"

#include <cxl_shm/shared_ebr.h>

#include <algorithm>

#include "common/MPSCRingBuffer.h"

namespace star {
namespace {
constexpr uint64_t kLayoutVersion = 1;
MemoryConfig Checked(const MemoryConfig &c) {
  if (!c.node_count || c.node_count > 16 || c.node_id >= c.node_count ||
      !c.workers_per_host || c.workers_per_host > 63 || c.extra_swcc_bytes ||
      (c.key_bytes != 8 && c.key_bytes != 16 && c.key_bytes != 32) ||
      c.fixed_value_size > c.max_value_bytes || c.max_value_bytes > UINT16_MAX ||
      (c.mode != TigonMode::kOriginal && c.mode != TigonMode::kPrism) ||
      c.hwcc_bytes < (1ull << 20) || c.hwcc_bytes % 8192 ||
      c.swcc_bytes < cxl_shm::kSwccSlabBytes || c.hwcc_bytes >= (1ull << 37) ||
      c.swcc_bytes > (1ull << 37) - c.hwcc_bytes)
    throw std::invalid_argument("invalid Tigon memory configuration");
  return c;
}

void *TryBlock(cxl_shm::SharedAllocator &allocator, MemoryPool pool, size_t bytes) {
  if (auto *p = allocator.TryAllocate(pool, bytes)) return p;
  for (unsigned round = 0; round < 16; ++round) {
    const unsigned pauses = 1u << std::min(round + 1, 6u);
    for (unsigned i = 0; i < pauses; ++i) _mm_pause();
    if (auto *p = allocator.TryAllocate(pool, bytes)) return p;
  }
  const size_t slab_need = std::max<size_t>(
      bytes, pool == MemoryPool::kHwcc ? cxl_shm::kHwccSlabBytes : cxl_shm::kSwccSlabBytes);
  if (allocator.GetMaxFreeBlock(pool) < slab_need) {
    for (unsigned round = 0; round < 4; ++round) {
      if (auto *p = allocator.TryAllocate(pool, bytes)) return p;
      if (round < 3) {
        for (unsigned i = 0; i < 16; ++i) _mm_pause();
      }
    }
    return nullptr;
  }
  for (unsigned round = 0; round < 7; ++round) {
    if (auto *p = allocator.TryAllocate(pool, bytes)) return p;
    for (unsigned i = 0; i < 32; ++i) _mm_pause();
    if (allocator.GetMaxFreeBlock(pool) < slab_need) return allocator.TryAllocate(pool, bytes);
  }
  return allocator.TryAllocate(pool, bytes);
}

void CheckRowSize(size_t bytes) {
  CX_CHECK(bytes >= 64 && bytes <= (64u << 11) && !(bytes & (bytes - 1)));
}
}

CXLMemory::CXLMemory(const MemoryConfig &c)
    : config(Checked(c)),
      pool(c.path, c.hwcc_bytes, c.swcc_bytes, c.node_id, c.node_count, c.extra_swcc_bytes),
      bootstrap(static_cast<Bootstrap *>(pool.GetRootBlockAddr())),
      SmetaChunkPool(*this, MemoryPool::kHwcc),
      PrivChunkPool(*this, MemoryPool::kOwnerPrivateSwcc),
      SharedChunkPool(*this, MemoryPool::kSwcc) {
  Scope scope(latency_sim::ExecutionClass::kBackground);
  allocator.Initialize(pool);
  const auto layout = allocator.ComputeLayout(c.hwcc_bytes, c.swcc_bytes);
  usable_hwcc_ = layout.hwcc_slabs * layout.hwcc_slab_bytes;
  const size_t ebr_bytes = cxl_shm::SharedEbr::Bytes(c.node_count);
  auto &b = *bootstrap;
  if (pool.is_initializer()) {
    uint64_t expected = 0;
    fresh_init = b.init_state.cas(expected, 1);
    if (!fresh_init && expected != 2) throw std::invalid_argument("incomplete Tigon bootstrap");
  }
  if (fresh_init) {
    b.layout_version.store(kLayoutVersion);
    b.key_bytes.store(c.key_bytes);
    b.fixed_value_size.store(c.fixed_value_size);
    b.mode.store(static_cast<uint64_t>(c.mode));
    b.partition_boundaries_hash.store(c.partition_boundaries_hash);
    b.node_count.store(c.node_count);
    b.workers_per_host.store(c.workers_per_host);
    b.max_value_bytes.store(c.max_value_bytes);
    b.root_hwcc_offset.store(0);
    for (auto &root : b.priv_root_offsets) root.store(0);
    control = static_cast<ControlPage *>(allocator.Allocate(MemoryPool::kHwcc, 4096));
    b.control_page_offset.store(pointer_to_offset(MemoryPool::kHwcc, control, 4096));
    for (size_t i = 0; i < 16; ++i) {
      control->moveout_hint[i].store(0);
      control->node_chunk_free_hwcc_bytes[i].store(0);
      control->node_chunk_free_swcc_bytes[i].store(0);
    }
    control->phase_start_sync.store(0);
    ebr_table = allocator.Allocate(MemoryPool::kHwcc, ebr_bytes);
    b.ebr_offset.store(pointer_to_offset(MemoryPool::kHwcc, ebr_table, ebr_bytes));
    latency_sim::FixedLatencyAtomicStoreRaw(static_cast<uint64_t *>(ebr_table), uint64_t{0},
                                            std::memory_order_relaxed, hw);
    cxl_shm::SharedEbr(ebr_table, c.node_id, c.node_count, true);
    MPSCRingBuffer::Initialize(*this);
    Publish();
  } else {
    while (b.init_state.load() != 2) _mm_pause();
    if (b.layout_version.load() != kLayoutVersion || b.key_bytes.load() != c.key_bytes ||
        b.fixed_value_size.load() != c.fixed_value_size || b.mode.load() != uint64_t(c.mode) ||
        b.partition_boundaries_hash.load() != c.partition_boundaries_hash ||
        b.node_count.load() != c.node_count || b.workers_per_host.load() != c.workers_per_host ||
        b.max_value_bytes.load() != c.max_value_bytes)
      throw std::invalid_argument("incompatible Tigon pool layout");
    control = resolve<ControlPage>(MemoryPool::kHwcc, b.control_page_offset.load(), 4096);
    ebr_table = resolve(MemoryPool::kHwcc, b.ebr_offset.load(), ebr_bytes);
  }
}

CXLMemory::~CXLMemory() {
  if (control) PublishChunkFreeBytes();
}

void CXLMemory::Publish() {
  if (fresh_init) bootstrap->init_state.store(2, std::memory_order_release);
}

void CXLMemory::PhaseStartSync() {
  auto &sync = control->phase_start_sync;
  const auto arrived = sync.fetch_add(1, std::memory_order_acq_rel);
  const auto target = arrived - arrived % config.node_count + config.node_count;
  while (sync.load() < target) _mm_pause();
}

void CXLMemory::PublishChunkFreeBytes() {
  Scope scope(latency_sim::ExecutionClass::kBackground);
  control->node_chunk_free_hwcc_bytes[config.node_id].store(LocalChunkFreeHwcc(), std::memory_order_release);
  control->node_chunk_free_swcc_bytes[config.node_id].store(LocalChunkFreeSwcc(), std::memory_order_release);
}

uint64_t CXLMemory::ClusterChunkFreeHwcc() const {
  uint64_t total = 0;
  for (uint32_t i = 0; i < config.node_count; ++i)
    total += i == config.node_id ? LocalChunkFreeHwcc()
                                 : control->node_chunk_free_hwcc_bytes[i].load(std::memory_order_acquire);
  return total;
}

uint64_t CXLMemory::ClusterChunkFreeSwcc() const {
  uint64_t total = 0;
  for (uint32_t i = 0; i < config.node_count; ++i)
    total += i == config.node_id ? LocalChunkFreeSwcc()
                                 : control->node_chunk_free_swcc_bytes[i].load(std::memory_order_acquire);
  return total;
}

void CXLMemory::DebugSetFailHwccPageAllocAfter([[maybe_unused]] int countdown) {
#ifndef NDEBUG
  fail_after_.store(countdown, std::memory_order_relaxed);
#endif
}

void *CXLMemory::TryAllocatePage(MemoryPool domain) {
  CX_CHECK(domain == MemoryPool::kHwcc || domain == MemoryPool::kOwnerPrivateSwcc);
#ifndef NDEBUG
  if (domain == MemoryPool::kHwcc) {
    auto n = fail_after_.load(std::memory_order_relaxed);
    while (n >= 0) {
      if (fail_after_.compare_exchange_weak(n, n - 1, std::memory_order_relaxed)) {
        if (!n) return nullptr;
        break;
      }
      _mm_pause();
    }
  }
#endif
  return TryBlock(allocator, domain, 4096);
}

FixedChunkPool &CXLMemory::Chunks(MemoryPool domain) {
  if (domain == MemoryPool::kHwcc) return SmetaChunkPool;
  return domain == MemoryPool::kSwcc ? SharedChunkPool : PrivChunkPool;
}

void CXLMemory::ReserveRecoveredSlot(MemoryPool domain, size_t bytes, void *ptr) {
  Chunks(domain).ReserveRecoveredSlot(bytes, ptr);
}

void *CXLMemory::TryAllocate(MemoryPool domain, size_t bytes) {
  return Chunks(domain).TryAllocate(bytes);
}

void CXLMemory::Free(MemoryPool domain, void *ptr, size_t bytes) {
  Chunks(domain).Free(ptr, bytes);
}

FixedChunkPool::FixedChunkPool(CXLMemory &memory, MemoryPool domain)
    : memory_(memory), domain_(domain), chunk_bytes_(domain == MemoryPool::kHwcc ? 4096 : 8192) {}

size_t FixedChunkPool::Index(size_t bytes) const {
  if (domain_ == MemoryPool::kHwcc) {
    CX_CHECK(bytes == 16);
    return 0;
  }
  CheckRowSize(bytes);
  return __builtin_ctzll(bytes) - 6;
}

char *FixedChunkPool::Base(void *ptr) const {
  const auto off = memory_.pointer_to_offset(domain_, ptr);
  return memory_.resolve<char>(domain_, off & ~(chunk_bytes_ - 1), chunk_bytes_);
}

void FixedChunkPool::Link(Chunk &chunk, size_t index) {
  chunk.prev = nullptr;
  chunk.next = partial_[index];
  if (chunk.next) chunk.next->prev = &chunk;
  partial_[index] = &chunk;
}

void FixedChunkPool::Unlink(Chunk &chunk, size_t index) {
  if (chunk.prev) chunk.prev->next = chunk.next;
  else partial_[index] = chunk.next;
  if (chunk.next) chunk.next->prev = chunk.prev;
}

FixedChunkPool::Chunk &FixedChunkPool::Register(char *base, size_t bytes, size_t index) {
  const size_t slots = chunk_bytes_ / bytes;
  auto [it, inserted] = chunks_.try_emplace(base);
  CX_CHECK(inserted);
  auto &chunk = it->second;
  chunk = {base, bytes, slots, {}, nullptr, nullptr};
  for (size_t i = 0; i < slots; i += 64)
    chunk.free_bits[i / 64] = slots - i >= 64 ? UINT64_MAX : (uint64_t{1} << (slots - i)) - 1;
  Link(chunk, index);
  free_bytes_.fetch_add(chunk_bytes_, std::memory_order_relaxed);
  return chunk;
}

void FixedChunkPool::Take(Chunk &chunk, size_t index, size_t slot) {
  auto &word = chunk.free_bits[slot / 64];
  const auto mask = uint64_t{1} << (slot % 64);
  CX_CHECK(word & mask);
  word &= ~mask;
  if (!--chunk.available) Unlink(chunk, index);
  const auto prev = free_bytes_.fetch_sub(chunk.slot_bytes, std::memory_order_relaxed);
  CX_CHECK(prev >= chunk.slot_bytes);
}

void FixedChunkPool::ReserveRecoveredSlot(size_t bytes, void *ptr) {
  const auto index = Index(bytes);
  const auto off = memory_.pointer_to_offset(domain_, ptr, bytes);
  if (index >= partial_.size()) {
    CX_CHECK(!((off - memory_.config.hwcc_bytes) % bytes));
    return;
  }
  CX_CHECK(!(off % bytes));
  auto *base = Base(ptr);
  std::lock_guard lock(mutex_);
  auto it = chunks_.find(base);
  auto &chunk = it == chunks_.end() ? Register(base, bytes, index) : it->second;
  CX_CHECK(chunk.slot_bytes == bytes);
  Take(chunk, index, (off % chunk_bytes_) / bytes);
}

void *FixedChunkPool::TryAllocate(size_t bytes) {
  const auto index = Index(bytes);
  if (index >= partial_.size()) return TryBlock(memory_.allocator, domain_, bytes);
  std::lock_guard lock(mutex_);
  if (!partial_[index]) {
    auto *p = static_cast<char *>(TryBlock(memory_.allocator, domain_, chunk_bytes_));
    if (!p) return nullptr;
    CX_CHECK(Base(p) == p);
    try {
      Register(p, bytes, index);
    } catch (...) {
      memory_.allocator.Free(domain_, p, chunk_bytes_);
      throw;
    }
  }
  auto &chunk = *partial_[index];
  size_t w = 0;
  while (!chunk.free_bits[w]) ++w;
  const auto slot = 64 * w + __builtin_ctzll(chunk.free_bits[w]);
  Take(chunk, index, slot);
  return chunk.base + bytes * slot;
}

void FixedChunkPool::Free(void *ptr, size_t bytes) {
  const auto index = Index(bytes);
  const auto off = memory_.pointer_to_offset(domain_, ptr, bytes);
  if (index >= partial_.size()) {
    memory_.allocator.Free(domain_, ptr, bytes);
    return;
  }
  CX_CHECK(!(off % bytes));
  auto *base = Base(ptr);
  std::lock_guard lock(mutex_);
  auto it = chunks_.find(base);
  CX_CHECK(it != chunks_.end() && it->second.slot_bytes == bytes);
  auto &chunk = it->second;
  const auto slot = (off % chunk_bytes_) / bytes;
  const auto mask = uint64_t{1} << (slot % 64);
  auto &word = chunk.free_bits[slot / 64];
  CX_CHECK(!(word & mask));
  word |= mask;
  if (!chunk.available++) Link(chunk, index);
  free_bytes_.fetch_add(bytes, std::memory_order_relaxed);
  if (chunk.available == chunk_bytes_ / bytes) {
    Unlink(chunk, index);
    chunks_.erase(it);
    const auto prev = free_bytes_.fetch_sub(chunk_bytes_, std::memory_order_relaxed);
    CX_CHECK(prev >= chunk_bytes_);
    memory_.allocator.Free(domain_, base, chunk_bytes_);
  }
}
}
