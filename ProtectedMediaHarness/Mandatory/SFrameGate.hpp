// Test executable only. Its synthetic packet ledger must never enter the app.
#pragma once
#include <algorithm>
#include <array>
#include <atomic>
#include <cstdint>
#include <cstring>
#include <deque>
#include <chrono>
#include <condition_variable>
#include <mutex>
#include <shared_mutex>
#include <optional>
#include <span>
#include <vector>
#include <openssl/crypto.h>
#include <sframe/sframe.h>
#if defined(SC_GCM_REFERENCE)
#include "../FrameBridge.h"
#include <memory>
#endif

namespace fixture {
using Bytes = std::span<const uint8_t>;
using Output = std::span<uint8_t>;
constexpr size_t kMaxOpus = 1275;
constexpr size_t kMaxWire = kMaxOpus + sframe::Context::max_overhead;
constexpr uint64_t kCounterLimit = UINT32_MAX;
enum class Stage { parked, probes, frozen, active, closed };
enum class Stop { none, requested, expired, config, auth, sender, budget, internal, stalled };
enum class Transport { normal, reorder, nack, blackout };

struct Record {
    bool outbound, probe;
    uint64_t counter, start, finish;
    std::vector<uint8_t> opus, wire;
    uint32_t passes = 0;
    bool withheld = false;
    uint64_t queuedAt = 0, pacedAt = 0;
    uint32_t senderSource=0, senderTimestamp=0;
};
// Private fixture observations. Stop closes media admission immediately.
// Network and rejection observations can continue until both peers retire.
struct Receipts {
    struct Datagram { uint32_t source; uint16_t sequence; bool dropped; };
    struct Payload { std::vector<uint8_t> wire; uint16_t sequence; bool missing=false; };
    struct Refusal { std::vector<uint8_t> wire; bool authentication; };
    std::vector<Datagram> network;
    std::vector<Payload> arrivals;
    std::vector<Refusal> refused;
    bool overflow=false;
};
struct Measurements {
    std::vector<uint8_t> capture, render, lateWire;
    uint64_t lateCounter=0;
    std::vector<uint64_t> captureTimes, renderTimes, concealedAt, concealedSamples;
    std::array<uint64_t,6> first{}, last{};
    bool sampled=false;
    uint64_t activated=0;
    bool pcm(bool sending, Bytes data, uint32_t channels, uint64_t when) {
        if (!channels || channels>2 || data.size()!=480*channels*2) return false;
        auto& stream=sending ? capture : render;
        auto& times=sending ? captureTimes : renderTimes;
        if (times.size()>=1000) return false;
        times.push_back(when);
        for (size_t i=0; i<data.size(); i+=2*channels) {
            stream.push_back(data[i]);
            stream.push_back(data[i+1]);
        }
        return true;
    }
};
struct Counts {
    uint64_t attempts = 0, sealed = 0, received = 0, opened = 0, delivered = 0;
    uint64_t probeOpens = 0, silence = 0, replay = 0, ignored = 0, blocked = 0;
    uint64_t maxSendNs = 0, maxOpenNs = 0;
    uint64_t discarded=0, transitioned=0, joinedSend=0, joinedInsert=0, drainTimeout=0;
    uint64_t encoded = 0, encoderDrops = 0, network = 0, repeats = 0, neteq = 0;
    uint64_t capture = 0, render = 0, captureMute = 0, renderMute = 0, verifiedZero = 0;
    uint64_t networkDrops = 0, decoderDrops = 0;
    uint64_t sent = 0, inserted = 0, late = 0, missingSender = 0, missingReceiver = 0;
    uint64_t oldWork = 0, postLoss = 0;
    uint64_t disrupted=0, feedback=0, parked=0, rejected=0, returned=0, blanks=0, stallMs=0;
    unsigned paused = 0, resumedClosed = 0;
    bool instrumented = false;
    Stop reason = Stop::none;
};

// The pinned implementation owns its derived key records. Wipe known live records
// before removal. This cannot promise erasure of compiler or provider temporaries.
class Context final : public sframe::Context {
public:
    Context() : sframe::Context(sframe::CipherSuite::AES_GCM_256_SHA512) {}
    void clear(uint64_t id) {
        if (!keys.contains(id)) return;
        auto& record = keys.at(id);
        OPENSSL_cleanse(record.key.data(), record.key.size());
        OPENSSL_cleanse(record.salt.data(), record.salt.size());
        remove_key(id);
    }
};

// Test-only LiveKit format control. Reject source changes, repeated times,
// backward steps and cumulative spans of half the RTP clock, including wrap.
class MediaClock {
    uint32_t source=0, last=0;
    uint64_t span=0;
public:
    bool advance(uint32_t ssrc, uint32_t timestamp) {
        if (!ssrc) return false;
        if (!source) { source=ssrc; last=timestamp; return true; }
        const uint32_t step=timestamp-last;
        if (source!=ssrc || !step || step>=0x80000000u || span+step>=0x80000000u) return false;
        span+=step;
        last=timestamp;
        return true;
    }
    // Apply a peer's final probe boundary only after validating the control
    // exchange. The isolated fixture checks that exchange against the sender.
    bool probeBoundary(Bytes iv, uint64_t ordinal, uint64_t observed) {
        if (!source || iv.size()!=12 || ordinal<observed || ordinal>=65535) return false;
        auto word=[&](size_t i) {
            uint32_t result=0;
            for (uint8_t byte : iv.subspan(i,4)) result=(result<<8)|byte;
            return result;
        };
        const auto tick=word(4);
        if (word(0)!=source || uint32_t(tick-word(8))!=ordinal) return false;
        if (ordinal==observed) return tick==last;
        return advance(source,tick);
    }
};

class Gate final {
public:
    using Clock = uint64_t (*)();
    Gate(Bytes outbound, Bytes inbound, unsigned slot, Bytes trailer, uint64_t end,
         Clock clock, uint64_t limit = kCounterLimit)
        : now(clock), deadline(end), budget(limit), tx(slot), rx(3-slot) {
        if ((slot != 1 && slot != 2) || !clock || !limit || limit > kCounterLimit ||
            outbound.size()!=32 || inbound.size()!=32 || trailer.empty() || trailer.size()>128 ||
            CRYPTO_memcmp(outbound.data(), inbound.data(), 32)==0 ||
            !sender.add_key(tx, sframe::KeyUsage::protect, {outbound.data(),32}).is_ok() ||
            !receiver.add_key(rx, sframe::KeyUsage::unprotect, {inbound.data(),32}).is_ok()) {
            retire(Stop::config);
            return;
        }
        silence.resize(80,0);
        silence[0]=0xf8; silence[1]=0xff; silence[2]=0xfe;
        silence.insert(silence.end(),trailer.begin(),trailer.end());
        records.reserve(512);
#if defined(SC_GCM_REFERENCE)
        benchTx.reset(frame_create(0,outbound.data(),tx));
        benchRx.reset(frame_create(0,inbound.data(),rx));
        if (!benchTx || !benchRx) retire(Stop::config);
#endif
    }
    ~Gate() { stop(); }
    Gate(const Gate&) = delete;
    Gate& operator=(const Gate&) = delete;

    void stop(Stop why = Stop::requested) {
        {
            std::unique_lock lock(mu);
            // Refuse new capture, render, codec and IO admissions immediately.
            // An explicit stop is synchronous. An already-issued native call
            // must return before the close fence or fail the run. Authentication
            // failure, expiry and the media watchdog never wait for this.
            stopping.store(true);
            if (why==Stop::requested && stage!=Stage::closed && pendingIO) {
                if (!joinBy) joinBy=Steady::now()+std::chrono::milliseconds(5);
                if (!wake.wait_until(lock,*joinBy,[&]{return !pendingIO || stage==Stage::closed;}))
                    timeout();
            }
            retire(why);
        }
        // No new operations can pass admission. Join any already inside
        // synchronous WebRTC calls without holding the key/ledger lock.
        std::unique_lock joined(io);
        drained.store(true);
    }
    bool isStopping() const { return stopping.load(); }
    bool isDrained() const { return drained.load(); }
    bool arm(bool installed, bool peerArmed) {
        std::lock_guard lock(mu);
        if (!current() || stage!=Stage::parked || !installed || !peerArmed) return false;
        stage=Stage::probes;
        return true;
    }
    std::optional<uint64_t> freeze() {
        std::lock_guard lock(mu);
        if (!current() || stage!=Stage::probes || c.probeOpens<2 || c.sealed<2) return {};
        stage=Stage::frozen;
        return c.sealed-1;
    }
    std::vector<uint8_t> probeIV() {
        std::lock_guard lock(mu);
#if defined(SC_GCM_REFERENCE)
        if (current() && stage==Stage::frozen) {
            for (auto it=records.rbegin(); it!=records.rend(); ++it) {
                if (it->outbound && it->probe && it->counter==c.sealed-1 && it->wire.size()>30)
                    return {it->wire.end()-14,it->wire.end()-2};
            }
        }
#endif
        return {};
    }
    bool activate(uint64_t peerLast, bool peerReady, bool grant, Bytes iv={}) {
        std::lock_guard lock(mu);
        if (!current() || stage!=Stage::frozen || !peerReady || !grant) return false;
        if (!highest || peerLast<*highest || peerLast>=budget-1) { retire(Stop::config); return false; }
#if defined(SC_GCM_REFERENCE)
        if (!inboundClock.probeBoundary(iv,peerLast,*highest)) return fail(Stop::config);
#else
        if (!iv.empty()) return fail(Stop::config);
#endif
        highest=peerLast;
        stage=Stage::active;
        return true;
    }
    bool commitReceive() {
        std::lock_guard lock(mu);
        if (!current() || stage!=Stage::active || committed) return false;
        committed=true;
        return true;
    }
    bool configure(bool measure, bool impairment, bool loseProbeTail=false,
                   Transport trial=Transport::normal, unsigned queued=0, bool trace=false) {
        std::lock_guard lock(mu);
        if (!current() || stage!=Stage::parked || (measure && !c.instrumented)) return false;
        if (queued>3 || ((queued || trial!=Transport::normal) && !c.instrumented)) return false;
        tracing=trace;
        queueSite=queued;
        transport=trial;
        measuring=measure;
        dropIncoming=impairment;
        dropProbes=loseProbeTail;
        return true;
    }
    bool releaseInput(bool simulateLoss=false) {
        std::lock_guard lock(mu);
        if (!current() || stage!=Stage::active || !committed || released || draining) return false;
        if (simulateLoss) {
            if (!c.instrumented) return false;
            withhold=c.sealed+14; // 15th post-activation frame, including retries
        }
        lastProgress=metrics.activated=now();
        released=true;
        return true;
    }
    bool drain() {
        std::lock_guard lock(mu);
        if (!current() || stage!=Stage::active || !released || draining) return false;
        draining=true;
        return true;
    }
    bool allows(bool render) {
        std::lock_guard lock(mu);
        return current() && stage==Stage::active && released && (render ? c.delivered!=0 : !draining);
    }
    // Observation must not trigger retirement. A stalled controller test
    // checks that the streaming callbacks enforced expiry without its help.
    Counts snapshot() { std::lock_guard lock(mu); return c; }
    // Optional source-built observer. The callback serves one disposable audio
    // endpoint per process. The entire bounded ledger is for synthetic data.
    bool observeBoundaries() {
        std::lock_guard lock(mu);
        if (!current() || stage!=Stage::parked || c.instrumented) return false;
        c.instrumented=true;
        return true;
    }
    template<class Action>
    bool perform(unsigned event, Bytes bytes, uint32_t source, Action action) {
        if ((event!=1 && event!=2) || stopping.load()) return false;
        std::shared_lock lease(io);
        if (!boundary(event,bytes,source,true)) return false;
        const bool success=action();
        return boundary(success ? event+6 : 11,{},0,true);
    }
    bool pauseNext(unsigned site) {
        std::lock_guard lock(mu);
        if (site==0 || site>12 || pauseSite || c.paused || !c.instrumented ||
            !current() || !released || draining || !c.inserted) return false;
        pauseSite=site;
        return true;
    }
    bool boundary(unsigned event, Bytes bytes, uint32_t ssrc, bool synchronous=false) {
        std::unique_lock lock(mu);
        if (event<=5) pauseIfRequested(lock,event);
        // Second permission check after capture or mixing, and the live
        // decoder pull. These run on the WebRTC callback itself.
        if (event==12 || event==13 || event==32)
            pauseIfRequested(lock,event==32 ? 10 : event-4);
        if (!c.instrumented) return false;
        bool live=current();
        switch (event) {
        case 1: { // Paced RTP, before SRTP. Retransmissions must match exactly.
            if (!live || bytes.empty()) { ++c.networkDrops; return false; }
            if (!source || source!=ssrc) return fail(Stop::sender);
            for (auto it=records.rbegin(); it!=records.rend(); ++it) {
                if (!it->outbound || !std::ranges::equal(it->wire,bytes)) continue;
#ifdef SC_CLEAR_CONTROL
                // Identical clear silence packets have no authenticated counter.
                if (it->passes) continue;
#endif
                pauseIfRequested(lock,11);
                if (!current()) { ++c.networkDrops; return false; }
                if (it->counter==withhold) {
                    it->withheld=true;
                    ++c.networkDrops;
                    return false;
                }
                if (synchronous) ++pendingIO;
                if (it->passes++) ++c.repeats;
                else { ++c.network; it->pacedAt=now(); }
                return true;
            }
            return fail(Stop::sender);
        }
        case 2: { // NetEq input. A probe or a second handoff has no permit.
            if (!live) { ++c.decoderDrops; return false; }
            if (!ssrc || (remoteSource && remoteSource!=ssrc)) return fail(Stop::config);
            remoteSource=ssrc;
            for (auto& r : records) {
                if (r.outbound || r.probe || r.passes) continue;
                if (!std::ranges::equal(r.opus,bytes)) break;
                pauseIfRequested(lock,12);
                if (!current()) { ++c.decoderDrops; return false; }
                if (synchronous) ++pendingIO;
                ++r.passes;
                ++c.neteq;
                return true;
            }
            return fail(Stop::auth);
        }
        case 3:
            if (live && stage==Stage::active && released && !draining) { ++c.capture; return true; }
            ++c.captureMute;
            return false;
        case 4:
            if (live && stage==Stage::active && released && c.neteq) { ++c.render; return true; }
            ++c.renderMute;
            return false;
        case 5: // Encoder queue precedes the worker queue that calls seal().
            if (!live || !canSeal()) { ++c.encoderDrops; return false; }
            if (bytes.empty() || bytes.size()>kMaxOpus || pending.size()>=64) return fail(Stop::sender);
            pending.push_back({stage,{bytes.begin(),bytes.end()},ssrc,now()});
            ++c.encoded;
            return true;
        case 33: ++c.renderMute; [[fallthrough]];
        case 6: // Read back a denied final output buffer after zeroing.
            if (bytes.empty() || !std::ranges::all_of(bytes,[](auto b){return b==0;}))
                return fail(Stop::internal);
            ++c.verifiedZero;
            return true;
        case 7: // Successful transport return, checked separately from admission.
        case 8: // Successful NetEq insertion.
            if (synchronous) {
                if (!pendingIO) return fail(Stop::internal);
                --pendingIO;
                if (joinBy && stage!=Stage::closed && Steady::now()>=*joinBy) timeout();
                if (!pendingIO && stopping.load()) wake.notify_all();
            }
            if (!live) {
                if (synchronous && joinBy && stage!=Stage::closed) {
                    if (event==7) ++c.joinedSend;
                    else ++c.joinedInsert;
                } else ++c.late;
            }
            if (event==7) ++c.sent;
            else ++c.inserted;
            return live;
        case 9: ++c.missingSender; return false;
        case 10:
            if (tracing) {
                if (receipts.arrivals.empty() || receipts.arrivals.back().missing) receipts.overflow=true;
                else receipts.arrivals.back().missing=true;
            }
            ++c.missingReceiver;
            return false;
        case 11:
            if (synchronous && pendingIO) --pendingIO;
            return fail(Stop::internal);
        case 12: case 13:
            if (!live || stage!=Stage::active || !released || (event==12 && draining)) return false;
            if (measuring && !metrics.pcm(event==12,bytes,ssrc,now())) return fail(Stop::config);
            return current();
        case 14:
            if (measuring && live && released && c.inserted && bytes.size()==sizeof(metrics.last)) {
                const auto prior=metrics.last[0];
                std::memcpy(metrics.last.data(),bytes.data(),bytes.size());
                if (metrics.sampled && prior!=metrics.last[0]) {
                    if (prior>metrics.last[0] || metrics.concealedAt.size()>=1024) return fail(Stop::internal);
                    metrics.concealedAt.push_back(now());
                    metrics.concealedSamples.push_back(metrics.last[0]-prior);
                }
                if (!metrics.sampled) { metrics.first=metrics.last; metrics.sampled=true; }
            }
            return true;
        case 40: {
            const bool discard=live && disruption(event,bytes);
            if (tracing) {
                if (bytes.size()!=12 || receipts.network.size()>=1024) receipts.overflow=true;
                else receipts.network.push_back({u32(bytes,8),u16(bytes,2),discard});
            }
            return discard;
        }
        case 43: case 44: return live && disruption(event,bytes);
        case 41:
            if (live && transport==Transport::nack && sequence) feedback(bytes);
            return false;
        case 50: // Park the actual task and retire before its body can run.
            if (!live || !queueSite || queueSite!=ssrc || c.sealed<45 || c.parked) return false;
            c.parked=ssrc;
            retire(Stop::requested);
            return true;
        case 51: // A retained task refused to call its stale RTC object.
            if (!live || !ssrc || ssrc>3 || c.rejected) return fail(Stop::internal);
            c.rejected=ssrc;
            return true;
        case 15: // After SRTP, before the normal frame decryptor. Source here is the RTP sequence.
            if (std::ranges::equal(bytes,silence)) ++c.blanks;
            else if (tracing) {
                if (bytes.size()>kMaxWire || receipts.arrivals.size()>=1024) receipts.overflow=true;
                else receipts.arrivals.push_back({{bytes.begin(),bytes.end()},uint16_t(ssrc)});
            }
            if (live && sequence && ssrc==*sequence) {
                if (transport==Transport::nack && !c.feedback) return fail(Stop::internal);
                ++c.returned;
            }
            if (live && dropProbes && c.probeOpens>=5 && !released) {
                ++c.postLoss;
                return true;
            }
            if (!live || !dropIncoming || c.delivered!=24 || c.postLoss) return false;
            ++c.postLoss;
            return true;
        case 32: return live && released && c.inserted;
        case 30: return live && released && !draining && c.delivered>=5;
        case 31:
            if (!live || ssrc>=7) return false;
            c.oldWork |= uint64_t{1} << ssrc;
            return true;
        }
        return fail(Stop::config);
    }
    std::optional<Receipts> takeReceipts() {
        std::lock_guard lock(mu);
        if (!tracing || !drained.load() || stage!=Stage::closed) return {};
        tracing=false;
        return std::move(receipts);
    }
    std::vector<Record> take() {
        std::lock_guard lock(mu);
        if (stage!=Stage::closed) return {};
        return std::move(records);
    }
    Measurements takeMeasurements() {
        std::lock_guard lock(mu);
        if (stage!=Stage::closed) return {};
        return std::move(metrics);
    }

    size_t seal(uint32_t ssrc, Bytes opus, Output wire) {
        std::unique_lock lock(mu);
        pauseIfRequested(lock,6);
        ++c.attempts;
        if (!current()) { ++c.blocked; return 0; }
        uint64_t queuedAt=0;
        [[maybe_unused]] uint32_t timestamp=0;
        if (c.instrumented) {
            if (pending.empty() || !std::ranges::equal(pending.front().opus,opus)) return fail(Stop::sender);
            const bool sameStage=pending.front().stage==stage;
            queuedAt=pending.front().when;
            timestamp=pending.front().timestamp;
            pending.front().wipe();
            pending.pop_front();
            if (!sameStage || !canSeal()) { ++c.transitioned; ++c.blocked; return 0; }
        }
        if (!canSeal()) {
            ++c.blocked; return 0;
        }
        const auto start=now();
        if (!ssrc || (source && source!=ssrc) || opus.empty() || opus.size()>kMaxOpus ||
            wire.size()<opus.size()+sframe::Context::max_overhead) return fail(Stop::sender);
        if (c.sealed>=budget || records.size()>=1024) return fail(Stop::budget);
        source=ssrc;
#if defined(SC_GCM_REFERENCE)
        // The reference IV embeds index modulo 65535. Never cross that boundary.
        if (!c.instrumented || c.sealed>=65535 || !outboundClock.advance(ssrc,timestamp)) return fail(Stop::sender);
        const int size=frame_seal(benchTx.get(),opus.data(),int(opus.size()),ssrc,timestamp,
                                  wire.data(),int(wire.size()));
        if (size<=0) return fail(Stop::sender);
        const size_t n=size;
#elif defined(SC_CLEAR_CONTROL)
        if (!c.instrumented || !measuring) return fail(Stop::config);
        const size_t n=opus.size();
        std::memcpy(wire.data(),opus.data(),n);
#else
        auto r=sender.protect(tx,{wire.data(),wire.size()},{opus.data(),opus.size()},{});
        if (!r.is_ok()) return fail(Stop::sender);
        const size_t n=r.value().size();
        if (n>wire.size() || parse(wire.first(n),tx)!=c.sealed) return fail(Stop::sender);
#endif
        if (!record(true,c.sealed,opus,wire.first(n),start)) return 0;
        records.back().queuedAt=queuedAt;
        records.back().senderSource=ssrc;
        records.back().senderTimestamp=timestamp;
        ++c.sealed;
        return n;
    }

    size_t open(Bytes wire, Output opus, bool* invalid=nullptr, Bytes original={}) {
        // Serialize validation against actual transport and NetEq calls.
        // Otherwise an authentication failure could retire a gate while a
        // previously admitted probe was still being sent. Never wait while
        // holding mu. A stuck action must not postpone retirement indefinitely.
        std::unique_lock transaction(io,std::defer_lock);
        if (!transaction.try_lock_for(std::chrono::milliseconds(125))) {
            std::lock_guard lock(mu);
            if (invalid) *invalid=true;
            return fail(Stop::internal);
        }
        std::unique_lock lock(mu);
        pauseIfRequested(lock,7);
        if (invalid) *invalid=false;
        const auto refusal=[&](bool authentication) {
            if (!tracing || wire.empty()) return;
            const auto packet=original.empty() ? wire : original;
            if (std::ranges::equal(packet,silence)) return;
            if (receipts.refused.size()>=1024 || packet.size()>kMaxWire) receipts.overflow=true;
            else receipts.refused.push_back({{packet.begin(),packet.end()},authentication});
        };
        const auto reject=[&] {
            refusal(true);
            if (invalid) *invalid=true;
            return fail(Stop::auth);
        };
        ++c.received;
        if (!current() || stage==Stage::parked || wire.empty()) {
            if (stage==Stage::closed || stopping.load()) refusal(false);
            ++c.ignored;
            return 0;
        }
        const auto start=now();
        if (std::ranges::equal(wire,silence)) { ++c.silence; return 0; }
#if defined(SC_GCM_REFERENCE)
        if (!c.instrumented || wire.size()<31 || wire.size()>kMaxWire) return reject();
        auto word=[&](size_t offset) {
            uint32_t v=0;
            for (auto b:wire.subspan(offset,4)) v=v*256+b;
            return v;
        };
        std::optional<uint64_t> ctr=uint32_t(word(wire.size()-10)-word(wire.size()-6));
#elif defined(SC_CLEAR_CONTROL)
        if (!c.instrumented || !measuring || wire.size()>kMaxOpus) return reject();
        std::optional<uint64_t> ctr=c.opened+c.postLoss;
#else
        auto ctr=parse(wire,rx);
#endif
        if (!ctr || *ctr>=budget) return reject();
        // No speculative plaintext ever enters the WebRTC buffer.
        struct Scratch {
            uint8_t data[kMaxWire]{};
            ~Scratch() { OPENSSL_cleanse(data,sizeof data); }
        } tmp;
#if defined(SC_GCM_REFERENCE)
        int result=frame_open(benchRx.get(),wire.data(),int(wire.size()),tmp.data,sizeof tmp.data);
        if (result<=0) return reject();
        size_t n=result;
#elif defined(SC_CLEAR_CONTROL)
        size_t n=wire.size();
        std::memcpy(tmp.data,wire.data(),n);
#else
        auto r=receiver.unprotect({tmp.data,sizeof tmp.data},{wire.data(),wire.size()},{});
        if (!r.is_ok()) return reject();
        size_t n=r.value().size();
#endif
        if (!n || n>kMaxOpus || n>opus.size()) return reject();
        if (highest && *ctr<=*highest) {
            if (sequence && c.returned==1 && !c.replay) {
                metrics.lateWire.assign(wire.begin(),wire.end());
                metrics.lateCounter=*ctr;
            }
            ++c.replay;
            return 0;
        }
#if defined(SC_GCM_REFERENCE)
        // Inspect the original sender values only after the GCM tag passed.
        if (!inboundClock.advance(word(wire.size()-14),word(wire.size()-10))) return reject();
#endif
        if (stage==Stage::active && !released) {
            highest=*ctr;
            ++c.ignored;
            return 0;
        }
        if (records.size()>=1024) return fail(Stop::budget);
        if (!record(false,*ctr,{tmp.data,n},wire,start)) {
            // A successful transform can cross the deadline before commit.
            // The scratch buffer never left the gate. Retain the refusal.
            refusal(false);
            ++c.ignored;
            return 0;
        }
        highest=*ctr;
        ++c.opened;
        if (stage!=Stage::active) { ++c.probeOpens; return 0; }
        std::memcpy(opus.data(),tmp.data,n);
        lastProgress=now();
        ++c.delivered;
        return n;
    }

private:
    // Only the fixed, public RTP header is passed from the fixture transport.
    static uint16_t u16(Bytes b, size_t i) { return uint16_t(b[i])<<8 | b[i+1]; }
    static uint32_t u32(Bytes b, size_t i) { return uint32_t(u16(b,i))<<16 | u16(b,i+2); }
    bool disruption(unsigned event, Bytes header) {
        if (transport==Transport::normal || !released || draining || c.delivered<24 ||
            header.size()!=12 || header[0]>>6!=2 || u32(header,8)!=remoteSource) return false;
        const auto seq=u16(header,2);
        if (transport==Transport::blackout) {
            if (event!=40) return false;
            ++c.disrupted;
            return true;
        }
        if (event==44) return sequence && transport==Transport::reorder &&
            uint16_t(seq-*sequence)==1 && payloadType==(header[1]&127);
        if (sequence || event!=(transport==Transport::reorder ? 43u : 40u)) return false;
        payloadType=header[1]&127;
        sequence=seq;
        ++c.disrupted;
        return true;
    }
    // Count only a Generic NACK for the intentionally missing sequence on
    // this downtrack. Each compound RTCP element has its own word length.
    void feedback(Bytes packet) {
        while (packet.size()>=4) {
            const size_t size=4*(size_t(u16(packet,2))+1);
            if (size>packet.size() || packet[0]>>6!=2) return;
            if (size>=16 && packet[0]==0x81 && packet[1]==205 && u32(packet,8)==remoteSource) {
                for (size_t i=12; i+4<=size; i+=4) {
                    const auto delta=uint16_t(*sequence-u16(packet,i));
                    if (!delta || (delta<=16 && (u16(packet,i+2)&(1u<<(delta-1))))) {
                        ++c.feedback;
                        break;
                    }
                }
            }
            packet=packet.subspan(size);
        }
    }
    bool canSeal() const {
        return stage==Stage::probes || (stage==Stage::active && released && !draining);
    }
    // Only the compact directional KIDs and minimal counters in this profile.
    static std::optional<uint64_t> parse(Bytes wire, unsigned id) {
        if (wire.size()<18 || wire.size()>kMaxWire || (wire[0]>>4)!=id) return {};
        if (!(wire[0]&8)) return wire[0]&7;
        size_t len=(wire[0]&7)+1;
        if (len>4 || wire.size()<=17+len || !wire[1] || (len==1 && wire[1]<8)) return {};
        uint64_t value=0;
        for (auto byte : wire.subspan(1,len)) value=(value<<8)|byte;
        return value;
    }
    bool current() {
        if (stage==Stage::closed) return false;
        if (now()>=deadline) retire(Stop::expired);
        else if (transport==Transport::blackout && released && !draining &&
                 now()-lastProgress>=350000000) {
            c.stallMs=(now()-lastProgress)/1000000;
            retire(Stop::stalled);
        }
        return stage!=Stage::closed && !stopping.load();
    }
    void timeout() {
        ++c.drainTimeout;
        retire(Stop::internal);
    }
    // Instrumented test only. Suspend the real callback just before the
    // permission check. Release the gate lock while awaiting retirement.
    void pauseIfRequested(std::unique_lock<std::mutex>& lock, unsigned site) {
        if (!pauseSite || pauseSite!=site || !current()) return;
        pauseSite=0;
        c.paused=site;
        if (!wake.wait_for(lock,std::chrono::seconds(2),[this]{return stage==Stage::closed;}))
            retire(Stop::internal);
        else c.resumedClosed=site;
    }
    void retire(Stop why) {
        if (stage==Stage::closed) return;
        stage=Stage::closed;
        c.reason=why;
        c.discarded+=pending.size();
        for (auto& frame:pending) frame.wipe();
        pending.clear();
        if (c.paused || joinBy) wake.notify_all();
#if defined(SC_GCM_REFERENCE)
        benchTx.reset(); benchRx.reset();
#endif
        sender.clear(tx);
        receiver.clear(rx);
    }
    size_t fail(Stop why) { retire(why); return 0; }
    bool record(bool outbound, uint64_t counter, Bytes opus, Bytes wire, uint64_t start) {
        records.push_back({outbound, stage!=Stage::active, counter, start, 0,
                           {opus.begin(),opus.end()}, {wire.begin(),wire.end()}});
        auto finish=now();
        if (!current()) { records.pop_back(); return false; }
        records.back().finish=finish;
        auto& maxNs=outbound ? c.maxSendNs : c.maxOpenNs;
        maxNs=std::max(maxNs,finish-start);
        return true;
    }

    using Steady=std::chrono::steady_clock;
    std::optional<Steady::time_point> joinBy;
    unsigned pendingIO=0;
    std::condition_variable wake;
    unsigned pauseSite=0;
    std::shared_timed_mutex io;
    std::mutex mu;
    std::atomic<bool> stopping{false}, drained{false};
    const Clock now;
    const uint64_t deadline,budget;
    const unsigned tx,rx;
    Context sender, receiver;
    uint32_t source=0, remoteSource=0;
    struct Pending {
        Stage stage;
        std::vector<uint8_t> opus;
        uint32_t timestamp;
        uint64_t when;
        void wipe() { OPENSSL_cleanse(opus.data(),opus.size()); }
    };
    Transport transport=Transport::normal;
    std::optional<uint16_t> sequence;
    unsigned payloadType=0, queueSite=0;
    uint64_t lastProgress=0;
    bool tracing=false;
    Receipts receipts;
    Measurements metrics;
    bool measuring=false, dropIncoming=false, dropProbes=false;
#if defined(SC_GCM_REFERENCE)
    std::unique_ptr<FramePair,decltype(&frame_free)> benchTx{nullptr,frame_free}, benchRx{nullptr,frame_free};
    MediaClock outboundClock, inboundClock;
#endif
    std::deque<Pending> pending;
    Stage stage=Stage::parked;
    bool committed=false, released=false, draining=false;
    std::optional<uint64_t> highest, withhold;
    Counts c;
    std::vector<uint8_t> silence;
    std::vector<Record> records;
};
} // namespace fixture
