#include "tests/tigon_fixture.h"

using namespace star;
using namespace star::test;

void Node(MemoryConfig c, const Channel &sync) {
  auto id = c.node_id;
  c.partition_boundaries_hash = IdentifyPartitions({"m"}).hash;
  {
    Fixture f(c);
    cxl_shm::coherence::SetRandomPrefetchForTest(true);
    sync.barrier();
    for (unsigned owner : {0, 1}) {
      if (owner == id) {
        Contention(f);
        Recycle(f);
      }
      sync.barrier();
    }
  }
  sync.barrier();
  auto e = OpenTigonEngine(c, {"m"});
  cxl_shm::coherence::SetRandomPrefetchForTest(true);
  e->RegisterWorkerThread(id, 0);
  auto remote = [id](int i) { return (id ? "a" : "z") + key(i, 31); };
  auto local = [id](int i) { return (id ? "z" : "a") + key(i, 31); };
  sync.barrier();
  constexpr int n = 160;
  std::string out;
  TigonFields rows;
  for (int i = 0; i < n; ++i) {
    e->Put(remote(i), std::string(111, 'x'));
    CX_CHECK(e->Get(remote(i), &out) && out == std::string(111, 'x'));
    e->Put(remote(i), remote(i));
    e->Scan(remote(i), "", 1, &rows);
    CX_CHECK(rows.size() == 1 && rows[0].second == remote(i));
  }
  sync.barrier();
  for (int i = 0; i < n; ++i)
    CX_CHECK(e->Get(local(i), &out) && out == local(i));
  CX_CHECK(e->DebugMoveOut(n) == n);
  sync.barrier();
  auto writes = stat(*e, "scc_clwb_count");
  for (int i = 0; i < n; ++i)
    CX_CHECK(e->Get(remote(i), &out) && out == remote(i));
  sync.barrier();
  CX_CHECK(stat(*e, "scc_clwb_count") == writes && stat(*e, "scc_clflush_count"));
  e->Scan("a", "", 2*n+1, &rows);
  CX_CHECK(rows.size() == 2*n);
  for (int i = 0; i < 2*n; ++i) {
    CX_CHECK(rows[i].first == rows[i].second);
    if (i) CX_CHECK(rows[i-1].first < rows[i].first);
  }
  sync.barrier();
  for (int i = 0; i < n; ++i) {
    CX_CHECK(e->Delete(remote(i)) && !e->Delete(remote(i)));
    CX_CHECK(!e->Get(remote(i), &out) && out.empty());
  }
  sync.barrier();
  CX_CHECK(!stat(*e, "smeta_live_count"));
  e->UnregisterWorkerThread();
  sync.barrier();
}

int main() {
  for (auto mode : {original, prism}) Pair(mode, Node);
}
