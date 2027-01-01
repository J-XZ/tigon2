#pragma once

#include <algorithm>
#include <stdexcept>

#include "common/CXLMemory.h"
#include "cxl_shm/memory_utils.h"

namespace star {
inline constexpr size_t AlignUp64(size_t bytes) { return (bytes + 63) & ~size_t{63}; }

struct alignas(64) RingSlotMeta {
  uint8_t is_ready;
  uint32_t msg_bytes, src_node, src_worker;
};
struct alignas(64) RespSlotMeta {
  uint8_t is_ready;
  uint32_t msg_bytes;
};
static_assert(sizeof(RingSlotMeta) == 64 && sizeof(RespSlotMeta) == 64);

class MPSCRingBuffer {
 public:
  static constexpr size_t kRingSlots = 64;
  static constexpr size_t kMaxReqSlotBytes = UINT16_MAX + 256;
  static constexpr size_t kMaxRespSlotBytes = UINT16_MAX + 256;
  struct Request {
    uint32_t msg_bytes, src_node, src_worker;
  };

 private:
  struct Queue {
    HwWord head, tail, count;
    RingSlotMeta slots[kRingSlots];
  };

  template <class Meta>
  static LATENCY_SIM_FORCE_INLINE uint8_t Ready(const Meta &slot) {
    return latency_sim::FixedLatencyAtomicLoadRaw(&slot.is_ready, std::memory_order_acquire, hw);
  }
  template <class Meta>
  static LATENCY_SIM_FORCE_INLINE void Publish(Meta &slot, uint8_t ready) {
    latency_sim::FixedLatencyAtomicStoreRaw(&slot.is_ready, ready, std::memory_order_release, hw);
  }
  static void Write(char *data, const void *buf, size_t bytes) {
    latency_sim::FixedLatencyCopyLocalToShared(sw, data, buf, bytes);
    latency_sim::FixedLatencyCacheWriteback(sw, data, AlignUp64(bytes));
    memory_utils::flush_writeback_fence();
  }
  void Read(void *buf, size_t capacity, const char *data, size_t bytes) const {
    if (!buf || !bytes || bytes > capacity || bytes > limit_)
      throw std::invalid_argument("invalid receive length");
    latency_sim::FixedLatencyCacheInvalidate(sw, data, AlignUp64(bytes));
    memory_utils::flush_invalidate_fence();
    latency_sim::FixedLatencyCopySharedToLocal(sw, buf, data, bytes);
  }
  void Validate(const void *buf, size_t bytes) const {
    if (!buf || !bytes || bytes > limit_) throw std::invalid_argument("invalid message length");
  }
  size_t Index(uint32_t node, uint32_t worker) const {
    if (node >= nodes_ || worker >= workers_) throw std::invalid_argument("invalid RPC endpoint");
    return node * workers_ + worker;
  }

 public:
  explicit MPSCRingBuffer(CXLMemory &m)
      : self_(m.config.node_id), nodes_(m.config.node_count), workers_(m.config.workers_per_host),
        limit_(std::max<size_t>(4096, m.config.max_value_bytes + 256)), stride_(AlignUp64(limit_)) {
    Scope scope(latency_sim::ExecutionClass::kBackground);
    const size_t responses = nodes_ * workers_;
    auto *b = m.bootstrap;
    queues_ = m.resolve<Queue>(MemoryPool::kHwcc, b->ring_meta_offset.load(), sizeof(Queue) * nodes_);
    local_head_ = queues_[self_].head.load(std::memory_order_relaxed);
    responses_ = m.resolve<RespSlotMeta>(MemoryPool::kHwcc, b->resp_meta_offset.load(),
                                         sizeof(RespSlotMeta) * responses);
    data_ = m.resolve<char>(MemoryPool::kSwcc, b->ring_data_offset.load(), stride_ * kRingSlots * nodes_);
    resp_data_ = m.resolve<char>(MemoryPool::kSwcc, b->resp_data_offset.load(), stride_ * responses);
    CX_CHECK(!(reinterpret_cast<uintptr_t>(data_) % 64) && !(reinterpret_cast<uintptr_t>(resp_data_) % 64));
  }

 private:
  friend class CXLMemory;
  static void Initialize(CXLMemory &m) {
    const auto &c = m.config;
    const size_t requests = kRingSlots * c.node_count;
    const size_t responses = c.node_count * c.workers_per_host;
    const size_t stride = AlignUp64(std::max<size_t>(4096, c.max_value_bytes + 256));
    const size_t qbytes = sizeof(Queue) * c.node_count;
    const size_t meta_bytes = qbytes + sizeof(RespSlotMeta) * responses;
    const size_t payload_bytes = stride * (requests + responses);
    auto *meta = m.allocator.Allocate(MemoryPool::kHwcc, meta_bytes);
    auto *data = m.allocator.Allocate(MemoryPool::kSwcc, payload_bytes);
    latency_sim::FixedLatencyMemsetShared(hw, meta, 0, meta_bytes);
    const auto mo = m.pointer_to_offset(MemoryPool::kHwcc, meta, meta_bytes);
    const auto so = m.pointer_to_offset(MemoryPool::kSwcc, data, payload_bytes);
    m.bootstrap->ring_meta_offset.store(mo);
    m.bootstrap->resp_meta_offset.store(mo + qbytes);
    m.bootstrap->ring_data_offset.store(so);
    m.bootstrap->resp_data_offset.store(so + requests * stride);
  }

 public:
  bool enqueue(uint32_t target, uint32_t worker, const void *buf, size_t bytes) {
    Validate(buf, bytes);
    Index(target, worker);
    auto &q = queues_[target];
    auto count = q.count.load();
    while (count < kRingSlots && !q.count.cas(count, count + 1)) _mm_pause();
    if (count >= kRingSlots) return false;
    const auto pos = q.tail.fetch_add(1, std::memory_order_relaxed) % kRingSlots;
    auto &slot = q.slots[pos];
    while (Ready(slot)) _mm_pause();
    Write(data_ + (target * kRingSlots + pos) * stride_, buf, bytes);
    latency_sim::FixedLatencyMemoryStore(hw, &slot.msg_bytes, uint32_t(bytes));
    latency_sim::FixedLatencyMemoryStore(hw, &slot.src_node, self_);
    latency_sim::FixedLatencyMemoryStore(hw, &slot.src_worker, worker);
    Publish(slot, 1);
    return true;
  }

  void send(uint32_t target, uint32_t worker, const void *buf, size_t bytes) {
    while (!enqueue(target, worker, buf, bytes)) _mm_pause();
  }

  bool dequeue(void *buf, size_t capacity, Request &request) {
    auto &q = queues_[self_];
    const size_t pos = local_head_ % kRingSlots;
    auto &slot = q.slots[pos];
    if (!Ready(slot)) {
      _mm_pause();
      return false;
    }
    request = {latency_sim::FixedLatencyMemoryLoad(hw, &slot.msg_bytes),
               latency_sim::FixedLatencyMemoryLoad(hw, &slot.src_node),
               latency_sim::FixedLatencyMemoryLoad(hw, &slot.src_worker)};
    Index(request.src_node, request.src_worker);
    Read(buf, capacity, data_ + (self_ * kRingSlots + pos) * stride_, request.msg_bytes);
    Publish(slot, 0);
    q.head.store(++local_head_, std::memory_order_relaxed);
    q.count.fetch_add(UINT64_MAX, std::memory_order_release);
    return true;
  }

  void SendResponse(uint32_t target, uint32_t worker, const void *buf, size_t bytes) {
    Validate(buf, bytes);
    const auto i = Index(target, worker);
    auto &slot = responses_[i];
    while (Ready(slot)) _mm_pause();
    Write(resp_data_ + i * stride_, buf, bytes);
    latency_sim::FixedLatencyMemoryStore(hw, &slot.msg_bytes, uint32_t(bytes));
    Publish(slot, 1);
  }

  size_t WaitResponse(uint32_t worker, void *buf, size_t capacity) {
    const auto i = Index(self_, worker);
    auto &slot = responses_[i];
    while (!Ready(slot)) _mm_pause();
    const auto bytes = latency_sim::FixedLatencyMemoryLoad(hw, &slot.msg_bytes);
    Read(buf, capacity, resp_data_ + i * stride_, bytes);
    Publish(slot, 0);
    return bytes;
  }

  size_t MaxMessageBytes() const { return limit_; }
  static constexpr size_t RespSlotMetaStride() { return sizeof(RespSlotMeta); }
  size_t RespSlotPayloadStride() const { return stride_; }
  const RespSlotMeta *RespSlotMetaBase() const { return responses_; }
  const void *RespSlotPayloadBase() const { return resp_data_; }

 private:
  const uint32_t self_, nodes_, workers_;
  const size_t limit_, stride_;
  Queue *queues_;
  RespSlotMeta *responses_;
  char *data_, *resp_data_;
  uint64_t local_head_ = 0;
};
}
