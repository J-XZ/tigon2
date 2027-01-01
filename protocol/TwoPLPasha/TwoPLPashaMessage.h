#pragma once

#include "protocol/TwoPLPasha/TwoPLPashaHelper.h"

namespace star {
enum class TwoPLPashaMessage : uint8_t {
  DATA_MIGRATION_REQUEST, DATA_MIGRATION_RESPONSE,
  DATA_MIGRATION_REQUEST_FOR_SCAN, DATA_MIGRATION_RESPONSE_FOR_SCAN,
  REMOTE_UPSERT_REQUEST, REMOTE_UPSERT_RESPONSE,
  REMOTE_DELETE_REQUEST, REMOTE_DELETE_RESPONSE
};

enum class RpcStatus : uint8_t { SUCCESS, NOT_FOUND, FAIL_OOM };

struct TigonRequest {
  TwoPLPashaMessage type;
  uint8_t key_len, end_len, has_end_key, strict_gt, batch_limit, return_value;
  uint16_t value_len;
};

struct TigonResponse {
  TwoPLPashaMessage type;
  RpcStatus status;
  uint8_t key_exists, migrated, delivered_first, migrated_count, has_more_in_partition;
  uint8_t existed, committed, first_key_len;
  uint16_t value_len;
};

template <class Header>
struct RpcPacket {
  Header header;
  char data[UINT16_MAX + 64];
  std::string_view key(size_t n) const { return {data, n}; }
  std::string_view value(size_t start) const { return {data + start, header.value_len}; }
  size_t size(size_t keys, size_t limit) const {
    auto n = sizeof(Header) + keys + header.value_len;
    if (n > limit || n > sizeof(*this)) throw std::invalid_argument("oversized Tigon RPC");
    return n;
  }
};

using RequestPacket = RpcPacket<TigonRequest>;
using ResponsePacket = RpcPacket<TigonResponse>;
static_assert(std::is_trivial_v<RequestPacket> && std::is_trivial_v<ResponsePacket>);
static_assert(sizeof(RequestPacket) <= MPSCRingBuffer::kMaxReqSlotBytes &&
              sizeof(ResponsePacket) <= MPSCRingBuffer::kMaxRespSlotBytes);

class TwoPLPashaMessageFactory {
 public:
  using Type = TwoPLPashaMessage;
  static void send(MPSCRingBuffer &ring, uint32_t target, uint32_t worker, Type type,
                   std::string_view key, ResponsePacket &response, std::string_view value = {},
                   std::string_view end = {}, bool strict_gt = false, uint64_t remaining = 0,
                   bool return_value = false) {
    if (key.size() > 32 || end.size() > 32 || value.size() > UINT16_MAX)
      throw std::invalid_argument("invalid Tigon RPC fields");
    RequestPacket request;
    request.header = {type, uint8_t(key.size()), uint8_t(end.size()), !end.empty(), strict_gt,
                      uint8_t(std::min<uint64_t>(remaining, 32)), return_value, uint16_t(value.size())};
    auto bytes = request.size(key.size() + end.size(), ring.MaxMessageBytes());
    auto *dst = request.data;
    for (auto part : {key, end, value}) {
      if (!part.empty()) std::memcpy(dst, part.data(), part.size());
      dst += part.size();
    }
    ring.send(target, worker, &request, bytes);
    auto n = ring.WaitResponse(worker, &response, sizeof(response));
    auto &r = response.header;
    if (n < sizeof(r) || uint8_t(r.type) != uint8_t(type) + 1 || r.first_key_len > 32 ||
        response.size(r.first_key_len, ring.MaxMessageBytes()) != n)
      throw std::runtime_error("invalid Tigon response");
  }
};

template <size_t N>
class TwoPLPashaMessageHandler {
  using Type = TwoPLPashaMessage;
  using Key = FixedBytesKey<N>;
  TwoPLPashaHelper<N> &helper_;
  std::string_view upper_;
  std::string value_;

 public:
  TwoPLPashaMessageHandler(TwoPLPashaHelper<N> &helper, std::string_view upper)
      : helper_(helper), upper_(upper) {
    value_.reserve(helper.memory.config.max_value_bytes);
  }

  size_t handle(const RequestPacket &request, size_t bytes, ResponsePacket &response, size_t limit) {
    const auto &q = request.header;
    const bool scan = q.type == Type::DATA_MIGRATION_REQUEST_FOR_SCAN;
    if (bytes < sizeof(q) || !q.key_len || q.key_len > N || q.end_len > N ||
        q.has_end_key != (q.end_len != 0) || q.value_len > helper_.memory.config.max_value_bytes ||
        (q.type != Type::REMOTE_UPSERT_REQUEST && q.value_len) ||
        (!scan && q.end_len) || (scan && (!q.batch_limit || q.batch_limit > 32)) ||
        bytes != request.size(q.key_len + q.end_len, limit))
      throw std::invalid_argument("invalid Tigon request");
    auto key = request.key(q.key_len);
    auto &r = response.header;
    r = {};
    r.type = static_cast<Type>(uint8_t(q.type) + 1);
    value_.clear();
    switch (q.type) {
      case Type::DATA_MIGRATION_REQUEST:
        data_migration_request_handler(key, q.return_value, r);
        break;
      case Type::DATA_MIGRATION_REQUEST_FOR_SCAN: {
        std::string_view end(request.data + q.key_len, q.end_len);
        if (!upper_.empty() && (end.empty() || upper_ < end)) end = upper_;
        data_migration_request_for_scan_handler(key, end, q, response);
        break;
      }
      case Type::REMOTE_UPSERT_REQUEST:
        remote_upsert_request_handler(key, request.value(q.key_len), r);
        break;
      case Type::REMOTE_DELETE_REQUEST:
        r.existed = helper_.delete_and_update_next_key_info(key);
        break;
      default: throw std::invalid_argument("unknown Tigon RPC");
    }
    r.value_len = value_.size();
    auto n = response.size(r.first_key_len, limit);
    if (!value_.empty()) std::memcpy(response.data + r.first_key_len, value_.data(), value_.size());
    return n;
  }

 private:
  static RpcStatus status(MigrationStatus m) {
    if (m == MigrationStatus::kOk) return RpcStatus::SUCCESS;
    return m == MigrationStatus::kNotFound ? RpcStatus::NOT_FOUND : RpcStatus::FAIL_OOM;
  }

  void data_migration_request_handler(std::string_view key, bool direct, TigonResponse &r) {
    r.status = status(helper_.move_row_in(key));
    r.key_exists = r.status != RpcStatus::NOT_FOUND;
    r.migrated = r.status == RpcStatus::SUCCESS;
    if (r.key_exists && (direct || !r.migrated)) {
      RowAccessStatus result;
      do {
        result = helper_.local_get(key, &value_);
      } while (result == RowAccessStatus::kRetry);
      r.delivered_first = r.key_exists = result == RowAccessStatus::kOk;
      if (!r.key_exists) r.status = RpcStatus::NOT_FOUND;
    }
  }

  void remote_upsert_request_handler(std::string_view key, std::string_view value, TigonResponse &r) {
    if (helper_.upsert(Key::from(key), value) != PutStatus::kOk) {
      r.status = RpcStatus::FAIL_OOM;
      return;
    }
    r.committed = 1;
    r.status = status(helper_.move_row_in(key));
    r.migrated = r.status == RpcStatus::SUCCESS;
  }

  void data_migration_request_for_scan_handler(std::string_view start, std::string_view end,
                                               const TigonRequest &q, ResponsePacket &response) {
    auto &r = response.header;
    std::array<Key, 32> keys;
    size_t count;
    for (;;) {
      count = 0;
      bool retry = false;
      EbrGuard guard(helper_.ebr);
      typename TableBTreeOLC<N>::ScanBuffer buffer;
      helper_.table.scanOCC(start, q.strict_gt, end, std::max<int>(2, q.batch_limit), buffer,
          [](auto, auto, size_t) { return true; },
          [&](auto key, auto v, size_t) {
            if (!count && helper_.read(helper_.resolve(v), &value_) != RowAccessStatus::kOk) {
              retry = true;
              return false;
            }
            keys[count++] = Key::from(key);
            return true;
          });
      if (!retry) break;
      _mm_pause();
    }
    if (!count) return;
    r.delivered_first = 1;
    r.first_key_len = keys[0].len;
    std::memcpy(response.data, keys[0].data, keys[0].len);
    r.has_more_in_partition = count > 1;
    for (size_t i = 0; i < std::min<size_t>(count, q.batch_limit); ++i) {
      auto result = status(helper_.move_row_in(keys[i].view()));
      if (result == RpcStatus::SUCCESS) ++r.migrated_count;
      if (result == RpcStatus::FAIL_OOM) {
        r.status = result;
        break;
      }
    }
  }
};
}
