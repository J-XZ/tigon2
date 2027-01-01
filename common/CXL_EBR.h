#pragma once

#include <cxl_shm/shared_ebr.h>

#include <deque>
#include <vector>

#include "common/CXLMemory.h"

namespace star {
class CXL_EBR {
 public:
  static constexpr uint32_t kDispatcherSlot = 63;
  static constexpr size_t kBatchSize = 64;
  static_assert(kDispatcherSlot + 1 == cxl_shm::SharedEbr::kThreadsPerNode);
  enum class Kind { kHwccPage, kPrivPage, kSmeta, kPrivRow, kSharedRow };

  explicit CXL_EBR(CXLMemory &memory);
  ~CXL_EBR();
  void Register(uint32_t slot);
  void Unregister();
  void Enter(uint32_t slot);
  void Exit();
  uint32_t slot() const;
  bool active() const { return owner_ == this && entered_; }
  void Retire(Kind kind, void *ptr, size_t slot_bytes = 0, bool deleted = false);
  void SealAndTryReclaim();
  void TryReclaimOrphans();
  uint64_t ReclaimedBytes() const { return reclaimed_.load(std::memory_order_relaxed); }
  uint64_t DeleteReclaimedBytes() const { return delete_reclaimed_.load(std::memory_order_relaxed); }

 private:
  struct Retired {
    Kind kind;
    void *ptr;
    size_t slot_bytes;
    bool deleted;
  };
  struct Batch {
    uint64_t retire_epoch;
    std::vector<Retired> objects;
  };
  struct alignas(64) Local {
    std::atomic<bool> registered{false};
    std::vector<Retired> pending_retired_;
    std::deque<Batch> sealed_batches_;
    uint32_t ticks = 0;
  };

  void Seal(Local &local);
  void Reclaim(const Batch &batch);
  static thread_local CXL_EBR *owner_;
  static thread_local uint32_t slot_;
  static thread_local bool entered_;
  CXLMemory &memory_;
  cxl_shm::SharedEbr ebr_;
  Local locals_[kDispatcherSlot + 1];
  std::mutex orphan_mutex_;
  std::deque<Batch> orphan_retired_;
  std::atomic<bool> has_orphans_{false};
  std::atomic<uint64_t> reclaimed_{0}, delete_reclaimed_{0};
};

class EbrGuard {
 public:
  explicit EbrGuard(CXL_EBR &ebr) : EbrGuard(ebr, ebr.slot()) {}
  EbrGuard(CXL_EBR &ebr, uint32_t slot) : ebr_(ebr) { ebr_.Enter(slot); }
  ~EbrGuard() { ebr_.Exit(); }
  EbrGuard(const EbrGuard &) = delete;
  EbrGuard &operator=(const EbrGuard &) = delete;
 private:
  CXL_EBR &ebr_;
};
}
