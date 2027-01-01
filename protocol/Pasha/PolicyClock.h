#pragma once

#include "core/CXLTable.h"

namespace star {
struct TwoPLPashaMetadataLocal;
struct TwoPLPashaMetadataShared;

struct ClockTrackerNode {
  TwoPLPashaMetadataLocal *lmeta;
  TwoPLPashaMetadataShared *smeta;
  FixedBytesKey<32> key;
  ClockTrackerNode *next = nullptr, *prev = nullptr;
};

class PolicyClock {
 public:
  class ClockTracker {
   public:
    ~ClockTracker() {
      while (cursor_) untrack(cursor_);
    }

    void lock() {
      while (locked_.test_and_set(std::memory_order_acquire)) _mm_pause();
    }
    void unlock() { locked_.clear(std::memory_order_release); }

    void track(ClockTrackerNode *node) {
      if (cursor_) {
        node->next = cursor_;
        node->prev = cursor_->prev;
        node->prev->next = node;
        cursor_->prev = node;
      } else {
        cursor_ = node->next = node->prev = node;
      }
      count_.fetch_add(1, std::memory_order_relaxed);
    }

    void untrack(ClockTrackerNode *node) {
      if (cursor_ == node) cursor_ = node->next == node ? nullptr : node->next;
      node->prev->next = node->next;
      node->next->prev = node->prev;
      count_.fetch_sub(1, std::memory_order_relaxed);
      delete node;
    }

    ClockTrackerNode *move_forward_and_get_cursor() {
      auto *node = cursor_;
      if (node) cursor_ = node->next;
      return node;
    }

    uint64_t size() const { return count_.load(std::memory_order_relaxed); }

   private:
    std::atomic_flag locked_ = ATOMIC_FLAG_INIT;
    ClockTrackerNode *cursor_ = nullptr;
    std::atomic<uint64_t> count_{0};
  };

  explicit PolicyClock(CXLMemory &memory, size_t leaf_capacity)
      : memory_(memory), bytes_per_row_(16 + (4096 * 100 + leaf_capacity * 69 - 1) /
                                               (leaf_capacity * 69)) {}

  void TrackRecovered(TwoPLPashaMetadataLocal *local, TwoPLPashaMetadataShared *shared,
                      std::string_view key);

  bool pressure() const {
    if (tracker.size() * bytes_per_row_ > memory_.HwccSoftBudgetPerNode()) return true;
    const uint64_t period = memory_.HwccGlobalLowWatermark() <= (32ull << 20) ? 64 : 256;
    if (pressure_ticks_.fetch_add(1, std::memory_order_relaxed) % period == 0) {
      global_pressure_.store(
          memory_.AllocatorFreeHwcc() < memory_.HwccGlobalLowWatermark(),
          std::memory_order_relaxed);
    }
    return global_pressure_.load(std::memory_order_relaxed);
  }

  template <class Evict>
  size_t move_row_out(size_t limit, Evict &&evict) {
    std::lock_guard lock(tracker);
    size_t evicted = 0;
    const auto steps = 2 * tracker.size() + 1;
    for (size_t i = 0; i < steps && evicted < limit; ++i) {
      auto *node = tracker.move_forward_and_get_cursor();
      if (!node) break;
      if (second_chance(node->smeta)) continue;
      if (evict(*node)) {
        tracker.untrack(node);
        ++evicted;
      }
    }
    return evicted;
  }

  ClockTracker tracker;

 private:
  static bool second_chance(TwoPLPashaMetadataShared *shared);
  CXLMemory &memory_;
  const size_t bytes_per_row_;
  mutable std::atomic<uint64_t> pressure_ticks_{0};
  mutable std::atomic<bool> global_pressure_{false};
};
}
