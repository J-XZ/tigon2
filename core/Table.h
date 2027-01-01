#pragma once

#include "core/CXLTable.h"
#include "common/btree_olc/BTreeOLC.h"

namespace star {
template <size_t MaxKeyBytes>
using TableBTreeOLC = btreeolc::BPlusTree<FixedBytesKey<MaxKeyBytes>, BTreeOLCValue<priv>>;
}
