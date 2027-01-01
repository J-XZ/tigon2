#include "common/CXL_EBR.h"

#include <algorithm>
#include <stdexcept>

namespace star {
thread_local CXL_EBR *CXL_EBR::owner_ = nullptr;
thread_local uint32_t CXL_EBR::slot_ = UINT32_MAX;
thread_local bool CXL_EBR::entered_ = false;

CXL_EBR::CXL_EBR(CXLMemory &memory)
    : memory_(memory), ebr_(memory.ebr_table, memory.config.node_id, memory.config.node_count, false) {}

CXL_EBR::~CXL_EBR() {
  Scope scope(latency_sim::ExecutionClass::kBackground);
  if (owner_ == this) Unregister();
  for (auto &local : locals_) {
    CX_CHECK(!local.registered.load(std::memory_order_acquire));
  }
  while (!orphan_retired_.empty()) {
    TryReclaimOrphans();
    _mm_pause();
  }
}

void CXL_EBR::Register(uint32_t slot) {
  if (owner_ || (slot != kDispatcherSlot && slot >= memory_.config.workers_per_host) ||
      locals_[slot].registered.exchange(true, std::memory_order_acq_rel))
    throw std::invalid_argument("invalid or active Tigon EBR slot");
  owner_ = this;
  slot_ = slot;
}

uint32_t CXL_EBR::slot() const {
  CX_CHECK(owner_ == this);
  return slot_;
}

void CXL_EBR::Enter(uint32_t id) {
  if (!owner_) Register(id);
  if (owner_ != this || slot_ != id || entered_) throw std::logic_error("invalid EBR entry");
  auto &local = locals_[id];
  if (++local.ticks % kBatchSize == 0) {
    if (!local.sealed_batches_.empty()) SealAndTryReclaim();
    else TryReclaimOrphans();
  }
  ebr_.Enter(id);
  entered_ = true;
}

void CXL_EBR::Exit() {
  CX_CHECK(active());
  ebr_.Exit(slot_);
  entered_ = false;
}

void CXL_EBR::Retire(Kind kind, void *ptr, size_t bytes, bool deleted) {
  CX_CHECK(ptr);
  switch (kind) {
    case Kind::kHwccPage:
    case Kind::kPrivPage: bytes = 4096; break;
    case Kind::kSmeta: bytes = 16; break;
    case Kind::kPrivRow:
    case Kind::kSharedRow: CX_CHECK(bytes); break;
  }
  auto &pending = locals_[slot()].pending_retired_;
  if (pending.empty()) pending.reserve(kBatchSize);
  pending.push_back({kind, ptr, bytes, deleted});
  if (pending.size() >= kBatchSize) SealAndTryReclaim();
}

void CXL_EBR::Seal(Local &local) {
  if (local.pending_retired_.empty()) return;
  const uint64_t new_ep = ebr_.Advance();
  local.sealed_batches_.push_back({new_ep - 1, {}});
  local.sealed_batches_.back().objects.swap(local.pending_retired_);
}

void CXL_EBR::Reclaim(const Batch &batch) {
  uint64_t normal = 0, deleted = 0;
  for (const auto &obj : batch.objects) {
    switch (obj.kind) {
      case Kind::kHwccPage:
        memory_.allocator.Free(MemoryPool::kHwcc, obj.ptr, 4096);
        break;
      case Kind::kPrivPage:
        memory_.allocator.Free(MemoryPool::kOwnerPrivateSwcc, obj.ptr, 4096);
        break;
      case Kind::kSmeta:
        memory_.SmetaChunkPool.Free(obj.ptr, 16);
        break;
      case Kind::kPrivRow:
        memory_.PrivChunkPool.Free(obj.ptr, obj.slot_bytes);
        break;
      case Kind::kSharedRow:
        memory_.SharedChunkPool.Free(obj.ptr, obj.slot_bytes);
        break;
    }
    (obj.deleted ? deleted : normal) += obj.slot_bytes;
  }
  if (normal) reclaimed_.fetch_add(normal, std::memory_order_relaxed);
  if (deleted) delete_reclaimed_.fetch_add(deleted, std::memory_order_relaxed);
}

void CXL_EBR::SealAndTryReclaim() {
  auto &local = locals_[slot()];
  Seal(local);
  auto &queue = local.sealed_batches_;
  while (!queue.empty() && ebr_.CanReclaim(queue.front().retire_epoch)) {
    Reclaim(queue.front());
    queue.pop_front();
  }
  TryReclaimOrphans();
}

void CXL_EBR::TryReclaimOrphans() {
  while (has_orphans_.load(std::memory_order_acquire)) {
    Batch batch;
    {
      std::lock_guard lock(orphan_mutex_);
      if (orphan_retired_.empty() || !ebr_.CanReclaim(orphan_retired_.front().retire_epoch)) return;
      batch = std::move(orphan_retired_.front());
      orphan_retired_.pop_front();
      has_orphans_.store(!orphan_retired_.empty(), std::memory_order_release);
    }
    Reclaim(batch);
  }
}

void CXL_EBR::Unregister() {
  Scope scope(latency_sim::ExecutionClass::kBackground);
  CX_CHECK(!active());
  auto &local = locals_[slot()];
  SealAndTryReclaim();
  if (!local.sealed_batches_.empty()) {
    std::lock_guard lock(orphan_mutex_);
    for (auto &batch : local.sealed_batches_) {
      auto pos = std::upper_bound(orphan_retired_.begin(), orphan_retired_.end(), batch.retire_epoch,
          [](uint64_t epoch, const Batch &other) { return epoch < other.retire_epoch; });
      orphan_retired_.insert(pos, std::move(batch));
    }
    local.sealed_batches_.clear();
    has_orphans_.store(true, std::memory_order_release);
  }
  owner_ = nullptr;
  slot_ = UINT32_MAX;
  local.registered.store(false, std::memory_order_release);
}
}
