// Private ABI for the protected-only WebRTC build. One owner per process.
// No PCM, key material, packet mutation, logging, or controllable delay here.
#pragma once
#include <atomic>
#include <cstddef>
#include <cstdint>
#include <utility>

namespace sc_media {
enum Event : unsigned {
  kCapture = 1, kPlayout, kEncoder, kDecoder, kFault, kSend, kInsert, kBindSender, kBindReceiver,
  kEncoded, kEncodedDrop, kSubmitted
};
// The framework and application may use different libc++ ABIs. Pass
// synchronous borrowed byte buffers and scalars only. Neither side frees
// allocations or receives a C++ library object from the other.
inline constexpr size_t kMaxAudio = 1000;
inline constexpr size_t kMaxOverhead = 33;
using Prepare = bool (*)(uint64_t, const void*, const void*, const uint8_t*, size_t);
using Transform = size_t (*)(uint64_t, bool, uint32_t, const uint8_t*, size_t,
                             uint8_t*, size_t);
using Check = bool (*)(Event, uint64_t, const void*, uint32_t);
using Invoke = bool (*)(Event, uint64_t, const uint8_t*, size_t, uint32_t,
                        bool (*)(void*), void*);
inline std::atomic<Check> check{nullptr};
inline std::atomic<Invoke> invoke{nullptr};
inline std::atomic<uint64_t> generation{0};
inline thread_local uint64_t active = 0;
struct Ticket {
  uint64_t id = active ? active : generation.load();
};
struct Scope {
  const uint64_t previous = active;
  explicit Scope(Ticket ticket = {}) { active = ticket.id; }
  ~Scope() { active = previous; }
  Scope(const Scope&) = delete;
  Scope& operator=(const Scope&) = delete;
  bool current() const { return active && active == generation.load(); }
};
inline bool Allowed(Event event, const void* endpoint = nullptr,
                    uint32_t ssrc = 0) {
  auto fn = check.load();
  return fn && active && active == generation.load() &&
         fn(event, active, endpoint, ssrc);
}

// Run the handed-off action synchronously, with revocation and drain tracked
// by the same owner. Only sealed RTP payloads cross this boundary.
template <class Action>
bool Perform(Event event, const uint8_t* data, size_t n, uint32_t source,
             Action action) {
  auto fn = invoke.load();
  return fn && active && active == generation.load() &&
         fn(event, active, data, n, source,
            [](void* p) { return (*static_cast<Action*>(p))(); }, &action);
}

// A completed encoder output owns one pending delivery. A stale generation,
// skipped SafeTask or destroyed queue closes that delivery as a drop. This
// record contains no frame bytes and can never grant access to a new owner.
class EncodedWork {
  uint64_t ticket_ = 0;

  void Finish(Event event) {
    auto ticket = std::exchange(ticket_, 0);
    if (ticket) check.load()(event, ticket, nullptr, 0);
  }

 public:
  EncodedWork() {
    auto fn = check.load();
    if (fn && active && fn(kEncoded, active, nullptr, 0)) ticket_ = active;
  }
  EncodedWork(const EncodedWork&) = delete;
  EncodedWork(EncodedWork&& other) noexcept
      : ticket_(std::exchange(other.ticket_, 0)) {}
  explicit operator bool() const { return ticket_ != 0; }
  void Submitted() { Finish(kSubmitted); }
  ~EncodedWork() { Finish(kEncodedDrop); }
};

template <class Job>
auto Queued(Job body) {
  return [ticket = Ticket{}, job = std::move(body)]() mutable {
    Scope executing(ticket);
    if (executing.current()) job();
  };
}
}  // namespace sc_media
