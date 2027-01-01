#pragma once

#include <memory>

#include "core/Context.h"
#include "cxl_kv_bench/shared_kv_engine.h"

namespace star {
using TigonFields = std::vector<std::pair<std::string, std::string>>;
using PartitionBoundaries = std::vector<std::string>;

struct PartitionIdentity {
  uint64_t hash;
  std::string sha256;
};

PartitionIdentity IdentifyPartitions(const PartitionBoundaries &boundaries);
void ValidatePartitions(const PartitionBoundaries &boundaries, size_t nodes, size_t key_bytes);

class TigonKvEngine : public cxl_kv_bench::SharedKvEngine {
 public:
  bool SupportsScan() const final { return true; }
  bool SupportsDelete() const final { return true; }
  uint32_t MaxWorkersPerHost() const final { return 63; }
  uint32_t MaxTotalWorkers() const final { return 512; }
  static constexpr uint32_t MaxHosts() { return 16; }

  virtual void OnPhaseBarrierStart() = 0;
  virtual void PhaseStartSync() = 0;
  virtual void OnPhaseBarrierEnd() = 0;
  virtual void PrintRpcLayout() const = 0;
#ifndef NDEBUG
  virtual bool DebugMoveIn(std::string_view key) = 0;
  virtual size_t DebugMoveOut(size_t limit) = 0;
#endif
};

inline constexpr cxl_kv_bench::EngineCapabilities StaticCapabilities() {
  return {true, true, 63, 512};
}

std::unique_ptr<TigonKvEngine> OpenTigonEngine(MemoryConfig config,
    PartitionBoundaries boundaries = {}, const std::vector<int> &background_cores = {},
    bool enable_migration_optimization = true);
}
