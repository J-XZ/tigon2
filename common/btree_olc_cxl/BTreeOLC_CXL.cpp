#include "core/CXLTable.h"
#include "common/MPSCRingBuffer.h"

namespace btreeolc_cxl {
template class BPlusTreeStorage<star::FixedBytesKey<8>, star::BTreeOLCValue<star::hw>, MemoryPool::kHwcc>;
template class BPlusTreeStorage<star::FixedBytesKey<16>, star::BTreeOLCValue<star::hw>, MemoryPool::kHwcc>;
template class BPlusTreeStorage<star::FixedBytesKey<32>, star::BTreeOLCValue<star::hw>, MemoryPool::kHwcc>;
}
