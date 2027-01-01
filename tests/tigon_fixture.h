#pragma once

#include <sys/wait.h>
#include <unistd.h>

#include <thread>
#include "kv/tigon_kv_engine.h"
#include "protocol/TwoPLPasha/TwoPLPashaMessage.h"

namespace star::test {
constexpr size_t MiB = 1 << 20;
constexpr auto fg = latency_sim::ExecutionClass::kForeground;
constexpr auto H = MemoryPool::kHwcc, S = MemoryPool::kSwcc, P = MemoryPool::kOwnerPrivateSwcc;
using Shared = TwoPLPashaMetadataShared;
using Local = TwoPLPashaMetadataLocal;
using Hooks = TigonDebugHooks;
using Key = FixedBytesKey<32>;
constexpr auto original = TigonMode::kOriginal, prism = TigonMode::kPrism;

struct File {
  MemoryConfig config;
  explicit File(TigonMode mode, uint32_t nodes = 1, size_t width = 32, size_t slabs = 6) {
    char path[] = "tigon-test-XXXXXX";
    int fd = mkstemp(path);
    CX_CHECK(fd >= 0);
    config = {path, 32 * MiB, slabs * cxl_shm::kSwccSlabBytes, 0, 0, nodes, 8, width, 0, mode};
    CX_CHECK(!ftruncate(fd, config.hwcc_bytes + config.swcc_bytes));
    CX_CHECK(!close(fd));
  }
  ~File() {
#ifdef CXL_SHM_SWCC_COHERENCE_CHECK
    cxl_shm::coherence::CleanupSidecarForPath(config.path.c_str());
#endif
    CX_CHECK(!unlink(config.path.c_str()));
  }
};

inline std::string key(size_t i, size_t width = 32) {
  auto s = std::to_string(i);
  return std::string(width - s.size(), '0') + s;
}

inline uint64_t stat(TigonKvEngine &engine, const std::string &name) {
  TigonFields fields;
  engine.CollectSystemStats(&fields);
  for (auto &[k, v] : fields) if (name == k) return std::stoull(v);
  throw std::runtime_error("missing stat " + name);
}

struct Fixture {
  CXLMemory memory;
  Scope scope{fg};
  CXL_EBR ebr;
  TwoPLPashaHelper<32> rows;

  explicit Fixture(MemoryConfig c) : memory(c), ebr(memory), rows(memory, ebr) {
    ebr.Register(0);
    if (!memory.fresh_init) {
      EbrGuard guard(ebr);
      rows.Recover();
    }
  }
  void drain() {
    ebr.SealAndTryReclaim();
    memory.allocator.DrainAllCaches();
  }
  void put(std::string_view k, std::string_view value) {
    CX_CHECK(rows.upsert(Key::from(k), value) == PutStatus::kOk);
  }
  void migrate(std::string_view k) {
    CX_CHECK(rows.move_row_in(k) == MigrationStatus::kOk);
  }
  Local *local(std::string_view k) {
    BTreeOLCValue<priv> v;
    CX_CHECK(rows.table.lookup(k, v));
    return rows.resolve(v);
  }
  Shared *shared(std::string_view k) {
    BTreeOLCValue<hw> v;
    CX_CHECK(rows.shared.lookup(k, v));
    return rows.resolve(v);
  }
  void check(std::string_view k, std::string_view expected) {
    std::string output;
    CX_CHECK(rows.local_get(k, &output) == RowAccessStatus::kOk && output == expected);
  }
};

inline void Contention(Fixture &f) {
  static_assert(sizeof(Local::latch) == 4);
  f.put("latch", "a");
  {
    EbrGuard guard(f.ebr);
    auto *l = f.local("latch");
    l->lock();
    std::atomic<int> waiting{0};
    std::thread threads[3];
    int serial = 0;
    for (auto &t : threads) t = std::thread([&] {
      Scope scope(fg);
      CX_CHECK(latency_sim::FixedLatencyAtomicLoadRaw(&l->latch, std::memory_order_relaxed, priv) == 1);
      ++waiting;
      for (int i = 0; i < 50; ++i) {
        std::lock_guard lock(*l);
        l->set_length(1);
        ++serial;
      }
    });
    while (waiting != 3) _mm_pause();
    l->unlock();
    for (auto &t : threads) t.join();
    CX_CHECK(serial == 150);
    CX_CHECK(!latency_sim::FixedLatencyAtomicLoadRaw(&l->latch, std::memory_order_relaxed, priv));
  }
  CX_CHECK(f.rows.delete_and_update_next_key_info("latch"));
  f.drain();
}

inline void Recycle(Fixture &f) {
  f.drain();
  auto &m = f.memory;
  auto before = m.AllocatorFreeSwcc();
  auto contiguous = m.allocator.GetMaxFreeBlock(S);
  f.put("row", "payload");
  f.migrate("row");
  auto clwb = f.rows.scc.scc_clwb_count.load();
  CX_CHECK(clwb && f.rows.move_row_out(1) == 1);
  f.migrate("row");
  CX_CHECK(f.rows.scc.scc_clwb_count == clwb);
  CX_CHECK(f.rows.move_row_out(1) == 1);
  f.put("row", "changed");
  f.migrate("row");
  CX_CHECK(f.rows.scc.scc_clwb_count > clwb);
  f.check("row", "changed");
  f.drain();
  CX_CHECK(m.ClusterChunkFreeSwcc() == 2 * (8192 - 64));
  CX_CHECK(m.ClusterChunkFreeHwcc() == 4096 - 16);
  auto used = m.AllocatorFreeSwcc();
  CX_CHECK(used + 2 * 8192 == before && m.allocator.GetMaxFreeBlock(S) < contiguous);
  CX_CHECK(f.rows.delete_and_update_next_key_info("row"));
  f.ebr.SealAndTryReclaim();
  CX_CHECK(!m.ClusterChunkFreeSwcc() && !m.ClusterChunkFreeHwcc());
  CX_CHECK(m.AllocatorFreeSwcc() == used);
  f.drain();
  CX_CHECK(m.AllocatorFreeSwcc() == before && m.allocator.GetMaxFreeBlock(S) == contiguous);
}

struct Channel {
  int send, receive;
  void signal() const { CX_CHECK(write(send, "x", 1) == 1); }
  void wait() const {
    char c;
    CX_CHECK(read(receive, &c, 1) == 1 && c == 'x');
  }
  void barrier() const { signal(); wait(); }
  ~Channel() { close(send); close(receive); }
};

template <class Fn>
void Pair(TigonMode mode, Fn fn) {
  File file(mode, 2, 32, 10);
  int a[2], b[2];
  CX_CHECK(!pipe(a) && !pipe(b));
  auto pid = fork();
  CX_CHECK(pid >= 0);
  if (!pid) {
    close(a[1]);
    close(b[0]);
    file.config.node_id = 1;
    fn(file.config, Channel{b[1], a[0]});
    _exit(0);
  }
  close(a[0]);
  close(b[1]);
  fn(file.config, Channel{a[1], b[0]});
  int status;
  CX_CHECK(waitpid(pid, &status, 0) == pid && WIFEXITED(status) && !WEXITSTATUS(status));
}
}
