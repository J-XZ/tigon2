#pragma once

#include <future>
#include <thread>

#include "cxl_kv_bench/thread_affinity.h"
#include "protocol/TwoPLPasha/TwoPLPashaMessage.h"

namespace star {
template <size_t N>
class IncomingDispatcher {
 public:
  IncomingDispatcher(TwoPLPashaHelper<N> &helper, MPSCRingBuffer &ring, std::string_view upper)
      : helper_(helper), ring_(ring), handler_(helper, upper) {}

  void start(const std::vector<int> &cores) {
    std::promise<void> ready;
    auto started = ready.get_future();
    const bool second = cores.size() >= 2;
    int cpu = cores.empty() ? -1 : cores[second ? 1 : 0];
    thread_ = std::thread([this, cpu, second, ready = std::move(ready)]() mutable {
      try {
        cxl_kv_bench::ConfigureCurrentThread(second ? "tigon_disp1" : "tigon_disp0", cpu);
        helper_.ebr.Register(CXL_EBR::kDispatcherSlot);
      } catch (...) {
        ready.set_exception(std::current_exception());
        return;
      }
      ready.set_value();
      run();
      helper_.ebr.Unregister();
    });
    try {
      started.get();
    } catch (...) {
      thread_.join();
      throw;
    }
  }

  void stop() {
    stop_flag_.store(true, std::memory_order_release);
    thread_.join();
  }

 private:
  void run() {
    RequestPacket request;
    ResponsePacket response;
    uint32_t ticks = 0;
    while (!stop_flag_.load(std::memory_order_acquire)) {
      Scope scope(latency_sim::ExecutionClass::kBackground);
      MPSCRingBuffer::Request req;
      if (ring_.dequeue(&request, sizeof(request), req)) {
        auto bytes = handler_.handle(request, req.msg_bytes, response, ring_.MaxMessageBytes());
        ring_.SendResponse(req.src_node, req.src_worker, &response, bytes);
      }
      if (helper_.memory.TakeMoveoutHint()) {
        helper_.move_row_out(128);
        helper_.ebr.SealAndTryReclaim();
        helper_.memory.allocator.DrainAllCaches();
      }
      if (!(++ticks % 1024)) helper_.ebr.TryReclaimOrphans();
    }
  }

  TwoPLPashaHelper<N> &helper_;
  MPSCRingBuffer &ring_;
  TwoPLPashaMessageHandler<N> handler_;
  std::atomic<bool> stop_flag_{false};
  std::thread thread_;
};
}
