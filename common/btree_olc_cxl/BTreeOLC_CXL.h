#pragma once
// Adapted from https://github.com/zxjcarrot/spitfire/blob/main/include/engine/btreeolc.h
// Contributors: Jie Hou, Yilin Chen, Xinjing ZHou

#include <array>
#include <new>
#include <string_view>
#include <type_traits>
#include <utility>

#include "common/CXL_EBR.h"

namespace btreeolc_cxl {
using star::CXLMemory;
using star::CXL_EBR;
using star::MemoryDomain;
using star::MemoryPool;
constexpr size_t kPageSize = 4096;
constexpr uint64_t kLockMask = 1ull << 10;
constexpr float kMergeThreshold = 0.4;
enum class InsertResult { kInserted, kExists, kOutOfMemory };
enum class SplitResult { kRestart, kOutOfMemory };
static inline void prefetch(char *, size_t) {}

template <MemoryDomain Domain>
constexpr MemoryPool TreePool() {
  static_assert(Domain == star::hw || Domain == star::priv);
  return Domain == star::hw ? MemoryPool::kHwcc : MemoryPool::kOwnerPrivateSwcc;
}

template <class Key, class Value, MemoryPool pool>
class BPlusTreeStorage {
  static constexpr auto Domain = pool == MemoryPool::kHwcc ? star::hw : star::priv;
  static_assert(Value::domain == Domain);
  static constexpr auto relaxed = std::memory_order_relaxed;
  template <class T>
  using Ptr = cxl_shm::CxlOffsetPtr<T, Domain>;

  template <class T>
  static LATENCY_SIM_FORCE_INLINE void move(T *dst, const T *src, size_t n) {
    if (n) latency_sim::FixedLatencyMemmoveSharedToShared(Domain, dst, Domain, src, n * sizeof(T));
  }
  template <class T>
  static LATENCY_SIM_FORCE_INLINE void copy(T *dst, const T *src, size_t n) {
    if (n) latency_sim::FixedLatencyMemcpySharedToShared(Domain, dst, Domain, src, n * sizeof(T));
  }
  static LATENCY_SIM_FORCE_INLINE size_t search(const Key *keys, size_t n, std::string_view key,
                                                bool &restart) {
    size_t left = 0, right = n;
    while (left < right) {
      const auto mid = left + (right - left) / 2;
      const auto cmp = keys[mid].template compare<Domain>(key, restart);
      if (restart || !cmp) return mid;
      if (cmp < 0) left = mid + 1;
      else right = mid;
    }
    return left;
  }

 public:
  using KeyType = Key;
  using ValueType = Value;
  using InsertResult = btreeolc_cxl::InsertResult;
  enum class NodeType : uint8_t { BTreeInner = 1, BTreeLeaf = 2 };

  struct NodeLock {
    uint64_t word;
    LATENCY_SIM_FORCE_INLINE uint64_t readLockOrRestart(bool &restart) const {
      auto version = latency_sim::FixedLatencyAtomicLoadRaw(&word, std::memory_order_acquire, Domain);
      if (version & kLockMask) restart = true;
      return version;
    }
    LATENCY_SIM_FORCE_INLINE void upgradeToWriteLockOrRestart(uint64_t version, bool &restart) {
      if (restart || (version & kLockMask) || !latency_sim::FixedLatencyAtomicCompareExchangeRaw(
              &word, version, version + kLockMask, std::memory_order_acquire, relaxed, Domain))
        restart = true;
    }
    LATENCY_SIM_FORCE_INLINE void writeLockOrRestart(bool &restart) {
      const auto version = readLockOrRestart(restart);
      upgradeToWriteLockOrRestart(version, restart);
    }
    LATENCY_SIM_FORCE_INLINE uint64_t downgradeToReadLock() {
      return star::FixedLatencyAtomicFetchAddRaw(&word, kLockMask, std::memory_order_release, Domain)
             + kLockMask;
    }
    LATENCY_SIM_FORCE_INLINE void writeUnlock() { downgradeToReadLock(); }
    LATENCY_SIM_FORCE_INLINE void checkOrRestart(uint64_t startRead, bool &restart) const {
      latency_sim::FixedLatencyAtomicFence(std::memory_order_acquire);
      if (latency_sim::FixedLatencyAtomicLoadRaw(&word, relaxed, Domain) != startRead) restart = true;
    }
    LATENCY_SIM_FORCE_INLINE void readUnlockOrRestart(uint64_t version, bool &restart) const {
      checkOrRestart(version, restart);
    }
  };

  struct NodeMetaData {
    NodeType type_;
    uint8_t reserved;
    uint16_t count_;
    uint32_t size_;
  };
  struct NodeBase : NodeLock {
    NodeMetaData meta_;
    LATENCY_SIM_FORCE_INLINE void init(NodeType type, uint16_t n) {
      latency_sim::FixedLatencyAtomicStoreRaw(&this->word, kLockMask * 2, relaxed, Domain);
      latency_sim::FixedLatencyMemoryStore(Domain, &meta_, NodeMetaData{type, 0, n, kPageSize});
    }
    LATENCY_SIM_FORCE_INLINE NodeType getType() const {
      return latency_sim::FixedLatencyAtomicLoadRaw(&meta_.type_, relaxed, Domain);
    }
    LATENCY_SIM_FORCE_INLINE uint16_t getCount() const {
      return latency_sim::FixedLatencyAtomicLoadRaw(&meta_.count_, relaxed, Domain);
    }
    LATENCY_SIM_FORCE_INLINE void setCount(uint16_t n) {
      latency_sim::FixedLatencyAtomicStoreRaw(&meta_.count_, n, relaxed, Domain);
    }
  };
  static_assert(sizeof(NodeBase) == 16);

  struct ScanEntry {
    KeyType key;
    ValueType value;
  };

  class BTreeLeaf : public NodeBase {
   public:
    static constexpr size_t maxEntries =
        (kPageSize - sizeof(NodeBase) - 2 * sizeof(Ptr<BTreeLeaf>)) /
        sizeof(std::pair<KeyType, ValueType>);
    Ptr<BTreeLeaf> pre_, next_;
    KeyType keys_[maxEntries];
    ValueType values_[maxEntries];

    void initialize(void *base, BTreeLeaf *prev, BTreeLeaf *next, size_t n) {
      this->init(NodeType::BTreeLeaf, n);
      pre_.AtomicStore(base, prev, relaxed);
      next_.AtomicStore(base, next, relaxed);
    }
    size_t lowerBound(std::string_view key, size_t n, bool &restart) const {
      if (n > maxEntries) {
        restart = true;
        return 0;
      }
      return search(keys_, n, key, restart);
    }
    ValueType valueAt(size_t pos) const {
      return ValueType::stage(values_[pos].row.AtomicLoadOffset(relaxed));
    }
    void update(size_t pos, ValueType value) {
      values_[pos].row.AtomicStoreOffset(value.offset(), relaxed);
    }
    void insert(size_t pos, const KeyType &key, ValueType val, size_t n) {
      CX_CHECK(pos <= n && n < maxEntries);
      move(keys_ + pos + 1, keys_ + pos, n - pos);
      move(values_ + pos + 1, values_ + pos, n - pos);
      latency_sim::FixedLatencyCopyLocalToShared(Domain, keys_ + pos, &key, sizeof(key));
      update(pos, val);
      this->setCount(n + 1);
    }
    void erase(size_t pos, size_t n) {
      move(keys_ + pos, keys_ + pos + 1, n - pos - 1);
      move(values_ + pos, values_ + pos + 1, n - pos - 1);
      this->setCount(n - 1);
    }
    const KeyType *split(void *base, BTreeLeaf *right, BTreeLeaf *old_next) {
      const auto n = this->getCount();
      const auto left = n / 2;
      right->initialize(base, this, old_next, n - left);
      copy(right->keys_, keys_ + left, n - left);
      copy(right->values_, values_ + left, n - left);
      this->setCount(left);
      next_.AtomicStore(base, right, relaxed);
      if (old_next) old_next->pre_.AtomicStore(base, right, relaxed);
      return &keys_[left - 1];
    }
    void merge(void *base, BTreeLeaf *right, BTreeLeaf *right_next) {
      const auto n = this->getCount(), m = right->getCount();
      copy(keys_ + n, right->keys_, m);
      copy(values_ + n, right->values_, m);
      this->setCount(n + m);
      next_.AtomicStore(base, right_next, relaxed);
      if (right_next) right_next->pre_.AtomicStore(base, this, relaxed);
    }
  };

  class BTreeInner : public NodeBase {
   public:
    static constexpr size_t maxEntries =
        (kPageSize - sizeof(NodeBase) - 7) / (sizeof(KeyType) + sizeof(Ptr<NodeBase>));
    static constexpr size_t childOffset = (maxEntries * sizeof(KeyType) + 7) & ~size_t{7};
    KeyType keys_[maxEntries];
    alignas(8) Ptr<NodeBase> children_[maxEntries];

    size_t lowerBound(std::string_view key, size_t n, bool &restart) const {
      if (n >= maxEntries) {
        restart = true;
        return 0;
      }
      return search(keys_, n, key, restart);
    }
    const KeyType *split(BTreeInner *right) {
      const size_t n = this->getCount(), left = n / 2 - 1;
      right->init(NodeType::BTreeInner, n - left - 1);
      copy(right->keys_, keys_ + left + 1, n - left - 1);
      copy(right->children_, children_ + left + 1, n - left);
      this->setCount(left);
      return &keys_[left];
    }
    void insert(size_t pos, const KeyType *sep, NodeBase *child, void *base) {
      const size_t n = this->getCount();
      CX_CHECK(n < maxEntries - 1 && pos <= n);
      move(keys_ + pos + 1, keys_ + pos, n - pos);
      move(children_ + pos + 2, children_ + pos + 1, n - pos);
      copy(keys_ + pos, sep, 1);
      children_[pos + 1].AtomicStore(base, child, relaxed);
      this->setCount(n + 1);
    }
    void erase(size_t pos, size_t n) {
      move(keys_ + pos, keys_ + pos + 1, n - pos - 1);
      move(children_ + pos + 1, children_ + pos + 2, n - pos - 1);
      this->setCount(n - 1);
    }
    void merge(BTreeInner *right, const KeyType *sep) {
      const size_t n = this->getCount(), m = right->getCount();
      copy(keys_ + n, sep, 1);
      copy(keys_ + n + 1, right->keys_, m);
      copy(children_ + n + 1, right->children_, m + 1);
      this->setCount(n + m + 1);
    }
  };
  static_assert(sizeof(BTreeLeaf) <= kPageSize);
  static_assert(sizeof(BTreeInner) <= kPageSize && BTreeInner::childOffset % 8 == 0);
  static_assert(std::is_trivial_v<BTreeLeaf> && std::is_trivial_v<BTreeInner>);
  using ScanBuffer = std::array<ScanEntry, BTreeLeaf::maxEntries>;

  BPlusTreeStorage(CXLMemory &memory, CXL_EBR &ebr)
      : memory_(memory), ebr_(ebr),
        root_(Domain == star::hw ? memory.bootstrap->root_hwcc_offset
                                 : memory.bootstrap->priv_root_offsets[memory.config.node_id]) {
    star::Scope scope(latency_sim::ExecutionClass::kBackground);
    CX_CHECK(KeyType::width == memory.config.key_bytes);
    if (!root_.load()) {
      auto *leaf = allocate<BTreeLeaf>();
      for (uint32_t retry = 0; !leaf; ++retry) {
        if (root_.load()) return;
        if (retry == memory.config.node_count) throw std::bad_alloc();
        memory_.allocator.GetMaxFreeBlock(pool);
        leaf = allocate<BTreeLeaf>();
      }
      leaf->initialize(memory_.base(), nullptr, nullptr, 0);
      uint64_t expected = 0;
      if (!root_.cas(expected, offset(leaf))) memory_.allocator.Free(pool, leaf, kPageSize);
    }
  }

  NodeBase *root() const { return resolve<NodeBase>(root_.load()); }

 protected:
  uint64_t offset(NodeBase *node) const { return memory_.pointer_to_offset(pool, node, kPageSize); }
  template <class T>
  T *resolve(uint64_t off) const { return memory_.resolve<T>(pool, off, kPageSize); }

  class WriteLock {
    NodeBase *node_ = nullptr;
   public:
    WriteLock() = default;
    WriteLock(const WriteLock &) = delete;
    WriteLock &operator=(const WriteLock &) = delete;
    ~WriteLock() { if (node_) node_->writeUnlock(); }
    bool acquire(NodeBase *node) {
      bool restart = false;
      node->writeLockOrRestart(restart);
      if (!restart) node_ = node;
      return !restart;
    }
    bool upgrade(NodeBase *node, uint64_t version) {
      bool restart = false;
      node->upgradeToWriteLockOrRestart(version, restart);
      if (!restart) node_ = node;
      return !restart;
    }
    uint64_t release() { return std::exchange(node_, nullptr)->downgradeToReadLock(); }
  };

  template <class T>
  LATENCY_SIM_FORCE_INLINE T *lockedLink(NodeBase *owner, const Ptr<T> &link) const {
    const auto version = latency_sim::FixedLatencyAtomicLoadRaw(&owner->word, relaxed, Domain);
    const auto off = link.AtomicLoadOffset(relaxed);
    bool restart = false;
    owner->checkOrRestart(version, restart);
    CX_CHECK(!restart && (version & kLockMask));
    return off ? resolve<T>(off) : nullptr;
  }

  struct Path {
    BTreeInner *parent;
    uint64_t versionParent;
    size_t pos;
    NodeBase *node;
    uint64_t versionNode;
  };
  struct Ancestors {
    std::array<Path, 32> levels;
    size_t depth = 0;
  };

  template <bool inserting>
  bool descend(std::string_view key, Path &path, Ancestors *stack = nullptr) const {
    auto &[parent, versionParent, pos, node, versionNode] = path;
    bool restart = false;
    node = root();
    versionNode = node->readLockOrRestart(restart);
    if (restart || node != root()) return false;
    while (node->getType() == NodeType::BTreeInner) {
      auto *inner = static_cast<BTreeInner *>(node);
      const size_t n = inner->getCount();
      if (n >= BTreeInner::maxEntries) return false;
      if (inserting && n == BTreeInner::maxEntries - 1) return true;
      if (stack) {
        CX_CHECK(stack->depth < stack->levels.size());
        stack->levels[stack->depth++] = path;
      }
      parent = inner;
      versionParent = versionNode;
      pos = inner->lowerBound(key, n, restart);
      if (restart) return false;
      const auto off = inner->children_[pos].AtomicLoadOffset(relaxed);
      inner->checkOrRestart(versionParent, restart);
      if (restart) return false;
      node = resolve<NodeBase>(off);
      versionNode = node->readLockOrRestart(restart);
      parent->readUnlockOrRestart(versionParent, restart);
      if (restart) return false;
    }
    return true;
  }

  bool lockLeaf(const Path &path, WriteLock &lock) const {
    if (!lock.upgrade(path.node, path.versionNode)) return false;
    if (!path.parent) return path.node == root();
    bool restart = false;
    path.parent->checkOrRestart(path.versionParent, restart);
    return !restart;
  }

 private:
  template <class Page>
  Page *allocate() {
    auto *raw = memory_.TryAllocatePage(pool);
    return raw ? new (raw) Page : nullptr;
  }

  void makeRoot(const KeyType *sep, NodeBase *left, NodeBase *right, BTreeInner *newRoot) {
    newRoot->init(NodeType::BTreeInner, 1);
    copy(newRoot->keys_, sep, 1);
    newRoot->children_[0].AtomicStore(memory_.base(), left, relaxed);
    newRoot->children_[1].AtomicStore(memory_.base(), right, relaxed);
    root_.store(offset(newRoot));
  }

  template <class Page>
  SplitResult split(const Path &path) {
    const auto &[parent, versionParent, pos, node, versionNode] = path;
    WriteLock parentLock, nodeLock, nextLock;
    if (parent && !parentLock.upgrade(parent, versionParent)) return SplitResult::kRestart;
    if (!nodeLock.upgrade(node, versionNode) || (!parent && node != root()))
      return SplitResult::kRestart;
    auto *page = static_cast<Page *>(node);
    BTreeLeaf *old_next = nullptr;
    if constexpr (std::is_same_v<Page, BTreeLeaf>) {
      old_next = lockedLink(page, page->next_);
      if (old_next && !nextLock.acquire(old_next)) return SplitResult::kRestart;
    }
    auto *right = allocate<Page>();
    if (!right) return SplitResult::kOutOfMemory;
    auto *newRoot = parent ? nullptr : allocate<BTreeInner>();
    if (!parent && !newRoot) {
      memory_.allocator.Free(pool, right, kPageSize);
      return SplitResult::kOutOfMemory;
    }
    const KeyType *sep;
    if constexpr (std::is_same_v<Page, BTreeLeaf>)
      sep = page->split(memory_.base(), right, old_next);
    else
      sep = page->split(right);
    if (parent) parent->insert(pos, sep, right, memory_.base());
    else makeRoot(sep, page, right, newRoot);
    return SplitResult::kRestart;
  }

 protected:
  enum class Action { kCommit, kRestart, kAbort };
  template <class Prepare>
  InsertResult insertImpl(const KeyType &key, Prepare &&prepare) {
    const auto sv = key.view();
    for (bool retry = false; ; retry = true) {
      if (retry) _mm_pause();
      Path path{};
      if (!descend<true>(sv, path)) continue;
      if (path.node->getType() == NodeType::BTreeInner) {
        if (split<BTreeInner>(path) == SplitResult::kOutOfMemory) return InsertResult::kOutOfMemory;
        continue;
      }
      auto *leaf = static_cast<BTreeLeaf *>(path.node);
      const size_t n = leaf->getCount();
      bool restart = false;
      const auto pos = leaf->lowerBound(sv, n, restart);
      if (restart) continue;
      const bool found = pos < n && leaf->keys_[pos].template compare<Domain>(sv, restart) == 0;
      if (restart) continue;
      if (found) {
        leaf->checkOrRestart(path.versionNode, restart);
        if (restart) continue;
        return InsertResult::kExists;
      }
      if (n == BTreeLeaf::maxEntries) {
        if (split<BTreeLeaf>(path) == SplitResult::kOutOfMemory) return InsertResult::kOutOfMemory;
        continue;
      }
      WriteLock lock, prevLock, nextLock;
      if (!lockLeaf(path, lock)) continue;
      ValueType value;
      const auto action = prepare(leaf, pos, n, prevLock, nextLock, value);
      if (action == Action::kRestart) continue;
      if (action == Action::kAbort) return InsertResult::kOutOfMemory;
      leaf->insert(pos, key, value, n);
      return InsertResult::kInserted;
    }
  }

 public:
  InsertResult insert(const KeyType &key, ValueType val) {
    return insertImpl(key, [&](BTreeLeaf *, size_t, size_t, WriteLock &, WriteLock &, ValueType &out) {
      out = val;
      return Action::kCommit;
    });
  }

  bool lookup(std::string_view key, ValueType &out) const {
    for (;;) {
      Path path{};
      if (descend<false>(key, path)) {
        bool restart = false;
        auto *leaf = static_cast<BTreeLeaf *>(path.node);
        const auto n = leaf->getCount();
        const auto pos = leaf->lowerBound(key, n, restart);
        const bool found = !restart && pos < n &&
                           leaf->keys_[pos].template compare<Domain>(key, restart) == 0;
        ValueType value;
        if (found && !restart) value = leaf->valueAt(pos);
        leaf->readUnlockOrRestart(path.versionNode, restart);
        if (!restart) {
          if (found) out = value;
          return found;
        }
      }
      _mm_pause();
    }
  }

  bool max_key(KeyType &out) const {
    for (;;) {
      bool restart = false, found = false;
      auto *node = root();
      const auto version = node->readLockOrRestart(restart);
      if (!restart && node == root()) {
        auto key = _getSubTreeMaxKey(node, version, found, restart);
        if (!restart) {
          if (found) out = key;
          return found;
        }
      }
      _mm_pause();
    }
  }

 private:
  KeyType _getSubTreeMaxKey(NodeBase *node, uint64_t version, bool &found, bool &restart) const {
    KeyType result{};
    while (node->getType() == NodeType::BTreeInner) {
      auto *inner = static_cast<BTreeInner *>(node);
      const auto n = inner->getCount();
      if (n >= BTreeInner::maxEntries) {
        restart = true;
        return result;
      }
      const auto off = inner->children_[n].AtomicLoadOffset(relaxed);
      inner->checkOrRestart(version, restart);
      if (restart) return result;
      node = resolve<NodeBase>(off);
      const auto nextVersion = node->readLockOrRestart(restart);
      inner->readUnlockOrRestart(version, restart);
      if (restart) return result;
      version = nextVersion;
    }
    auto *leaf = static_cast<BTreeLeaf *>(node);
    const auto n = leaf->getCount();
    if (n > BTreeLeaf::maxEntries) restart = true;
    else if (n) found = leaf->keys_[n - 1].template stage<Domain>(result, restart);
    leaf->readUnlockOrRestart(version, restart);
    return result;
  }

  void borrow(BTreeLeaf *left, BTreeLeaf *right, KeyType *sep, bool fromRight) {
    const size_t n = left->getCount(), m = right->getCount();
    bool restart = false;
    KeyType max{};
    const auto &newMax = fromRight ? right->keys_[0] : left->keys_[n - 2];
    if (!newMax.template stage<Domain>(max, restart)) return;
    if (fromRight) {
      copy(left->keys_ + n, right->keys_, 1);
      copy(left->values_ + n, right->values_, 1);
      left->setCount(n + 1);
      right->erase(0, m);
    } else {
      move(right->keys_ + 1, right->keys_, m);
      move(right->values_ + 1, right->values_, m);
      copy(right->keys_, left->keys_ + n - 1, 1);
      copy(right->values_, left->values_ + n - 1, 1);
      left->setCount(n - 1);
      right->setCount(m + 1);
    }
    latency_sim::FixedLatencyCopyLocalToShared(Domain, sep, &max, sizeof(max));
  }

  void borrow(BTreeInner *left, BTreeInner *right, KeyType *sep, bool fromRight) {
    const size_t n = left->getCount(), m = right->getCount();
    if (fromRight) {
      copy(left->keys_ + n, sep, 1);
      copy(left->children_ + n + 1, right->children_, 1);
      copy(sep, right->keys_, 1);
      move(right->keys_, right->keys_ + 1, m - 1);
      move(right->children_, right->children_ + 1, m);
      left->setCount(n + 1);
      right->setCount(m - 1);
    } else {
      move(right->keys_ + 1, right->keys_, m);
      move(right->children_ + 1, right->children_, m + 1);
      copy(right->keys_, sep, 1);
      copy(right->children_, left->children_ + n, 1);
      copy(sep, left->keys_ + n - 1, 1);
      left->setCount(n - 1);
      right->setCount(m + 1);
    }
  }

  template <class Page>
  bool EraseMerge(Path path, bool deleted, uint64_t &newVersion) {
    auto *parent = path.parent;
    if (!parent) return false;
    NodeBase *removed = nullptr;
    bool shrink = false;
    {
      WriteLock parentLock, leftLock, rightLock, thirdLock;
      if (!parentLock.upgrade(parent, path.versionParent)) return false;
      const size_t count = parent->getCount();
      if (!count || count >= BTreeInner::maxEntries || path.pos > count) return false;
      const size_t sep = path.pos ? path.pos - 1 : 0;
      auto *left = static_cast<Page *>(lockedLink(parent, parent->children_[sep]));
      auto *right = static_cast<Page *>(lockedLink(parent, parent->children_[sep + 1]));
      const bool fromRight = path.pos == sep;
      if (fromRight) {
        if (!leftLock.upgrade(left, path.versionNode) || !rightLock.acquire(right)) return false;
      } else {
        if (!leftLock.acquire(left) || !rightLock.upgrade(right, path.versionNode)) return false;
      }
      const size_t n = left->getCount(), m = right->getCount();
      constexpr bool leaf = std::is_same_v<Page, BTreeLeaf>;
      constexpr size_t capacity = Page::maxEntries - (leaf ? 0 : 1);
      if (n > capacity || m > capacity || !n || !m) return false;
      if ((fromRight ? n : m) >= Page::maxEntries * kMergeThreshold) return false;
      if ((fromRight ? m : n) > Page::maxEntries * kMergeThreshold ||
          n + m + (leaf ? 0 : 1) > capacity) {
        borrow(left, right, parent->keys_ + sep, fromRight);
        return false;
      }
      if (count == 1 && root() != parent) return false;
      if constexpr (leaf) {
        auto *right_next = lockedLink(right, right->next_);
        if (right_next && !thirdLock.acquire(right_next)) return false;
        left->merge(memory_.base(), right, right_next);
      } else {
        left->merge(right, parent->keys_ + sep);
      }
      parent->erase(sep, count);
      removed = right;
      shrink = count == 1;
      if (shrink) root_.store(offset(left));
      newVersion = parentLock.release();
    }
    constexpr auto kind = Domain == star::hw ? CXL_EBR::Kind::kHwccPage : CXL_EBR::Kind::kPrivPage;
    ebr_.Retire(kind, removed, kPageSize, deleted);
    if (shrink) ebr_.Retire(kind, parent, kPageSize, deleted);
    return !shrink;
  }

  void rebalance(Path path, Ancestors &stack, bool deleted) {
    uint64_t version;
    if (!EraseMerge<BTreeLeaf>(path, deleted, version)) return;
    while (stack.depth) {
      path = stack.levels[--stack.depth];
      path.versionNode = version;
      if (!path.parent || path.node->getCount() >= BTreeInner::maxEntries * kMergeThreshold ||
          !EraseMerge<BTreeInner>(path, deleted, version)) break;
    }
  }

 protected:
  template <class Prepare, class After = std::nullptr_t>
  bool removeImpl(std::string_view key, bool deleted, Prepare &&prepare, After after = nullptr) {
    for (bool retry = false; ; retry = true) {
      if (retry) _mm_pause();
      Path path{};
      Ancestors stack;
      if (!descend<false>(key, path, &stack)) continue;
      auto *leaf = static_cast<BTreeLeaf *>(path.node);
      const size_t n = leaf->getCount();
      bool restart = false;
      const auto pos = leaf->lowerBound(key, n, restart);
      if (restart) continue;
      const bool found = pos < n && leaf->keys_[pos].template compare<Domain>(key, restart) == 0;
      leaf->checkOrRestart(path.versionNode, restart);
      if (restart) continue;
      if (!found) return false;
      if (n == 1 && path.parent) {
        uint64_t version;
        bool adjusted = false;
        for (size_t i = 1; i < stack.depth; ++i) {
          auto &ancestor = stack.levels[i];
          if (ancestor.node->getCount() == 1) {
            EraseMerge<BTreeInner>(ancestor, deleted, version);
            adjusted = true;
            break;
          }
        }
        if (!adjusted) rebalance(path, stack, deleted);
        continue;
      }
      {
        WriteLock lock, prevLock, nextLock;
        if (!lockLeaf(path, lock)) continue;
        const auto action = prepare(leaf, pos, n, prevLock, nextLock);
        if (action == Action::kRestart) continue;
        if (action == Action::kAbort) return false;
        leaf->erase(pos, n);
        if constexpr (!std::is_same_v<After, std::nullptr_t>) after();
        path.versionNode = lock.release();
      }
      if (path.parent && n - 1 < BTreeLeaf::maxEntries * kMergeThreshold)
        rebalance(path, stack, deleted);
      return true;
    }
  }

 public:
  bool remove(std::string_view key, bool deleted = false) {
    return removeImpl(key, deleted, [](BTreeLeaf *, size_t, size_t, WriteLock &, WriteLock &) {
      return Action::kCommit;
    });
  }

  template <class Inspect, class Emit>
  size_t scanOCC(std::string_view lowKey, bool strict_gt, std::string_view end, uint64_t limit,
                 ScanBuffer &buffer, Inspect &&inspect, Emit &&emit) const {
    KeyType last{};
    size_t delivered = 0;
    BTreeLeaf *previous = nullptr;
    uint64_t previousVersion = 0, nextOffset = 0;
    while (delivered < limit) {
      bool restart = false;
      BTreeLeaf *leaf;
      uint64_t versionNode;
      if (!previous) {
        Path path{};
        if (!descend<false>(lowKey, path)) {
          _mm_pause();
          continue;
        }
        leaf = static_cast<BTreeLeaf *>(path.node);
        versionNode = path.versionNode;
      } else {
        leaf = resolve<BTreeLeaf>(nextOffset);
        versionNode = leaf->readLockOrRestart(restart);
        previous->checkOrRestart(previousVersion, restart);
        if (restart) {
          previous = nullptr;
          _mm_pause();
          continue;
        }
      }
      const size_t n = leaf->getCount();
      size_t pos = leaf->lowerBound(lowKey, n, restart);
      size_t count = 0;
      bool done = false;
      for (; !restart && pos < n && count < limit - delivered; ++pos) {
        auto &entry = buffer[count];
        if (!leaf->keys_[pos].template stage<Domain>(entry.key, restart)) break;
        if (strict_gt && entry.key.view() == lowKey) continue;
        if (!end.empty() && entry.key.view() >= end) {
          done = true;
          break;
        }
        entry.value = leaf->valueAt(pos);
        ++count;
      }
      const auto next = done || restart || count == limit - delivered
                            ? 0 : leaf->next_.AtomicLoadOffset(relaxed);
      leaf->checkOrRestart(versionNode, restart);
      for (size_t i = 0; i < count && !restart; ++i) {
        if (!inspect(buffer[i].key.view(), buffer[i].value, i)) restart = true;
      }
      if (previous) {
        if (previous->next_.AtomicLoadOffset(relaxed) != nextOffset) restart = true;
        previous->checkOrRestart(previousVersion, restart);
      }
      leaf->checkOrRestart(versionNode, restart);
      if (restart) {
        previous = nullptr;
        _mm_pause();
        continue;
      }
      for (size_t i = 0; i < count; ++i) {
        if (!emit(buffer[i].key.view(), buffer[i].value, i)) return delivered;
        ++delivered;
      }
      if (!next) break;
      if (count) {
        last = buffer[count - 1].key;
        lowKey = last.view();
        strict_gt = true;
      }
      previous = leaf;
      previousVersion = versionNode;
      nextOffset = next;
    }
    return delivered;
  }

  template <class Processor>
  size_t scanOCC(std::string_view lowKey, bool strict_gt, std::string_view end, uint64_t limit,
                 ScanBuffer &buffer, Processor &&processor) const {
    return scanOCC(lowKey, strict_gt, end, limit, buffer,
        [&](auto key, auto value, size_t i) { return processor.inspect(key, value, i); },
        [&](auto key, auto value, size_t i) { return processor.emit(key, value, i); });
  }

 private:
  CXLMemory &memory_;
  CXL_EBR &ebr_;
  star::HwScalar &root_;
};

template <class Key, class Value, MemoryDomain Domain = star::hw>
using BPlusTree = BPlusTreeStorage<Key, Value, TreePool<Domain>()>;
}
