// SecureCom synthetic test only. One endpoint per process.
#pragma once
#include <atomic>
#include <cstddef>
#include <cstdint>
#include <algorithm>
#include <array>
#include <memory>
#include <utility>
namespace sc_fixture {
using Check = bool (*)(unsigned, const uint8_t*, size_t, uint32_t, uint64_t);
inline std::atomic<Check> callback{nullptr};
using Invoke = bool (*)(unsigned, const uint8_t*, size_t, uint32_t, uint64_t,
                        bool (*)(void*), void*);
inline std::atomic<Invoke> invoke{nullptr};
inline std::atomic<uint64_t> generation{0};
inline thread_local uint64_t active = 0;

// Copy a ticket when posting the job. Never relabel an older job with
// whatever generation happens to be current when it finally runs.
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
inline bool Allowed(unsigned event, const uint8_t* data = nullptr,
                    size_t n = 0, uint32_t source = 0) {
  auto fn = callback.load();
  return fn && active && active == generation.load() &&
         fn(event, data, n, source, active);
}

// Run the synchronous call and record its return on the same endpoint.
// The action cannot escape this stack frame.
template<class Action>
bool Perform(unsigned event, const uint8_t* data, size_t n, uint32_t source, Action action) {
  auto fn = invoke.load();
  return fn && active && active == generation.load() &&
         fn(event, data, n, source, active,
            [](void* p) { return (*static_cast<Action*>(p))(); }, &action);
}

// Capture ownership at post time. In one dedicated trial per site, suspend
// the actual move-only job at dispatch. The next live endpoint retries the
// same guarded job on that queue type. Never call a stale RTC object's body.
template <unsigned Site, class Job>
auto Queued(Job body) {
  struct Task {
    Ticket ticket;
    Job action;
    bool run() {
      Scope original(ticket);
      if (!original.current()) return false;
      action();
      return true;
    }
  };
  struct Pending {
    std::atomic_flag busy = ATOMIC_FLAG_INIT;
    Task* job = nullptr;
  };
  return [task = Task{Ticket{}, std::move(body)}]() mutable {
    static Pending slot;
    Scope executing(task.ticket);
    if (!executing.current()) return;
    if (Allowed(30) && !slot.busy.test_and_set()) {
      struct Release {
        std::atomic_flag& flag;
        ~Release() { flag.clear(); }
      } release{slot.busy};
      if (slot.job && slot.job->ticket.id != active) {
        std::unique_ptr<Task> old(std::exchange(slot.job, nullptr));
        const bool ran = old->run();
        Allowed(ran ? 11 : 51, nullptr, 0, Site);
      }
      if (!slot.job && Allowed(50, nullptr, 0, Site)) {
        slot.job = new Task(std::move(task));
        return;
      }
    }
    task.run();
  };
}

// A one-entry test queue per site. Hold an actual synthetic buffer and its
// original ticket, without retaining a pointer to a dismantled RTC object.
// Run it on the next generation's corresponding live callback thread.
template <unsigned Site>
void Hold(unsigned event, const void* data, size_t size, uint32_t source = 0) {
  if (!size || !Allowed(30)) return;
  struct Pending {
    std::atomic_flag busy = ATOMIC_FLAG_INIT;
    Ticket ticket{0};
    uint32_t source = 0;
    std::array<uint8_t,4096> bytes{};
    size_t length = 0;
  };
  static Pending job;
  if (size > job.bytes.size()) {
    Allowed(11);
    return;
  }
  if (job.busy.test_and_set()) return;
  struct Release {
    std::atomic_flag& flag;
    ~Release() { flag.clear(); }
  } release{job.busy};
  if (job.ticket.id == active) return;
  if (job.ticket.id) {
    bool stale;
    {
      Scope restore(job.ticket);
      stale = !restore.current() &&
              !Allowed(event, job.bytes.data(), job.length, job.source);
    }
    Allowed(stale ? 31 : 11, nullptr, 0, Site);
  }
  job.ticket = Ticket{};
  job.source = source;
  const auto* first = static_cast<const uint8_t*>(data);
  job.length = size;
  std::copy_n(first, size, job.bytes.begin());
}
}  // namespace sc_fixture
