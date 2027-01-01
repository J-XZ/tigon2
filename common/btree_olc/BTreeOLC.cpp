#include "core/Table.h"

namespace btreeolc_cxl {
template class BPlusTreeStorage<star::FixedBytesKey<8>, star::BTreeOLCValue<star::priv>, MemoryPool::kOwnerPrivateSwcc>;
template class BPlusTreeStorage<star::FixedBytesKey<16>, star::BTreeOLCValue<star::priv>, MemoryPool::kOwnerPrivateSwcc>;
template class BPlusTreeStorage<star::FixedBytesKey<32>, star::BTreeOLCValue<star::priv>, MemoryPool::kOwnerPrivateSwcc>;
}

namespace btreeolc {
template class BPlusTree<star::FixedBytesKey<8>, star::BTreeOLCValue<star::priv>>;
template class BPlusTree<star::FixedBytesKey<16>, star::BTreeOLCValue<star::priv>>;
template class BPlusTree<star::FixedBytesKey<32>, star::BTreeOLCValue<star::priv>>;
}
