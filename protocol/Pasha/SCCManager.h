#pragma once

#include "common/MPSCRingBuffer.h"

namespace star {
class SCCManager {
 public:
  std::atomic<uint64_t> scc_clwb_count{0}, scc_clflush_count{0};

 protected:
  void clwb(const void *ptr, size_t bytes) {
    if (!bytes) return;
    latency_sim::FixedLatencyCacheWriteback(sw, ptr, AlignUp64(bytes));
    memory_utils::flush_writeback_fence();
    scc_clwb_count.fetch_add(1, std::memory_order_relaxed);
  }

  void clflush(const void *ptr, size_t bytes) {
    if (!bytes) return;
    latency_sim::FixedLatencyCacheInvalidate(sw, ptr, AlignUp64(bytes));
    memory_utils::flush_invalidate_fence();
    scc_clflush_count.fetch_add(1, std::memory_order_relaxed);
  }
};
}
