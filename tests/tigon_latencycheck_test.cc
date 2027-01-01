#include "tests/tigon_fixture.h"

using namespace star;
using namespace star::test;

int main(int argc, char **argv) {
  CX_CHECK(argc == 2);
  std::string_view mode = argv[1];
  CX_CHECK(mode == "--mode=original" || mode == "--mode=prism");
  File file(mode == "--mode=original" ? original : prism);
  file.config.partition_boundaries_hash = IdentifyPartitions({}).hash;
  {
    Fixture f(file.config);
    Contention(f);
    Recycle(f);
    MPSCRingBuffer ring(f.memory);
    MPSCRingBuffer::Request req;
    char result[128];
    for (int i = 0; i < 70; ++i) {
      std::string value(97, char(i));
      ring.send(0, 1, value.data(), value.size());
      CX_CHECK(ring.dequeue(result, sizeof(result), req));
      CX_CHECK(req.src_worker == 1 && std::string_view(result, req.msg_bytes) == value);
      ring.SendResponse(0, 1, result, req.msg_bytes);
      auto size = ring.WaitResponse(1, result, sizeof(result));
      CX_CHECK(std::string_view(result, size) == value);
    }
  }
  auto e = OpenTigonEngine(file.config);
  e->RegisterWorkerThread(0, 0);
  for (int i = 109; i >= 0; --i) {
    e->Put(key(i), key(i));
    CX_CHECK(e->DebugMoveIn(key(i)));
  }
  CX_CHECK(e->DebugMoveOut(12) == 12);
  TigonFields rows;
  e->Scan(key(0), "", 120, &rows);
  CX_CHECK(rows.size() == 110);
  for (int i = 0; i < 110; ++i) {
    CX_CHECK(rows[i].first == key(i) && rows[i].second == key(i));
    CX_CHECK(e->Delete(key(i)));
  }
}
