#pragma once

#include <cstdint>
#include <string>

namespace star {
enum class TigonMode : uint64_t { kOriginal = 0, kPrism = 1 };

struct MemoryConfig {
  std::string path;
  uint64_t hwcc_bytes = 0, swcc_bytes = 0, extra_swcc_bytes = 0;
  uint32_t node_id = 0, node_count = 1, workers_per_host = 1;
  uint64_t key_bytes = 8, fixed_value_size = 0;
  TigonMode mode = TigonMode::kOriginal;
  uint64_t partition_boundaries_hash = 0;
  uint64_t max_value_bytes = UINT16_MAX;
};

struct Context : MemoryConfig {
  bool enable_migration_optimization = true;
  bool pre_migrate_all() const { return mode == TigonMode::kPrism; }
  bool private_first() const { return mode == TigonMode::kOriginal; }
};
}
