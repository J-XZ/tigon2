#pragma once
// Adapted from https://github.com/zxjcarrot/spitfire/blob/main/include/engine/btreeolc.h
// Contributors: Jie Hou, Yilin Chen, Xinjing ZHou

#include "common/btree_olc_cxl/BTreeOLC_CXL.h"

namespace btreeolc {
using btreeolc_cxl::InsertResult;
using btreeolc_cxl::prefetch;

template <class KeyType, class ValueType>
class BPlusTree : public btreeolc_cxl::BPlusTree<KeyType, ValueType, star::priv> {
  using Base = btreeolc_cxl::BPlusTree<KeyType, ValueType, star::priv>;
  using typename Base::Action;
  using typename Base::WriteLock;
  using typename Base::Path;

 public:
  using Base::Base;
  using typename Base::BTreeLeaf;
  using typename Base::ScanEntry;
  using typename Base::ScanBuffer;

 private:
  static bool stage(BTreeLeaf *leaf, size_t pos, ScanEntry &out) {
    bool restart = false;
    if (!leaf->keys_[pos].template stage<star::priv>(out.key, restart)) return false;
    out.value = leaf->valueAt(pos);
    return true;
  }

  struct Adjacent {
    ScanEntry prev{}, next{};
    const ScanEntry *before = nullptr, *after = nullptr;
  };
  bool adjacent(BTreeLeaf *leaf, size_t pos, size_t n, bool inserting,
                WriteLock &prevLock, WriteLock &nextLock, Adjacent &out) const {
    if (pos) {
      if (!stage(leaf, pos - 1, out.prev)) return false;
      out.before = &out.prev;
    } else if (auto *prevLeaf = this->lockedLink(leaf, leaf->pre_)) {
      if (!prevLock.acquire(prevLeaf)) return false;
      const auto count = prevLeaf->getCount();
      if (!count || count > BTreeLeaf::maxEntries || !stage(prevLeaf, count - 1, out.prev)) return false;
      out.before = &out.prev;
    }
    const size_t next = inserting ? pos : pos + 1;
    if (next < n) {
      if (!stage(leaf, next, out.next)) return false;
      out.after = &out.next;
    } else if (auto *nextLeaf = this->lockedLink(leaf, leaf->next_)) {
      if (!nextLock.acquire(nextLeaf)) return false;
      const auto count = nextLeaf->getCount();
      if (!count || count > BTreeLeaf::maxEntries || !stage(nextLeaf, 0, out.next)) return false;
      out.after = &out.next;
    }
    return true;
  }

 public:
  template <class Allocate>
  InsertResult insert_lazy(const KeyType &key, Allocate &&allocate) {
    return this->insertImpl(key, [&](BTreeLeaf *, size_t, size_t, WriteLock &, WriteLock &, ValueType &out) {
      return allocate(out) ? Action::kCommit : Action::kAbort;
    });
  }

  template <class Prepare>
  InsertResult insert_and_process_adjacent_tuples(const KeyType &key, Prepare &&prepare) {
    return this->insertImpl(key, [&](BTreeLeaf *leaf, size_t pos, size_t n,
                                    WriteLock &prevLock, WriteLock &nextLock, ValueType &out) {
      Adjacent neighbors;
      if (!adjacent(leaf, pos, n, true, prevLock, nextLock, neighbors)) return Action::kRestart;
      return prepare(neighbors.before, out, neighbors.after) ? Action::kCommit : Action::kAbort;
    });
  }

  template <class Process, class After = std::nullptr_t>
  bool remove_and_process_adjacent_tuples(std::string_view key, Process &&process, After after = nullptr) {
    return this->removeImpl(key, true, [&](BTreeLeaf *leaf, size_t pos, size_t n,
                                         WriteLock &prevLock, WriteLock &nextLock) {
      Adjacent neighbors;
      ScanEntry cur{};
      if (!stage(leaf, pos, cur) || !adjacent(leaf, pos, n, false, prevLock, nextLock, neighbors))
        return Action::kRestart;
      return process(neighbors.before, cur, neighbors.after) ? Action::kCommit : Action::kAbort;
    }, after);
  }

 private:
  template <class Process>
  bool withLeaf(std::string_view key, Process &&process) {
    for (bool retry = false; ; retry = true) {
      if (retry) _mm_pause();
      Path path{};
      if (!this->template descend<false>(key, path)) continue;
      WriteLock lock;
      if (!this->lockLeaf(path, lock)) continue;
      auto *leaf = static_cast<BTreeLeaf *>(path.node);
      const size_t n = leaf->getCount();
      bool restart = false;
      const size_t pos = leaf->lowerBound(key, n, restart);
      if (restart) continue;
      if (pos == n || leaf->keys_[pos].template compare<star::priv>(key, restart)) return false;
      if (restart) continue;
      auto result = process(leaf, pos, n);
      if (result != Action::kRestart) return result == Action::kCommit;
    }
  }

 public:
  template <class Process>
  bool lookup_with_adjacent(std::string_view key, Process &&process) {
    return withLeaf(key, [&](BTreeLeaf *leaf, size_t pos, size_t n) {
      WriteLock prevLock, nextLock;
      Adjacent neighbors;
      ScanEntry cur{};
      if (!stage(leaf, pos, cur) || !adjacent(leaf, pos, n, false, prevLock, nextLock, neighbors))
        return Action::kRestart;
      return process(neighbors.before, cur, neighbors.after) ? Action::kCommit : Action::kAbort;
    });
  }

  template <class Replace>
  bool update_value(std::string_view key, ValueType &old, Replace &&replace) {
    return withLeaf(key, [&](BTreeLeaf *leaf, size_t pos, size_t) {
      const auto value = leaf->valueAt(pos);
      ValueType replacement;
      if (!replace(value, replacement)) return Action::kAbort;
      leaf->update(pos, replacement);
      old = value;
      return Action::kCommit;
    });
  }

  bool update_value(std::string_view key, ValueType replacement, ValueType &old) {
    return update_value(key, old, [&](ValueType, ValueType &out) {
      out = replacement;
      return true;
    });
  }

  template <class Visit>
  void for_each_live(Visit &&visit) const {
    ScanBuffer buffer;
    this->scanOCC({}, false, {}, UINT64_MAX, buffer,
        [](auto, auto, size_t) { return true; },
        [&](auto key, auto value, size_t) {
          visit(key, value);
          return true;
        });
  }
};
}
