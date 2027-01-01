#pragma once

#include <charconv>
#include <cstdlib>
#include <distributed_notify.h>

#include "cxl_kv_bench/e2e_microbench.h"
#include "cxl_vm_infra/experiment_config_loader.h"
#include "kv/tigon_kv_engine.h"

namespace star {
inline TigonMode ParseTigonMode(int &argc, char **argv, bool *owner_read = nullptr) {
  const char *env = std::getenv("TIGON_MODE");
  std::string_view mode = env && *env ? env : "original";
  constexpr std::string_view prefix = "--tigon_mode=";
  int dst = 1;
  for (int i = 1; i < argc; ++i) {
    std::string_view arg(argv[i]);
    if (arg.substr(0, prefix.size()) == prefix) mode = arg.substr(prefix.size());
    else if (owner_read && arg == "--owner-local-read") *owner_read = true;
    else argv[dst++] = argv[i];
  }
  argc = dst;
  argv[dst] = nullptr;
  if (mode == "original") return TigonMode::kOriginal;
  if (mode == "prism") return TigonMode::kPrism;
  throw std::invalid_argument("invalid tigon_mode");
}

inline uint64_t Number(std::string_view s) {
  uint64_t n;
  auto end = s.data() + s.size();
  auto [p, ec] = std::from_chars(s.data(), end, n);
  if (ec != std::errc{} || p != end) throw std::invalid_argument("invalid number");
  return n;
}

inline std::filesystem::path ProjectRoot() {
  auto root = cxlkv_experiment_config::FindProjectRoot();
  if (!root) throw std::runtime_error("cannot locate Tigon root");
  return *root;
}

inline MemoryConfig ConfigureRunner(cxl_kv_bench::RunnerOptions &options, uint32_t role,
                                    const std::string &main_name, TigonMode mode) {
  rapidjson::Document doc;
  const auto root = ProjectRoot();
  cxlkv_experiment_config::ParseJsoncFile(cxlkv_experiment_config::SelectedNodeConfigPath(root), &doc);
  if (doc.IsObject() && doc.HasMember("guest_cpu") && doc["guest_cpu"].IsObject()) {
    const auto &cpu = doc["guest_cpu"];
    if (!cpu.HasMember("background") || (cpu["background"].IsArray() && cpu["background"].Empty()))
      return {};
  }
  cxlkv_experiment_config::LoadMergedExperimentConfig(root, &doc);
  const auto &shared = doc["shared_memory"];
  const auto &vm = doc["vm"];
  const auto &guest = doc["guest_cpu"];
  auto bytes = [&](const char *name) { return shared[name].GetUint64() << 20; };
  auto count = vm["count"].GetUint();
  auto *env = std::getenv("CXLKV_NODE_ID");
  auto id = env && *env ? Number(env) : role;
  if (id >= count) throw std::invalid_argument("CXLKV_NODE_ID out of range");
  auto h = bytes("hwcc_size_mb"), s = bytes("swcc_size_mb"), e = bytes("extra_swcc_size_mb");
  options.memory = {h, s, e};
  options.barrier.node_id = id;
  std::string ip = vm["first_ip"].GetString();
  auto dot = ip.rfind('.');
  if (dot == ip.npos) throw std::invalid_argument("invalid first_ip");
  auto last = Number(ip.substr(dot + 1));
  if (count <= TigonKvEngine::MaxHosts()) {
    if (!last || last > 255 - count) throw std::invalid_argument("invalid first_ip");
    for (uint32_t i = 0; i < count; ++i)
      options.barrier.node_ips.push_back(ip.substr(0, dot + 1) + std::to_string(last + i));
  }
  auto &a = options.affinity;
  for (auto &cpu : guest["foreground"].GetArray()) a.foreground_cores.push_back(cpu.GetInt());
  for (auto &cpu : guest["background"].GetArray()) a.background_cores.push_back(cpu.GetInt());
  a.main_thread_name = main_name;
  a.indexed_background_prefixes = {"tigon_disp"};
  a.allow_zero_background_threads = false;
  MemoryConfig c{shared["device_path"].GetString(), h, s, e, uint32_t(id), count};
  c.workers_per_host = a.foreground_cores.size();
  c.mode = mode;
  return c;
}

inline bool CheckLayout(const MemoryConfig &c, const cxl_kv_bench::ThreadAffinityExpectation &a) {
  if (c.node_count > TigonKvEngine::MaxHosts()) std::puts("not support: hosts exceed MaxHosts");
  else if (c.workers_per_host > StaticCapabilities().max_workers_per_host)
    std::puts("not support: workers per host exceed MaxWorkersPerHost");
  else if (uint64_t(c.node_count) * c.workers_per_host > StaticCapabilities().max_total_workers)
    std::puts("not support: total workers exceed MaxTotalWorkers");
  else if (a.background_cores.empty()) std::puts("not support: missing background core for dispatcher");
  else return true;
  return false;
}

inline void CheckWidths(size_t key, size_t value) {
  if (key != 8 && key != 16 && key != 32) throw std::invalid_argument("invalid key_bytes");
  if (!value || value > UINT16_MAX) throw std::invalid_argument("invalid value_bytes");
}

struct Range {
  uint64_t first, count;
  Range Part(uint32_t parts, uint32_t i) const {
    const auto n = count / parts, extra = count % parts;
    return {first + n * i + std::min<uint64_t>(extra, i), n + (i < extra)};
  }
};

inline void Base36(std::string &out, size_t begin, uint64_t index) {
  constexpr char digits[] = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ";
  for (size_t i = out.size(); i > begin; index /= 36) out[--i] = digits[index % 36];
}

inline void KeyForIndex(std::string &key, std::string_view workload, uint64_t index) {
  key.front() = workload == "large" ? 'u' : workload == "hotread" ? 'h' : 'k';
  Base36(key, 1, index);
}

inline PartitionBoundaries MicrobenchBoundaries(const cxl_kv_bench::MicrobenchOptions &o,
                                               uint32_t nodes) {
  PartitionBoundaries result;
  for (uint32_t p = 1; p < nodes; ++p) {
    auto &key = result.emplace_back(o.key_bytes, '0');
    KeyForIndex(key, o.workload, Range{0, o.total_keys}.Part(nodes, p).first);
  }
  ValidatePartitions(result, nodes, o.key_bytes);
  return result;
}

inline PartitionBoundaries TraceBoundaries(const rapidjson::Value &doc, uint32_t nodes, size_t width) {
  PartitionBoundaries result;
  if (doc.HasMember("partition_boundaries")) {
    const auto &bounds = doc["partition_boundaries"];
    if (!bounds.IsArray() || bounds.Empty()) throw std::invalid_argument("invalid partition_boundaries");
    for (const auto &key : bounds.GetArray()) {
      if (!key.IsString()) throw std::invalid_argument("invalid partition_boundaries entry");
      result.emplace_back(key.GetString(), key.GetStringLength());
    }
  } else {
    for (uint32_t p = 1; p < nodes; ++p) {
      if (width >= 24) {
        auto digits = std::to_string(uint64_t((static_cast<__uint128_t>(p) << 64) / nodes));
        result.emplace_back("user" + std::string(width - 4 - digits.size(), '0') + digits);
      } else {
        auto &key = result.emplace_back(width, '\0');
        uint32_t rem = p;
        for (char &byte : key) {
          rem *= 256;
          byte = static_cast<char>(rem / nodes);
          rem %= nodes;
        }
      }
    }
  }
  ValidatePartitions(result, nodes, width);
  return result;
}

inline void InstallPhaseBarrier(cxl_kv_bench::PhaseBarrier &barrier, TigonKvEngine &engine) {
  barrier.callback = [ips = barrier.node_ips, id = barrier.node_id, base = barrier.base_port,
                      &engine](uint32_t phase, const std::string &) {
    if (ips.size() > 1) {
      auto ports = cxl_kv_bench::ports_for_phase(base, phase);
      if (id == 0) {
        sdl::wait_for_distributed_notify(ips.size() - 1, ports.leader_port, ips.front());
        for (size_t i = 1; i < ips.size(); ++i) sdl::notify(ips[i], ports.follower_port);
      } else {
        sdl::notify(ips.front(), ports.leader_port);
        sdl::wait_for_distributed_notify(1, ports.follower_port, ips.at(id));
      }
    }
    if (phase % 2 == 0) {
      engine.OnPhaseBarrierStart();
      engine.PhaseStartSync();
    } else {
      engine.OnPhaseBarrierEnd();
    }
  };
}

inline std::unique_ptr<TigonKvEngine> OpenRunner(MemoryConfig c, cxl_kv_bench::RunnerOptions &o,
                                                 PartitionBoundaries boundaries) {
  const auto &a = o.affinity;
  cxl_kv_bench::ConfigureCurrentThread(a.main_thread_name, a.background_cores.front());
  auto engine = OpenTigonEngine(c, std::move(boundaries), a.background_cores);
  engine->PrintRpcLayout();
  InstallPhaseBarrier(o.barrier, *engine);
  return engine;
}
}
