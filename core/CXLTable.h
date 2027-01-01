#pragma once

#include <cstring>
#include <stdexcept>
#include <string_view>

#include "common/btree_olc_cxl/BTreeOLC_CXL.h"

namespace star {
template <size_t MaxKeyBytes>
struct FixedBytesKey {
  static_assert(MaxKeyBytes == 8 || MaxKeyBytes == 16 || MaxKeyBytes == 32);
  static constexpr size_t width = MaxKeyBytes;
  uint16_t len;
  char data[MaxKeyBytes];

  FixedBytesKey() = default;
  FixedBytesKey(const FixedBytesKey &) = default;
  FixedBytesKey &operator=(const FixedBytesKey &) = default;

  static FixedBytesKey from(std::string_view key) {
    if (key.size() > MaxKeyBytes) throw std::invalid_argument("oversized Tigon key");
    FixedBytesKey result{};
    result.len = key.size();
    if (result.len) std::memcpy(result.data, key.data(), result.len);
    return result;
  }
  std::string_view view() const {
    CX_CHECK(len <= MaxKeyBytes);
    return {data, len};
  }
  template <MemoryDomain Domain>
  LATENCY_SIM_FORCE_INLINE uint16_t shared_length() const {
    return latency_sim::FixedLatencyAtomicLoadRaw(&len, std::memory_order_relaxed, Domain);
  }
  template <MemoryDomain Domain>
  LATENCY_SIM_FORCE_INLINE int compare(std::string_view key, bool &restart) const {
    auto n = shared_length<Domain>();
    if (n > MaxKeyBytes) {
      restart = true;
      return 0;
    }
    latency_sim::FixedLatencySharedReadView bytes(Domain, data, n);
    return bytes.sv().compare(key);
  }
  template <MemoryDomain Domain>
  LATENCY_SIM_FORCE_INLINE bool stage(FixedBytesKey &out, bool &restart) const {
    auto n = shared_length<Domain>();
    if (n > MaxKeyBytes) {
      restart = true;
      return false;
    }
    out.len = n;
    if (n) {
      latency_sim::FixedLatencySharedReadView bytes(Domain, data, n);
      std::memcpy(out.data, bytes.data(), n);
    }
    return true;
  }
  template <MemoryDomain Domain>
  LATENCY_SIM_FORCE_INLINE bool stage(FixedBytesKey &out) const {
    bool restart = false;
    return stage<Domain>(out, restart);
  }
};

template <MemoryPool Pool>
struct BTreeOLCSlot {
  static constexpr auto domain = Pool == MemoryPool::kHwcc ? hw : priv;
  using Row = cxl_shm::CxlOffsetPtr<void, domain>;
  Row row;
  BTreeOLCSlot() = default;
  BTreeOLCSlot(const BTreeOLCSlot &) = default;
  BTreeOLCSlot &operator=(const BTreeOLCSlot &) = default;
  static BTreeOLCSlot stage(uint64_t off) { return {Row::FromOffsetForLocalStaging(off)}; }
  uint64_t offset() const { return row.RawOffsetForLocalStaging(); }
};

template <MemoryDomain Domain>
using BTreeOLCValue = BTreeOLCSlot<btreeolc_cxl::TreePool<Domain>()>;

static_assert(std::is_trivial_v<FixedBytesKey<8>>);
static_assert(std::is_trivial_v<FixedBytesKey<16>>);
static_assert(std::is_trivial_v<FixedBytesKey<32>>);
static_assert(std::is_trivial_v<BTreeOLCValue<hw>> && sizeof(BTreeOLCValue<hw>) == 8);
static_assert(std::is_trivial_v<BTreeOLCValue<priv>> && sizeof(BTreeOLCValue<priv>) == 8);

using btreeolc_cxl::InsertResult;
template <size_t MaxKeyBytes>
using CXLTableBTreeOLC = btreeolc_cxl::BPlusTree<FixedBytesKey<MaxKeyBytes>, BTreeOLCValue<hw>>;
}
