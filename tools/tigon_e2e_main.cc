#include "tools/tigon_runner.h"
#include "runner_common.h"

namespace {
using namespace cxl_kv_bench;

uint64_t SplitMix64(uint64_t v) {
  v += 0x9e3779b97f4a7c15ULL;
  v = (v ^ (v >> 30U)) * 0xbf58476d1ce4e5b9ULL;
  v = (v ^ (v >> 27U)) * 0x94d049bb133111ebULL;
  return v ^ (v >> 31U);
}

void OwnerLocalRead(SharedKvEngine &engine, const MicrobenchOptions &o) {
  const auto id = o.barrier.node_id, workers = o.workers_per_host;
  auto range = star::Range{0, o.total_keys}.Part(o.barrier.node_ips.size(), id);
  ForegroundWorkerPool pool(engine, workers, id * workers, o.affinity);
  CheckThreadAffinityOrDie(o.affinity);
  uint64_t total_us = 0;
  for (unsigned read = 0; read <= 1; ++read) {
    const char *name = read ? "owner_local_read" : "fill";
    auto timing = detail::RunTimedPhase(pool, o.barrier, read, [&](uint32_t worker) {
      std::string key(o.key_bytes, '0'), value(o.value_bytes, '0'), output;
      output.reserve(o.value_bytes);
      auto part = range.Part(workers, worker);
      for (uint64_t i = 0; i < part.count; ++i) {
        auto idx = part.first + i;
        star::KeyForIndex(key, o.workload, idx);
        if (o.workload == "large") {
          auto state = SplitMix64(idx ^ 0xC209ULL);
          for (size_t j = 0; j < value.size(); ++j) {
            if (!(j & 7)) state = SplitMix64(state + j);
            value[j] = static_cast<char>('!' + ((state >> (8 * (j & 7))) & 255) % 94);
          }
        } else {
          star::Base36(value, 0, idx);
        }
        if (!read) engine.Put(key, value);
        else if (!engine.Get(key, &output) || output != value)
          throw std::runtime_error("owner read verification failed for key " + key);
      }
    });
    total_us += timing.us;
    std::printf("E2E_KV_BENCH_PHASE_TIME_US node=%u phase=%s duration_us=%llu op_count=%llu\n",
                id, name, static_cast<unsigned long long>(timing.us),
                static_cast<unsigned long long>(range.count));
    EmitSystemStats(engine, {"kv_bench", name, o.round, read, id, false}, o.memory, timing.counters);
  }
  std::printf("E2E_KV_BENCH_STRESS_TIME_US node=%u duration_us=%llu\n",
              id, static_cast<unsigned long long>(total_us));
}
}

int main(int argc, char **argv) try {
  const char *env = std::getenv("TIGON_OWNER_LOCAL_READ");
  bool owner_read = env && std::string_view(env) == "1";
  auto mode = star::ParseTigonMode(argc, argv, &owner_read);
  auto options = cxl_kv_bench::ParseMicrobenchOptions(argc, argv);
#ifdef TIGON_E2E_CANARY
  if (auto *keys = std::getenv("CXLKV_E2E_LATENCY_CANARY_TOTAL_KEYS"); keys && *keys) {
    options.total_keys = star::Number(keys);
    if (!options.total_keys) throw std::invalid_argument("invalid canary size");
  }
  options.workload = "latency_canary";
  options.canary_mode = true;
#endif
  if (owner_read && options.canary_mode) throw std::invalid_argument("owner read requires kv_bench");
  std::string role = E2E_VM_ROLE == 0 ? "vm0" : "vm1";
  auto config = star::ConfigureRunner(options, E2E_VM_ROLE, role + "_e2e_main", mode);
  options.affinity.worker_name_prefix = role + "_e2e_w";
  options.barrier.base_port = 28898;
  options.workers_per_host = config.workers_per_host;
  if (!star::CheckLayout(config, options.affinity) ||
      !cxl_kv_bench::CheckMicrobenchCapabilities(options, star::StaticCapabilities())) return 0;
  star::CheckWidths(options.key_bytes, options.value_bytes);
  config.key_bytes = options.key_bytes;
  config.fixed_value_size = config.max_value_bytes = options.value_bytes;
  auto engine = star::OpenRunner(config, options, star::MicrobenchBoundaries(options, config.node_count));
  if (owner_read) OwnerLocalRead(*engine, options);
  else if (!cxl_kv_bench::RunMicrobench(*engine, options)) return 0;
  engine.reset();
  auto tag = role + "_e2e_" E2E_SUITE_NAME;
  if (E2E_VM_ROLE) tag += "[node" + std::to_string(config.node_id) + "]";
  std::printf("%s: passed.\n", tag.c_str());
  return 0;
} catch (const std::exception &e) {
  std::fprintf(stderr, "TIGON_E2E_EXCEPTION: %s\n", e.what());
  return 1;
}
