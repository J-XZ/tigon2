#include "protocol/TwoPLPasha/TwoPLPashaHelper.h"

namespace star {
bool PolicyClock::second_chance(TwoPLPashaMetadataShared *shared) {
  uint8_t expected = 1;
  return latency_sim::FixedLatencyAtomicCompareExchangeRaw(
      &shared->second_chance, expected, uint8_t{0}, std::memory_order_relaxed,
      std::memory_order_relaxed, hw);
}

void PolicyClock::TrackRecovered(TwoPLPashaMetadataLocal *local, TwoPLPashaMetadataShared *shared,
                                 std::string_view key) {
  auto *node = new ClockTrackerNode{local, shared, FixedBytesKey<32>::from(key)};
  tracker.track(node);
  local->set_node(node);
}
}
