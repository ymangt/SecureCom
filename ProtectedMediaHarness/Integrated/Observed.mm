// Standalone simulator translation unit. The product compiles Media.mm by
// itself and has no reference to this adapter or to the independent verifier.
#import <TargetConditionals.h>
#if !TARGET_OS_SIMULATOR || !defined(SC_OBSERVER)
#error "No device-side observer"
#endif
#include "../../SecureMedia/Native/Gate.hpp"
#define SC_SCHEDULING_BRIDGE 1
#include "RestartScheduling.hpp"
#include <mach/mach_time.h>
#include <cstdlib>

extern "C" int sc_fixture_has_input(unsigned);
extern "C" void sc_fixture_observe(unsigned, unsigned, unsigned, const uint8_t*, size_t,
                                   const uint8_t*, size_t, uint64_t, uint64_t, uint64_t);
extern "C" void sc_fixture_stopped(unsigned, uint64_t, uint64_t);
namespace protected_audio {
static std::atomic<unsigned> generations{0};
class ObservedGate {
    const unsigned generation=++generations, local;
    Gate inner;
    // The separate stop comparison places both clients on one simulator.
    // Record the call interval, never assume which instant inside it won.
    const bool timed=[] {
        auto flag=std::getenv("SC_STOP_TIMING");
        return flag && flag[0]=='1' && !flag[1];
    }();
    uint64_t stamp() const { return timed ? mach_continuous_time() : 0; }
    void stopped(uint64_t start) const {
        if (timed) sc_fixture_stopped(generation,start,stamp());
    }
    void observe(unsigned kind, Bytes a={}, Bytes b={}, uint64_t started=0,
                 uint64_t first=0, uint64_t last=0) {
        sc_fixture_observe(generation,local,kind,a.data(),a.size(),b.data(),b.size(),
                           started ? mach_continuous_time()-started : 0,first,last);
    }
public:
    ObservedGate(Bytes tx, Bytes rx, unsigned slot, uint64_t end, Clock now, RealtimeFence* fence)
        : local(slot),inner(tx,rx,slot,end,now,fence) { observe(0,tx,rx); }
    bool attach(const void* tx,const void* rx,Bytes trailer) {
        if (!inner.attach(tx,rx,trailer)) return false;
        observe(1,trailer);
        return true;
    }
    size_t seal(uint32_t ssrc, Bytes plain, Output out, uint64_t entered) {
        auto t=mach_continuous_time();
        // A finite synthetic source needs a last packet. Hold subsequent
        // silence outside the product gate while its last packets drain.
        if (!sc_fixture_has_input(generation)) {
            observe(13,{},plain,t);
            return 0;
        }
        auto n=inner.seal(ssrc,plain,out,entered);
        observe(n ? 2 : 3,out.first(n),plain,t);
        return n;
    }
    template<class Action> bool send(Bytes wire,uint32_t ssrc,Action action) {
        bool complete=false;
        uint64_t first=0, last=0;
        auto result=inner.send(wire,ssrc,[&]{
            first=stamp();
            complete=action();
            last=stamp();
            return complete;
        });
        observe(result ? 4 : complete ? 5 : 6, wire, {}, 0, first, last);
        return result;
    }
    size_t open(Bytes wire, Output out, uint64_t entered) {
        auto t=mach_continuous_time();
        auto n=inner.open(wire,out,entered);
        observe(n ? 7 : 8,wire,out.first(n),t);
        return n;
    }
    template<class Action> bool insert(uint32_t ssrc,Action action) {
        bool complete=false;
        auto result=inner.insert(ssrc,[&]{ return complete=action(); });
        observe(result ? 9 : complete ? 10 : 11);
        return result;
    }
    void stop(Reason reason=Reason::stopped) {
        auto start=stamp();
        inner.stop(reason);
        stopped(start);
    }
    bool beginPause() {
        auto start=stamp();
        if (!inner.beginPause()) return false;
        stopped(start);
        return true;
    }
    bool finishPause() { return inner.finishPause(); }
    void invalidate() {
        auto start=stamp();
        inner.invalidate();
        stopped(start);
    }
    bool beginEncoded(uint64_t entered) {
        bool ok=inner.beginEncoded(entered);
        observe(14);
        if (!ok) observe(15);
        return ok;
    }
    bool finishEncoded(uint64_t entered,bool submitted) {
        bool ok=inner.finishEncoded(entered,submitted);
        observe(ok ? (submitted ? 16 : 15) : 17);
        return ok;
    }
    bool setTicket(uint64_t next) { return inner.setTicket(next); }
    bool drained() { return inner.drained(); }
    bool safeToPark() { return inner.safeToPark(); }
    Counts snapshot() { return inner.snapshot(); }
    bool renew(uint64_t end) { return inner.renew(end); }
    bool shorten(uint64_t end) { return inner.shorten(end); }
    bool confirmDuplex(uint64_t since,uint64_t sent,uint64_t inserted) {
        return inner.confirmDuplex(since,sent,inserted);
    }
    bool bind(bool tx,const void* p,uint32_t source) { return inner.bind(tx,p,source); }
    bool bound() { return inner.bound(); }
    bool endpoint(bool tx,const void* p,uint32_t source) { return inner.endpoint(tx,p,source); }
    bool arm() { return inner.arm(); }
    bool ready() { return inner.ready(); }
    bool beginProbeDrain() { return inner.beginProbeDrain(); }
    bool probesDrained() { return inner.probesDrained(); }
    std::optional<uint64_t> freeze() { return inner.freeze(); }
    bool commit(uint64_t end) { return inner.commit(end); }
    bool release() { return inner.release(); }
    bool capture() { return inner.capture(); }
    bool render() { return inner.render(); }
};
} // namespace protected_audio

// Substitute just the gate type at the ownership seam. Native hooks, RTC,
// TLS exporter, state machine and Cisco transform stay the same.
#define Gate ObservedGate
#include "../../SecureMedia/Native/Media.mm"
#undef Gate
