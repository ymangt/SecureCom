#pragma once
#include <openssl/crypto.h>
#include <sframe/sframe.h>
#include <algorithm>
#include <array>
#include <atomic>
#include <cstdint>
#include <cstring>
#include <memory>
#include <mutex>
#include <optional>
#include <span>
#include <thread>

// Each owner has exactly one encoder and one decoder. The only retained
// packets are recent, already sealed bytes for validation after the pacer.
namespace protected_audio {
using Bytes = std::span<const uint8_t>;
using Output = std::span<uint8_t>;
using Clock = uint64_t (*)();
constexpr uint64_t kSecond = 1'000'000'000;
constexpr size_t kMaxOpus = 1000;
constexpr size_t kMaxWire = kMaxOpus + sc_sframe::Context::max_overhead;
constexpr uint64_t kFrames = 1u << 20;
constexpr uint64_t kBytes = 1u << 30;
// The packet cap reaches its limit first even at maximum Opus size.
static_assert((kMaxOpus+20)*kFrames<kBytes);
constexpr bool withinBytes(uint64_t used, size_t next, uint64_t limit=kBytes) {
    return next<=limit && used<=limit-next;
}
constexpr uint64_t kLease = 35 * kSecond;
constexpr uint64_t kLifetime = 2 * 3600 * kSecond;

enum class Phase { parked, installed, probes, settling, frozen, committed, released, retired };
enum class Reason { none, stopped, expired, stalled, binding, integrity, limit, internal, late };
struct Counts {
    uint64_t encoded=0, submitted=0, discarded=0;
    uint64_t sealed=0, sent=0, repeats=0, received=0, probes=0;
    uint64_t ignored=0, replay=0, blank=0, delivered=0, inserted=0;
    Reason reason=Reason::none;
};

// Process lifetime, like WebRTC's audio device. Its real-time callbacks must
// never take the registry/key lock, retain a shared_ptr, or destroy keys.
// The writer is serialized by the gate. stop() may independently advance the
// revocation floor. A concurrent publication cannot revive a revoked owner.
class RealtimeFence final {
    static_assert(std::atomic<uint64_t>::is_always_lock_free);
    std::atomic<uint64_t> active{0}, retired{0}, end{0}, progress{0}, playout{0};
public:
    void revoke(uint64_t ticket) noexcept {
        const auto owner=ticket>>3;
        auto previous=retired.load();
        while (previous<owner && !retired.compare_exchange_weak(previous,owner)) {}
    }
    void publish(uint64_t ticket, uint64_t deadline, uint64_t until, bool render) noexcept {
        if (!ticket || (ticket>>3)<=retired.load()) return;
        end=deadline;
        progress=until;
        playout=render ? ticket : 0;
        active=ticket;
    }
    bool allows(uint64_t ticket, bool rendering, uint64_t now) const noexcept {
        return ticket && ticket==active.load() && now<end.load() && now<progress.load() &&
               (!rendering || playout.load()==ticket) && ticket==active.load() &&
               (ticket>>3)>retired.load();
    }
};

class Gate final {
    struct Packet {
        uint64_t counter=0;
        size_t length=0;
        bool sent=false;
        std::array<uint8_t,kMaxWire> bytes{};
    };
    struct Keys {
        sc_sframe::Context outgoing{sc_sframe::CipherSuite::AES_GCM_256_SHA512};
        sc_sframe::Context incoming{sc_sframe::CipherSuite::AES_GCM_256_SHA512};
    };
    std::mutex lock;
    std::atomic<bool> closing{false}, pausing{false};
    Phase phase=Phase::parked;
    const unsigned local, peer;
    const Clock clock;
    RealtimeFence* const realtime;
    std::atomic<uint64_t> ticket{0};
    uint64_t deadline, limit, lastProgress=0, pauseUntil=0, probeUntil=0;
    uint64_t duplexSince=0, duplexSent=0, duplexInserted=0;
    bool joinedPause=false;
    std::unique_ptr<Keys> keys;
    std::optional<uint64_t> highest;
    // The pinned receive worker calls NetEq synchronously after decrypting.
    // One successful open authorizes one insert on that same worker, until
    // the next receive attempt. No PCM, payload pointer or key escapes.
    std::optional<std::thread::id> awaitingInsert;
    uint64_t firstLive=0;
    uint64_t sentBytes=0, receivedBytes=0, attempts=0;
    size_t inFlight=0, queued=0;
    uint32_t sender=0, receiver=0;
    const void* encoder=nullptr;
    const void* decoder=nullptr;
    std::array<uint8_t,208> silence{0xf8,0xff,0xfe};
    size_t blankLength=0;
    std::array<Packet,64> packets{};
    Counts counts;

    uint64_t progressLimit() const {
        return std::min(lastProgress+(counts.inserted ? 2 : 4)*kSecond,
                        duplexSince+(duplexInserted ? 2 : 4)*kSecond);
    }
    void refresh() {
        if (realtime && phase==Phase::released && !pausing)
            realtime->publish(ticket,std::min(deadline,limit),
                              progressLimit(),counts.inserted!=0);
    }

    // All state including the key destructor is serialized. The atomic
    // revocation bit is visible before a closer waits for this lock.
    bool retire(Reason reason) {
        closing=true;
        if (realtime) realtime->revoke(ticket);
        if (phase!=Phase::retired) {
            phase=Phase::retired;
            counts.reason=reason;
            awaitingInsert.reset();
            keys.reset();
            OPENSSL_cleanse(packets.data(),sizeof(packets));
        } else if (reason==Reason::late || (counts.reason==Reason::stopped && reason!=Reason::stopped)) {
            counts.reason=reason;
        }
        return false;
    }
    bool valid() {
        if (closing) return retire(Reason::stopped);
        const auto now=clock();
        if (now>=deadline || now>=limit || (pauseUntil && now>=pauseUntil) ||
            (probeUntil && now>=probeUntil)) return retire(Reason::expired);
        if (phase==Phase::released &&
            (now<lastProgress || now<duplexSince || now>=progressLimit()))
            return retire(Reason::stalled);
        return true;
    }
    bool current() { return valid() && !pausing; }
    bool step(Phase from, Phase to) {
        if (!current()) return false;
        if (phase!=from) return retire(Reason::binding);
        phase=to;
        return true;
    }
    bool probesReady() const { return counts.sent>=2 && counts.probes>=2; }
    bool settled() const {
        return phase==Phase::settling && counts.sealed==counts.sent && !queued && !inFlight;
    }
    bool source(uint32_t& prior, uint32_t value) {
        if (!value || (prior && prior!=value)) return retire(Reason::binding);
        prior=value;
        return true;
    }
    // No lock is held across a WebRTC call. Retirement refuses all new
    // admissions, and a replacement must wait until drained() returns true.
    template<class Action>
    bool perform(std::unique_lock<std::mutex>& guard, Action action, bool insert, bool repeat) {
        ++inFlight;
        guard.unlock();
        bool ok=false;
        const bool entered=!closing && !pausing;
        try { if (entered) ok=action(); }
        catch (...) { guard.lock(); --inFlight; return retire(Reason::internal); }
        guard.lock();
        --inFlight;
        // Completion may overlap a voluntary pause. A hard stop, loss of
        // authority or deadline always takes precedence over the pause.
        if (!valid()) return ok ? retire(Reason::late) : false;
        if (!entered) return false;
        if (!ok) return retire(Reason::internal);
        if (insert) {
            ++counts.inserted;
            lastProgress=clock();
            refresh();
        } else if (repeat) ++counts.repeats;
        else ++counts.sent;
        return true;
    }

public:
    Gate(Bytes tx, Bytes rx, unsigned slot, uint64_t end, Clock now, RealtimeFence* fence=nullptr)
        : local(slot), peer(3-slot), clock(now), realtime(fence), deadline(end), limit(0) {
        if (!clock || (slot!=1 && slot!=2) || tx.size()!=32 || rx.size()!=32 ||
            !CRYPTO_memcmp(tx.data(),rx.data(),32)) { retire(Reason::binding); return; }
        const auto start=clock();
        limit=start+kLifetime;
        if (end<=start || end-start>kLease || limit<start) { retire(Reason::expired); return; }
        keys=std::make_unique<Keys>();
        if (!keys->outgoing.add_key(local,sc_sframe::KeyUsage::protect,tx).is_ok() ||
            !keys->incoming.add_key(peer,sc_sframe::KeyUsage::unprotect,rx).is_ok())
            retire(Reason::internal);
    }
    Gate(const Gate&)=delete;
    Gate& operator=(const Gate&)=delete;
    ~Gate() { stop(); }
    void stop(Reason reason=Reason::stopped) {
        closing=true;
        if (realtime) realtime->revoke(ticket);
        std::lock_guard guard(lock);
        retire(reason);
    }
    // Voluntary pause is one-way. Revoke capture, playout and packet
    // admission before joining already executing handoffs. Never wait on
    // an RTC worker under this lock. Hard stop remains immediate.
    bool beginPause() {
        if (!clock || closing) return false;
        const uint64_t start=clock();
        if (pausing.exchange(true)) return false;
        if (realtime) realtime->revoke(ticket);
        std::lock_guard guard(lock);
        pauseUntil=start+kSecond/10;
        if (pauseUntil<=start) return retire(Reason::expired);
        if (!valid() || phase!=Phase::released) return retire(Reason::binding);
        awaitingInsert.reset();
        keys.reset();
        OPENSSL_cleanse(packets.data(),sizeof(packets));
        return true;
    }
    bool finishPause() {
        std::lock_guard guard(lock);
        if (joinedPause) return counts.reason==Reason::stopped;
        if (!pausing || !pauseUntil || !valid() || inFlight) return false;
        joinedPause=true;
        retire(Reason::stopped);
        return true;
    }
    void invalidate() {
        // Normal teardown of a stopped SDK owner also issues detach callbacks.
        if (!closing.exchange(true)) stop(Reason::binding);
    }
    bool setTicket(uint64_t next) {
        std::lock_guard guard(lock);
        if (!current()) return false;
        if (!(next>>3) || (ticket && ((next>>3)!=(ticket>>3) || next!=ticket+1)))
            return retire(Reason::binding);
        ticket=next;
        return true;
    }
    // Encoded work is admitted on the encoder queue, then moved once into
    // a worker task. A rejected, skipped or cancelled task is a counted drop.
    bool beginEncoded(uint64_t entered) {
        std::lock_guard guard(lock);
        ++counts.encoded;
        if (!current() || phase==Phase::settling || !entered || entered!=ticket) {
            ++counts.discarded;
            return false;
        }
        ++queued;
        return true;
    }
    bool finishEncoded(uint64_t entered, bool submitted) {
        std::lock_guard guard(lock);
        if (!queued || !entered || (entered>>3)!=(ticket>>3)) return retire(Reason::binding);
        --queued;
        if (submitted) {
            if (++counts.submitted>counts.sealed) return retire(Reason::binding);
        } else {
            ++counts.discarded;
        }
        return true;
    }
    bool drained() {
        std::lock_guard guard(lock);
        return phase==Phase::retired && !queued && !inFlight;
    }
    bool safeToPark() {
        std::lock_guard guard(lock);
        return phase==Phase::retired && !queued && !inFlight && counts.reason==Reason::stopped &&
               (!pausing || joinedPause);
    }
    Counts snapshot() {
        std::lock_guard guard(lock);
        current();
        return counts;
    }
    bool shorten(uint64_t end) {
        std::lock_guard guard(lock);
        if (!current()) return false;
        deadline=std::min(deadline,end);
        if (!current()) return false;
        refresh();
        return true;
    }
    bool renew(uint64_t end) {
        std::lock_guard guard(lock);
        if (!current()) return false;
        const auto now=clock();
        if (now>=deadline || end<=now || end-now>kLease) return retire(Reason::expired);
        deadline=phase==Phase::released ? end : std::min(deadline,end);
        refresh();
        return true;
    }
    bool attach(const void* tx, const void* rx, Bytes trailer) {
        std::lock_guard guard(lock);
        if (!tx || !rx || tx==rx || trailer.empty() || trailer.size()>128)
            return retire(Reason::binding);
        if (!step(Phase::parked, Phase::installed)) return false;
        encoder=tx;
        decoder=rx;
        std::copy(trailer.begin(),trailer.end(),silence.begin()+80);
        blankLength=80+trailer.size();
        return true;
    }
    bool bind(bool sending, const void* instance, uint32_t ssrc) {
        std::lock_guard guard(lock);
        if (!current()) return false;
        if (phase!=Phase::installed || !instance || instance!=(sending ? encoder : decoder) ||
            (sending ? sender : receiver)) return retire(Reason::binding);
        return source(sending ? sender : receiver,ssrc);
    }
    bool bound() {
        std::lock_guard guard(lock);
        return current() && sender && receiver;
    }
    bool endpoint(bool sending, const void* instance, uint32_t ssrc) {
        std::lock_guard guard(lock);
        if (!current()) return false;
        if (!instance || instance!=(sending ? encoder : decoder) || !ssrc ||
            ssrc!=(sending ? sender : receiver)) return retire(Reason::binding);
        return true;
    }
    bool arm() {
        std::lock_guard guard(lock);
        if (!sender || !receiver) return retire(Reason::binding);
        return step(Phase::installed,Phase::probes);
    }
    bool ready() {
        std::lock_guard guard(lock);
        return current() && phase==Phase::probes && probesReady();
    }
    // Keep the same worker ticket while the last probes cross the pacer.
    // Never advance ACTIVE past a submitted probe without a send receipt.
    bool beginProbeDrain() {
        std::lock_guard guard(lock);
        if (!probesReady() || !step(Phase::probes,Phase::settling)) return retire(Reason::binding);
        const auto start=clock();
        probeUntil=start+kSecond/10;
        return probeUntil>start || retire(Reason::expired);
    }
    bool probesDrained() {
        std::lock_guard guard(lock);
        return current() && settled();
    }
    std::optional<uint64_t> freeze() {
        std::lock_guard guard(lock);
        if (!settled() || !step(Phase::settling,Phase::frozen)) {
            retire(Reason::binding);
            return {};
        }
        // A delayed pacer task or retry can acquire a new scope. Refuse its
        // old probe even if the ring still contains the exact sealed bytes.
        probeUntil=0;
        firstLive=counts.sealed;
        return firstLive-1;
    }
    bool commit(uint64_t lastProbe) {
        std::lock_guard guard(lock);
        if (!highest || lastProbe<*highest || lastProbe>=kFrames-1) return retire(Reason::binding);
        if (!step(Phase::frozen,Phase::committed)) return false;
        highest=lastProbe;
        return true;
    }
    bool release() {
        std::lock_guard guard(lock);
        if (!step(Phase::committed,Phase::released)) return false;
        lastProgress=clock();
        duplexSince=lastProgress;
        duplexSent=counts.sent;
        if (realtime && (!ticket || (ticket&7)!=3)) return retire(Reason::binding);
        refresh();
        return current();
    }
    // Sample start, never completion, anchors the independent duplex fence.
    // Insertion alone cannot advance it. Never accept a stale or duplicated
    // observation, even if the control executor wakes after the deadline.
    bool confirmDuplex(uint64_t since, uint64_t sent, uint64_t inserted) {
        std::lock_guard guard(lock);
        if (!current()) return false;
        const auto now=clock();
        if (now>=deadline || now>=limit) return retire(Reason::expired);
        if (now>=progressLimit()) return retire(Reason::stalled);
        if (phase!=Phase::released || since<duplexSince || (duplexInserted && since==duplexSince) ||
            since>now || now-since>=kSecond || sent<=duplexSent || sent>counts.sent ||
            inserted<=duplexInserted || inserted>counts.inserted) return retire(Reason::binding);
        duplexSince=since;
        duplexSent=sent;
        duplexInserted=inserted;
        refresh();
        return current();
    }
    bool capture() {
        std::lock_guard guard(lock);
        return current() && phase==Phase::released;
    }
    bool render() {
        std::lock_guard guard(lock);
        return current() && phase==Phase::released && counts.inserted;
    }

    static std::optional<uint64_t> counter(Bytes wire, unsigned id) {
        if (wire.size()<18 || wire.size()>kMaxWire || (wire[0]>>4)!=id) return {};
        if (!(wire[0]&8)) return wire[0]&7;
        const size_t n=(wire[0]&7)+1;
        if (n>3 || wire.size()<=17+n || !wire[1] || (n==1 && wire[1]<8)) return {};
        uint64_t ctr=0;
        for (auto b:wire.subspan(1,n)) ctr=ctr*256+b;
        if (ctr>=kFrames) return {};
        return ctr;
    }
    size_t seal(uint32_t ssrc, Bytes opus, Output out, uint64_t entered=0) {
        std::lock_guard guard(lock);
        if (entered!=ticket) return 0;
        if (!current() || (phase!=Phase::probes && phase!=Phase::released)) return 0;
        if (!source(sender,ssrc) || opus.empty() || opus.size()>kMaxOpus ||
            out.size()<opus.size()+sc_sframe::Context::max_overhead) return retire(Reason::binding);
        if (counts.sealed>=kFrames || !withinBytes(sentBytes,opus.size()+20)) return retire(Reason::limit);
        auto result=keys->outgoing.protect(local,out,opus,{});
        if (!result.is_ok()) return retire(Reason::internal);
        const auto n=result.value().size();
        if (n>out.size() || n>kMaxWire || counter(out.first(n),local)!=counts.sealed)
            return retire(Reason::internal);
        if (!current()) return 0;
        auto& packet=packets[counts.sealed%packets.size()];
        packet.counter=counts.sealed++;
        packet.length=n;
        packet.sent=false;
        std::copy_n(out.begin(),n,packet.bytes.begin());
        sentBytes+=n;
        return n;
    }
    template<class Action>
    bool send(Bytes wire, uint32_t ssrc, Action action) {
        std::unique_lock guard(lock);
        if (!current() || wire.empty()) return false;
        auto ctr=counter(wire,local);
        if (!ctr || !sender || sender!=ssrc) return retire(Reason::binding);
        if (*ctr<firstLive) return false;
        auto& packet=packets[*ctr%packets.size()];
        if (packet.counter!=*ctr && *ctr<counts.sealed) return false; // aged out
        if (packet.counter!=*ctr || wire.size()!=packet.length ||
            CRYPTO_memcmp(wire.data(),packet.bytes.data(),wire.size())) return retire(Reason::binding);
        bool repeat=packet.sent;
        if (repeat && phase==Phase::settling) return false;
        packet.sent=true;
        return perform(guard,action,false,repeat);
    }
    size_t open(Bytes wire, Output out, uint64_t entered=0) {
        std::lock_guard guard(lock);
        if (entered!=ticket) return 0;
        awaitingInsert.reset();
        if (!current() || phase==Phase::parked || phase==Phase::installed || wire.empty()) return 0;
        if (wire.size()==blankLength && !memcmp(wire.data(),silence.data(),blankLength)) {
            ++counts.blank;
            return 0;
        }
        ++counts.received;
        const auto ctr=counter(wire,peer);
        if (!ctr) return retire(Reason::integrity);
        if (attempts>=kFrames || !withinBytes(receivedBytes,wire.size())) return retire(Reason::limit);
        ++attempts;
        receivedBytes+=wire.size();
        // EVP may have written tentative bytes before checking the tag.
        struct Scratch {
            uint8_t data[kMaxWire]{};
            ~Scratch() { OPENSSL_cleanse(data,sizeof(data)); }
        } scratch;
        auto result=keys->incoming.unprotect(scratch.data,wire,{});
        if (!result.is_ok()) return retire(Reason::integrity);
        const auto n=result.value().size();
        if (!n || n>kMaxOpus || n>out.size()) return retire(Reason::integrity);
        if (!current()) return 0;
        if (highest && *ctr<=*highest) { ++counts.replay; return 0; }
        highest=*ctr;
        if (phase==Phase::committed) { ++counts.ignored; return 0; }
        if (phase!=Phase::released) { ++counts.probes; return 0; }
        std::memcpy(out.data(),scratch.data,n);
        awaitingInsert=std::this_thread::get_id();
        ++counts.delivered;
        return n;
    }
    template<class Action>
    bool insert(uint32_t ssrc, Action action) {
        std::unique_lock guard(lock);
        if (!current() || phase!=Phase::released || !source(receiver,ssrc)) return false;
        if (awaitingInsert!=std::this_thread::get_id()) return retire(Reason::binding);
        awaitingInsert.reset();
        return perform(guard,action,true,false);
    }
};
} // namespace protected_audio
