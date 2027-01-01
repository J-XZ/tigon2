#pragma once

#include <string_view>

#include "protocol/Pasha/SCCManager.h"

namespace star {
struct alignas(64) TwoPLPashaSharedDataSCC {
  char data[64];
};

class TwoPLPashaSCCWriteThrough : public SCCManager {
 public:
  static constexpr uint64_t kBitmap = 0xffffull << 47;
  explicit TwoPLPashaSCCWriteThrough(uint32_t self) : self_bit(1ull << (47 + self)) {}

  uint64_t prepare_read(uint64_t word, const void *ptr, size_t bytes) {
    if (!(word & self_bit)) clflush(ptr, bytes);
    return word | self_bit;
  }

  static void do_read(const void *ptr, size_t bytes, std::string *out) {
    if (out) {
      latency_sim::FixedLatencySharedReadView view(sw, ptr, bytes);
      out->assign(view.sv());
    }
  }

  static void do_write(void *dst, std::string_view value) {
    if (!value.empty()) latency_sim::FixedLatencyCopyLocalToShared(sw, dst, value.data(), value.size());
    pad(dst, value.size());
  }

  static void copy_from_private(void *dst, const void *src, size_t bytes) {
    if (bytes) latency_sim::FixedLatencyMemcpySharedToShared(sw, dst, priv, src, bytes);
    pad(dst, bytes);
  }

  uint64_t finish_write(uint64_t word, void *ptr, size_t bytes) {
    clwb(ptr, bytes);
    return (word & ~kBitmap) | self_bit;
  }

  const uint64_t self_bit;

 private:
  static void pad(void *dst, size_t bytes) {
    if (bytes % 64)
      latency_sim::FixedLatencyMemsetShared(sw, static_cast<char *>(dst) + bytes, 0,
                                           AlignUp64(bytes) - bytes);
  }
};
}
