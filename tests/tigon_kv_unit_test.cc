#include <chrono>

#include "tests/tigon_fixture.h"
#include "tools/tigon_runner.h"
#include "thirdparty_libs/YCSB-cpp/utils/utils.h"

using namespace star;
using namespace star::test;

namespace {
template <class F>
void Reject(F fn) {
  try {
    fn();
  } catch (const std::invalid_argument &) {
    return;
  }
  CX_CHECK(false);
}

void Boundaries() {
  for (auto wl : {"small", "uniform", "large", "hotread"}) {
    cxl_kv_bench::MicrobenchOptions o;
    o.workload = wl;
    o.total_keys = 143;
    o.key_bytes = o.workload == "large" ? 32 : 8;
    auto b = MicrobenchBoundaries(o, 4);
    size_t p = 0;
    for (auto suffix : {"10", "20", "30"}) {
      char prefix = o.workload == "large" ? 'u' : o.workload == "hotread" ? 'h' : 'k';
      CX_CHECK(b[p++] == prefix + std::string(o.key_bytes - 3, '0') + suffix);
    }
  }
  rapidjson::Document d;
  d.SetObject();
  auto b = TraceBoundaries(d, 4, 32);
  for (uint64_t i = 1; i <= 3; ++i) {
    auto n = std::to_string(i << 62);
    CX_CHECK(b[i-1] == "user" + std::string(28 - n.size(), '0') + n);
  }
  for (uint64_t i = 0; i < 4096; ++i) {
    auto hash = ycsbc::utils::FNVHash64(i);
    auto k = "user" + key(hash, 28);
    CX_CHECK(std::upper_bound(b.begin(), b.end(), k) - b.begin() == int64_t(hash >> 62));
  }
  Reject([] { ValidatePartitions({"b","a"}, 3, 8); });
  Reject([] { ValidatePartitions({""}, 2, 8); });
  Reject([] { ValidatePartitions({"a","a"}, 3, 8); });
  Reject([] { ValidatePartitions({"123456789"}, 2, 8); });
}

TigonFields Concurrent(TigonMode mode, size_t width) {
  File file(mode, 1, width, 10);
  auto e = OpenTigonEngine(file.config);
  CX_CHECK(e->MaxHosts() == 16 && e->MaxWorkersPerHost() == 63 && e->MaxTotalWorkers() == 512);
  CX_CHECK(e->SupportsScan() && e->SupportsDelete());
  auto c = file.config;
  cxl_kv_bench::ThreadAffinityExpectation a;
  CX_CHECK(!CheckLayout(c, a));
  a.background_cores = {1};
  c.node_count = 16;
  c.workers_per_host = 32;
  CX_CHECK(CheckLayout(c, a));
  c.workers_per_host = 33;
  CX_CHECK(!CheckLayout(c, a));
  c.node_count = 17;
  c.workers_per_host = 1;
  CX_CHECK(!CheckLayout(c, a));
  c.node_count = 1;
  c.workers_per_host = 64;
  CX_CHECK(!CheckLayout(c, a));
  Reject([&] { e->RegisterWorkerThread(512, 0); });
  Reject([&] { e->RegisterWorkerThread(0, 63); });
  e->RegisterWorkerThread(0, 0);
  std::string out = "missing";
  TigonFields rows;
  Reject([&] { e->Get("", &out); });
  Reject([&] { e->Put("", ""); });
  Reject([&] { e->Delete(""); });
  Reject([&] { e->Scan("", "", 1, &rows); });
  Reject([&] { e->Put(key(0, width+1), ""); });
  Reject([&] { e->Put("k", std::string(UINT16_MAX+1, 'x')); });
  CX_CHECK(!e->Get(out, &out) && out.empty());
  e->Put("k", "");
  out = "k";
  CX_CHECK(e->Get(out, &out) && out.empty());
  e->Put("k", std::string(UINT16_MAX, 'v'));
  out = "k";
  CX_CHECK(e->Get(out, &out) && out == std::string(UINT16_MAX, 'v'));
  CX_CHECK(e->Delete("k") && !e->Delete("k"));
  e->Scan("", "", 0, &rows);
  e->UnregisterWorkerThread();
  constexpr int workers = 8;
  constexpr int count = 2048;
  std::thread threads[workers];
  std::atomic<int> ready{0};
  for (int t = 0; t < workers; ++t) threads[t] = std::thread([&,t] {
    e->RegisterWorkerThread(t, t);
    ++ready;
    while (ready != workers) _mm_pause();
    e->Put("same", "same");
    std::string value;
    TigonFields batch;
    for (int i = t; i < count; i += workers) {
      auto k = key((i * 31) % count, width);
      e->Put(k, k);
      if (mode == original) CX_CHECK(e->DebugMoveIn(k));
      CX_CHECK(e->Get(k, &value) && value == k);
      if (i % 3 == 0) {
        CX_CHECK(e->Delete(k) && !e->Get(k, &value) && value.empty());
        e->Put(k, k);
      }
      if ((i / workers) % 9 == 0) {
        e->Scan(k, "", 13, &batch);
        CX_CHECK(!batch.empty() && batch.front().first == k);
        for (size_t j = 0; j < batch.size(); ++j) {
          CX_CHECK(batch[j].first == batch[j].second);
          if (j) CX_CHECK(batch[j-1].first < batch[j].first);
        }
        e->DebugMoveOut(8);
      }
    }
    e->UnregisterWorkerThread();
  });
  for (auto &t : threads) t.join();
  e->RegisterWorkerThread(0, 0);
  CX_CHECK(stat(*e, "move_out_count") > 100 && e->Delete("same"));
  e->Scan(key(0,width), "", UINT64_MAX, &rows);
  CX_CHECK(rows.size() == count);
  for (int i = 0; i < count; ++i) {
    auto k = key(i, width);
    CX_CHECK(rows[i].first == k && rows[i].second == k);
    CX_CHECK(e->Get(k, &out) && out == k);
  }
  auto all = rows;
  e->Scan(rows[3].first, rows[100].second, 120, &rows);
  CX_CHECK(rows == TigonFields(all.begin()+3, all.begin()+100));
  e->Scan(rows.back().first, rows.front().first, 1, &rows);
  CX_CHECK(rows.empty());
  for (int i = 0; i < count; ++i) CX_CHECK(e->Delete(key(i, width)));
  e->Scan("0", "", 1, &rows);
  CX_CHECK(rows.empty() && !stat(*e, "smeta_live_count"));
  return all;
}

void Split(TigonMode mode) {
  File file(mode);
  Fixture f(file.config);
  auto &tree = f.rows.shared;
  constexpr size_t n = CXLTableBTreeOLC<32>::BTreeLeaf::maxEntries;
  auto insert = [&](size_t i) {
    return tree.insert(Key::from(key(i)), BTreeOLCValue<hw>::stage(16*(i+1)));
  };
  auto verify = [&](size_t count) {
    CXLTableBTreeOLC<32>::ScanBuffer buffer;
    size_t seen = 0;
    tree.scanOCC({}, false, {}, UINT64_MAX, buffer, [](auto, auto, size_t){ return true; },
        [&](auto k, auto v, size_t) {
          CX_CHECK(k == key(seen) && v.offset() == 16*(seen+1));
          ++seen;
          return true;
        });
    CX_CHECK(seen == count);
    for (size_t i = 0; i < count; ++i) {
      BTreeOLCValue<hw> v;
      CX_CHECK(tree.lookup(key(i), v) && v.offset() == 16*(i+1));
    }
  };
  EbrGuard guard(f.ebr);
  for (size_t i = 0; i < n; ++i) CX_CHECK(insert(i) == InsertResult::kInserted);
  f.memory.allocator.DrainAllCaches();
  auto free = f.memory.AllocatorFreeHwcc();
  auto *root = tree.root();
  f.memory.DebugSetFailHwccPageAllocAfter(1);
  CX_CHECK(insert(n) == InsertResult::kOutOfMemory && root == tree.root());
  f.memory.allocator.DrainAllCaches();
  CX_CHECK(free == f.memory.AllocatorFreeHwcc());
  verify(n);
  f.memory.DebugSetFailHwccPageAllocAfter(-1);
  for (size_t i = n; i < 3*n; ++i) CX_CHECK(insert(i) == InsertResult::kInserted);
  verify(3*n);
}

std::atomic<Shared *> paused{};
void Pause(Shared *s) {
  paused = s;
  while (paused.load()) _mm_pause();
}

void Exclusion(TigonMode mode) {
  File file(mode);
  Fixture f(file.config);
  auto &rows = f.rows;
  for (auto n : {32, 1000}) {
    std::string old(n, 'o'), fresh(n == 32 ? 64 : 1025, 'n');
    f.put("a", old);
    f.migrate("a");
    Hooks::fast_reader = Pause;
    std::thread reader([&] {
      Scope scope(fg);
      f.ebr.Register(1);
      {
        EbrGuard guard(f.ebr);
        std::string value;
        CX_CHECK(rows.remote_read(f.shared("a"), &value) == RowAccessStatus::kOk && value == old);
      }
      f.ebr.Unregister();
    });
    while (!paused.load()) _mm_pause();
    std::thread writer;
    {
      EbrGuard guard(f.ebr);
      auto *s = paused.load();
      auto off = s->load() & Shared::kOffset;
      auto *l = f.local("a");
      CX_CHECK(l->slot_bytes() == (n == 32 ? 64 : 2048) && l->scc_capacity() == l->slot_bytes());
      CX_CHECK(s->locks() == Shared::kReaderUnit);
      writer = std::thread([&] {
        Scope scope(fg);
        f.ebr.Register(2);
        f.put("a", fresh);
        f.ebr.Unregister();
      });
      while (!(s->locks() & Shared::kWriteLockMask)) _mm_pause();
      CX_CHECK((s->load() & Shared::kOffset) == off && s->length() == n);
      paused = nullptr;
      reader.join();
      writer.join();
      CX_CHECK((off != (s->load() & Shared::kOffset)) == (n == 32));
      CX_CHECK(s->length() == fresh.size() && !s->locks());
    }
    Hooks::fast_reader = nullptr;
    f.check("a", fresh);
    Hooks::fail_growth = true;
    CX_CHECK(rows.upsert(Key::from("a"), std::string(4096, 'x')) == PutStatus::kOutOfMemory);
    Hooks::fail_growth = false;
    f.check("a", fresh);
    {
      EbrGuard guard(f.ebr);
      f.shared("a")->set_bit(rows.scc.self_bit, false);
    }
    Hooks::after_invalidate = Pause;
    std::thread evict([&] {
      Scope scope(fg);
      f.ebr.Register(3);
      CX_CHECK(rows.move_row_out(1) == 1);
      f.ebr.Unregister();
    });
    while (!paused.load()) _mm_pause();
    {
      EbrGuard guard(f.ebr);
      auto *s = paused.load();
      auto word = s->load();
      CX_CHECK(!(word & (Shared::kValid | Shared::kLatch | rows.scc.self_bit)) && s->locks() == Shared::kWriteLockMask);
      std::string out;
      CX_CHECK(rows.remote_read(s, &out) == RowAccessStatus::kRetry);
      CX_CHECK(rows.remote_update(s, "bad") == PutStatus::kRetry);
      CX_CHECK(s->locks() == Shared::kWriteLockMask && s->load() == word);
    }
    paused = nullptr;
    evict.join();
    Hooks::after_invalidate = nullptr;
    f.check("a", fresh);
    f.migrate("a");
    f.check("a", fresh);
    CX_CHECK(rows.delete_and_update_next_key_info("a"));
    f.drain();
    CX_CHECK(!f.memory.ClusterChunkFreeSwcc());
  }
}

void Capacity(TigonMode mode) {
  File file(mode);
  Fixture f(file.config);
  Recycle(f);
  auto &m = f.memory;
  auto &r = f.rows;
  f.put("a", "v");
  f.drain();
  auto free = m.AllocatorFreeHwcc();
  auto available = m.ClusterChunkFreeSwcc();
  {
    EbrGuard guard(f.ebr);
    CX_CHECK(r.table.insert_and_process_adjacent_tuples(Key::from("a"), [](auto *, auto &, auto *) {
      CX_CHECK(false);
      return false;
    }) == InsertResult::kExists);
  }
  f.check("a", "v");
  CX_CHECK(available == m.ClusterChunkFreeSwcc());
  std::vector<void *> slabs;
  while (auto *p = m.allocator.TryAllocate(S, cxl_shm::kSwccSlabBytes)) slabs.push_back(p);
  CX_CHECK(!slabs.empty() && r.move_row_in("a") == MigrationStatus::kSwccFull);
  f.drain();
  CX_CHECK(!m.ClusterChunkFreeHwcc() && m.AllocatorFreeHwcc() == free);
  for (auto *p : slabs) m.allocator.Free(S, p, cxl_shm::kSwccSlabBytes);
  CX_CHECK(r.delete_and_update_next_key_info("a"));
  f.drain();
  constexpr auto n = CXLTableBTreeOLC<32>::BTreeLeaf::maxEntries;
  constexpr size_t count = n + 5*(n/2);
  for (size_t i = 0; i <= count; ++i) {
    f.put(key(i), key(i));
    if (i < count) f.migrate(key(i));
  }
  std::vector<void *> meta, pages;
  for (int i = 0; i < 600; ++i) meta.push_back(m.TryAllocate(H, 16));
  for (size_t i = 0; i < meta.size(); ++i) {
    CX_CHECK(meta[i]);
    if (i % 128) m.Free(H, meta[i], 16);
  }
  f.drain();
  while (auto *p = m.TryAllocatePage(H)) pages.push_back(p);
  CX_CHECK(!pages.empty() && m.ClusterChunkFreeHwcc() > 4096 && !m.TryAllocatePage(H));
  f.migrate(key(count));
  CX_CHECK(r.move_out_count >= 128);
  for (auto *p : pages) m.allocator.Free(H, p, 4096);
  for (size_t i = 0; i < meta.size(); i += 128) m.Free(H, meta[i], 16);
  for (size_t i = 0; i <= count; ++i) {
    f.check(key(i), key(i));
    CX_CHECK(r.delete_and_update_next_key_info(key(i)));
  }
  f.drain();
  CX_CHECK(!m.ClusterChunkFreeHwcc() && !m.ClusterChunkFreeSwcc());
}

void Reconnect(TigonMode mode) {
  File file(mode);
  auto c = file.config;
  c.partition_boundaries_hash = IdentifyPartitions({}).hash;
  uint64_t free;
  {
    Fixture f(c);
    f.drain();
    free = f.memory.AllocatorFreeSwcc();
    f.put("a", std::string(1000, 'v'));
    f.migrate("a");
    f.put("a", std::string(32, 'x'));
#ifdef CXL_SHM_SWCC_COHERENCE_CHECK
    {
      EbrGuard guard(f.ebr);
      latency_sim::FixedLatencyCacheWriteback(priv, f.local("a"), 2048);
      latency_sim::FixedLatencyCacheWriteback(priv, f.rows.table.root(), 4096);
      memory_utils::flush_writeback_fence();
    }
#endif
    f.drain();
  }
  auto mismatch = c;
  ++mismatch.partition_boundaries_hash;
  Reject([&] { CXLMemory bad(mismatch); });
  {
    Fixture f(c);
    CX_CHECK(!f.memory.fresh_init && f.rows.clock.tracker.size() == 1);
    CX_CHECK(f.memory.ClusterChunkFreeHwcc() == 4096 - 16);
    CX_CHECK(f.memory.ClusterChunkFreeSwcc() == 2 * (8192 - 2048));
    {
      EbrGuard guard(f.ebr);
      auto *l = f.local("a");
      CX_CHECK(l->slot_bytes() == 2048 && l->scc_capacity() == 2048);
      CX_CHECK(l->node() && l->node()->lmeta == l && l->node()->smeta == f.shared("a"));
    }
    CX_CHECK(f.rows.move_row_out(1) == 1);
    f.check("a", std::string(32, 'x'));
    CX_CHECK(f.rows.delete_and_update_next_key_info("a"));
    f.drain();
    CX_CHECK(f.memory.AllocatorFreeSwcc() == free && !f.memory.ClusterChunkFreeSwcc());
  }
}

const Channel *peer;
int inspections;
void BeforeRemove(Shared *) {
  peer->signal();
  peer->wait();
}
void InspectEviction(Shared *s) {
  if (!(s->load() & Shared::kValid) && inspections++ == 0) peer->signal();
}
void InspectInsertion(Shared *) {
  if (++inspections == 1) {
    peer->signal();
    peer->wait();
  }
}

void Interleavings(MemoryConfig c, const Channel &sync) {
  peer = &sync;
  auto e = OpenTigonEngine(c, {"m"});
  e->RegisterWorkerThread(c.node_id, 0);
  TigonFields expected{{"a","P"},{"b","K"},{"c","S"}}, out;
  if (!c.node_id) {
    for (auto k : {1,0,2}) {
      auto &[name, v] = expected[k];
      e->Put(name, v);
      CX_CHECK(e->DebugMoveIn(name));
    }
    Hooks::before_remove = BeforeRemove;
    CX_CHECK(e->DebugMoveOut(1) == 1);
    Hooks::before_remove = nullptr;
    sync.wait();
    CX_CHECK(e->DebugMoveOut(3) == 3);
    CX_CHECK(e->DebugMoveIn("a") && e->DebugMoveIn("c"));
    sync.signal();
    sync.wait();
    CX_CHECK(e->DebugMoveIn("b"));
    sync.signal();
  } else {
    inspections = 0;
    Hooks::scan_inspect = InspectEviction;
    sync.wait();
    e->Scan("a", "d", 3, &out);
    CX_CHECK(inspections && out == expected);
    e->Scan("a", "d", 3, &out);
    CX_CHECK(out == expected);
    sync.signal();
    sync.wait();
    inspections = 0;
    Hooks::scan_inspect = InspectInsertion;
    e->Scan("a", "d", 3, &out);
    CX_CHECK(inspections >= 5 && out == expected);
    Hooks::scan_inspect = nullptr;
  }
  sync.barrier();
  Hooks::fail_migration = true;
  if (!c.node_id) {
    e->DebugMoveOut(3);
    for (int i = 0; i < 40; ++i) e->Put(key(i), key(i));
    sync.signal();
  } else {
    sync.wait();
    TigonFields all;
    for (int i = 0; i < 40; ++i) all.emplace_back(key(i), key(i));
    all.insert(all.end(), expected.begin(), expected.end());
    all.emplace_back("z", "Z");
    e->Put("z","Z");
    for (int repeat = 0; repeat < 2; ++repeat) {
      e->Scan("0", "", 100, &out);
      CX_CHECK(out == all);
    }
    CX_CHECK(stat(*e, "scan_hole_rpc_count") >= 86);
    e->Scan("a", "c", 10, &out);
    CX_CHECK(out == TigonFields(expected.begin(), expected.begin()+2));
  }
  sync.barrier();
  Hooks::fail_migration = false;
  e->UnregisterWorkerThread();
  sync.barrier();
}

void EmptyPartition(TigonMode mode) {
  File file(mode, 3, 32, 12);
  PartitionBoundaries bounds{"g", "t"};
  pid_t children[2];
  for (int i = 0; i < 2; ++i) {
    children[i] = fork();
    CX_CHECK(children[i] >= 0);
    if (!children[i]) {
      auto c = file.config;
      c.node_id = i+1;
      auto e = OpenTigonEngine(c, bounds);
      e->PhaseStartSync();
      e->PhaseStartSync();
      e.reset();
      _exit(0);
    }
  }
  auto e = OpenTigonEngine(file.config, bounds);
  e->RegisterWorkerThread(0, 0);
  e->PhaseStartSync();
  TigonFields expected{{"a","left"},{"t","right"},{"z","last"}}, out;
  for (auto &[k,v] : expected) e->Put(k,v);
  e->Scan("a", "", 10, &out);
  CX_CHECK(out == expected);
  e->Scan("g", "t", 10, &out);
  CX_CHECK(out.empty());
  e->Scan("g", "z", 10, &out);
  CX_CHECK(out == TigonFields(1,expected[1]));
  for (auto &[k,v] : expected) CX_CHECK(e->Delete(k));
  e->UnregisterWorkerThread();
  e->PhaseStartSync();
  for (auto pid : children) {
    int status;
    CX_CHECK(waitpid(pid, &status, 0) == pid && WIFEXITED(status) && !WEXITSTATUS(status));
  }
}

void Pressure(MemoryConfig c, const Channel &sync) {
  c.partition_boundaries_hash = IdentifyPartitions({"m"}).hash;
  std::vector<uint64_t> offsets;
  if (!c.node_id) {
    CXLMemory m(c);
    Scope scope(fg);
    for (int i = 0; i < 26; ++i) {
      auto *p = m.allocator.Allocate(H, MiB);
      offsets.push_back(m.pointer_to_offset(H, p));
    }
  }
  sync.barrier();
  {
    auto e = OpenTigonEngine(c, {"m"});
    sync.barrier();
    std::thread workers[4];
    for (int t = 0; t < 4; ++t) workers[t] = std::thread([&,t] {
      e->RegisterWorkerThread(4*c.node_id + t, t);
      std::string out;
      TigonFields batch;
      for (int i = t; i < 128; i += 4) {
        auto k = (c.node_id ? "a" : "z") + key(i,31);
        e->Put(k,k);
        CX_CHECK(e->Get(k,&out) && out == k);
        e->Scan(k, "", 3, &batch);
        CX_CHECK(!batch.empty() && batch.front().first == k && batch.front().second == k);
        CX_CHECK(e->Delete(k) && !e->Get(k,&out));
      }
      e->UnregisterWorkerThread();
    });
    for (auto &worker : workers) worker.join();
    sync.barrier();
    CX_CHECK(stat(*e, "move_out_count") >= 128 && stat(*e, "migration_rpc_count") >= 128);
    sync.barrier();
  }
  sync.barrier();
  if (!c.node_id) {
    CXLMemory m(c);
    Scope scope(fg);
    for (auto off : offsets) m.allocator.Free(H, m.resolve(H, off), MiB);
  }
}

void ChunkAccountingZeroHwccPollution() {
  {
    File file(original);
    Fixture f(file.config);
    void *warm = f.memory.TryAllocate(P, 64);
    CX_CHECK(warm);
    const auto s0 = latency_sim::SnapshotCounters();
    void *p = f.memory.TryAllocate(P, 64);
    CX_CHECK(p && f.memory.ClusterChunkFreeSwcc() == 8192 - 128);
    f.memory.Free(P, p, 64);
    CX_CHECK(f.memory.ClusterChunkFreeSwcc() == 8192 - 64);
    const auto s1 = latency_sim::SnapshotCounters();
    CX_CHECK(s1.Total(hw).read == s0.Total(hw).read && s1.Total(hw).write == s0.Total(hw).write);
    f.memory.Free(P, warm, 64);
  }
  {
    File file(original);
    auto e = OpenTigonEngine(file.config);
    e->RegisterWorkerThread(0, 0);
    e->Put("k0", "v");
    const auto e0 = latency_sim::SnapshotCounters();
    for (int i = 1; i <= 8; ++i) e->Put("k" + std::to_string(i), "v");
    std::string out;
    for (int i = 1; i <= 8; ++i) CX_CHECK(e->Get("k" + std::to_string(i), &out) && out == "v");
    const auto e1 = latency_sim::SnapshotCounters();
    CX_CHECK(e1.At(fg, hw).write - e0.At(fg, hw).write == 2 * 16);
    CX_CHECK(stat(*e, "chunk_pool_free_swcc_bytes") == 8192 - 9 * 64);
    e->UnregisterWorkerThread();
  }
}

void IdlePollingZeroHwccWrite(MemoryConfig c, const Channel &sync) {
  auto e = OpenTigonEngine(c, {"m"});
  e->RegisterWorkerThread(c.node_id, 0);
  std::string out;
  if (!c.node_id) {
    e->Put("a", "v");
    sync.signal();
  } else {
    sync.wait();
    CX_CHECK(e->Get("a", &out) && out == "v");
    CX_CHECK(stat(*e, "scc_clflush_count") > 0);
  }
  sync.barrier();
  const auto before_start = latency_sim::SnapshotCounters();
  e->OnPhaseBarrierStart();
  e->PhaseStartSync();
  const auto after_sync = latency_sim::SnapshotCounters();
  const auto sync_hwcc_writes = after_sync.Total(hw).write - before_start.Total(hw).write;
  const auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(2);
  if (c.node_id) {
    for (int i = 0; i < 16; ++i) CX_CHECK(e->Get("a", &out) && out == "v");
  }
  while (std::chrono::steady_clock::now() < deadline) _mm_pause();
  const auto before_end = latency_sim::SnapshotCounters();
  sync.barrier();
  e->OnPhaseBarrierEnd();
  constexpr auto bg = latency_sim::ExecutionClass::kBackground;
  CX_CHECK(before_end.At(bg, hw).write == after_sync.At(bg, hw).write);
  CX_CHECK(stat(*e, "phase_sim_hwcc_write") ==
           sync_hwcc_writes + (before_end.At(fg, hw).write - after_sync.At(fg, hw).write));
  if (c.node_id) CX_CHECK(stat(*e, "shared_fast_read_hits") == 16);

#ifndef NDEBUG
  e->OnPhaseBarrierStart();
  e->PhaseStartSync();
  if (!c.node_id) {
    for (int i = 0; i < 32; ++i) {
      auto k = key(i);
      e->Put(k, "v");
      CX_CHECK(e->DebugMoveIn(k));
    }
    peer = &sync;
    Hooks::before_remove = [](Shared *s) {
      paused = s;
      peer->wait();
      Hooks::before_remove = nullptr;
      paused = nullptr;
    };
    sync.signal();
    while (!paused.load()) _mm_pause();
    sync.signal();
  } else {
    sync.wait();
    Hooks::fail_migration = true;
    e->Put("z", "v");
    if (c.mode == original) CX_CHECK(!e->DebugMoveIn("z"));
    Hooks::fail_migration = false;
    sync.wait();
    sync.signal();
  }
  e->OnPhaseBarrierEnd();
  if (!c.node_id) {
    CX_CHECK(!Hooks::before_remove.load() && stat(*e, "move_out_count") == 33);
    peer = nullptr;
  }
  const std::array<uint64_t, 5> local{
      stat(*e, "allocator_hwcc_free_bytes"), stat(*e, "allocator_swcc_free_bytes"),
      stat(*e, "chunk_pool_free_hwcc_bytes"), stat(*e, "chunk_pool_free_swcc_bytes"),
      stat(*e, "swcc_free")};
  std::array<uint64_t, 5> remote;
  CX_CHECK(write(sync.send, local.data(), sizeof(local)) == sizeof(local));
  CX_CHECK(read(sync.receive, remote.data(), sizeof(remote)) == sizeof(remote));
  CX_CHECK(local == remote);
#endif
  e->UnregisterWorkerThread();
  sync.barrier();
}

void Accounting(MemoryConfig c, const Channel &sync) {
  auto e = OpenTigonEngine(c, {"m"});
  e->RegisterWorkerThread(c.node_id, 0);
  for (uint32_t owner : {0,1}) {
    const bool server = c.node_id == owner;
    auto k = owner ? "z" : "a";
    sync.barrier();
    if (server) sync.wait();
    e->OnPhaseBarrierStart();
    auto start = latency_sim::SnapshotCounters();
    if (!server) sync.signal();
    e->PhaseStartSync();
    if (!server) {
      e->Put(k, "first");
      sync.signal();
    } else sync.wait();
    auto before = latency_sim::SnapshotCounters();
    std::string out;
    CX_CHECK(e->Get(k, &out) && out == "first");
    auto after = latency_sim::SnapshotCounters();
    if (server) {
      sync.signal();
      sync.wait();
    } else {
      sync.wait();
      CX_CHECK(e->Delete(k));
      e->Put(k, "tail");
      CX_CHECK(e->Delete(k));
      sync.signal();
    }
    sync.barrier();
    auto end = latency_sim::SnapshotCounters();
    e->OnPhaseBarrierEnd();
    for (auto [domain,name] : {std::pair{hw,"hwcc"},{sw,"swcc"},{priv,"priv"}}) {
      auto a = before.Total(domain), b = after.Total(domain);
      for (auto [metric,value] : std::initializer_list<std::pair<const char *,uint64_t>>{
          {"read",b.read-a.read},{"write",b.write-a.write},{"nt_write",b.nt_write-a.nt_write},
          {"invalidate",b.invalidate-a.invalidate},{"writeback",b.writeback-a.writeback}}) {
        auto phase = stat(*e, std::string("phase_sim_")+name+"_"+metric);
        CX_CHECK(phase >= value);
        if (server && domain == sw && std::string_view(metric) == "writeback") {
          CX_CHECK(a.writeback > start.Total(sw).writeback);
          CX_CHECK(end.Total(sw).writeback > b.writeback);
          CX_CHECK(phase >= end.Total(sw).writeback - start.Total(sw).writeback);
        }
      }
    }
  }
  e->UnregisterWorkerThread();
  sync.barrier();
}
}

int main() {
  Boundaries();
  ChunkAccountingZeroHwccPollution();
  for (auto mode : {original, prism}) {
    Pair(mode, IdlePollingZeroHwccWrite);
    Pair(mode, Interleavings);
    Pair(mode, Accounting);
    Pair(mode, Pressure);
    EmptyPartition(mode);
    Split(mode);
    Exclusion(mode);
    Capacity(mode);
    Reconnect(mode);
  }
  for (auto width : {8,16,32}) CX_CHECK(Concurrent(original,width) == Concurrent(prism,width));
}
