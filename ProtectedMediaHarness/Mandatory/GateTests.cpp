// Exercise the very same C++ gate as the Objective-C++ audio hooks, in memory.
#include "SFrameGate.hpp"
#include "QueueScope.hpp"
#include <cassert>
#include <cstdlib>
#include <cstdio>
#include <thread>
#include <barrier>
using namespace fixture;

namespace {
using Buffer=std::vector<uint8_t>;
using Key=std::array<uint8_t,32>;
const Buffer payload(160, 11), trailer(20, 21);
Key fresh() {
    Key k{};
    arc4random_buf(k.data(),k.size());
    return k;
}
std::atomic<uint64_t> timeNs{0};
uint64_t tick() { return timeNs.load(); }
uint64_t advance() { return ++timeNs; }
constexpr uint64_t deadline=10000;
Buffer send(Gate& s, uint32_t source=9) {
    Buffer result(kMaxWire,0);
    if (s.snapshot().instrumented && !s.boundary(5,payload,111)) return {};
    size_t n=s.seal(source,payload,result);
    if (n==0) return {};
    assert(n==177 || n==178 || n==179);
    result.resize(n);
    return result;
}
bool receive(Gate& r, Bytes wire) {
    Buffer out(kMaxWire,0x7c);
    size_t n=r.open(wire,out);
    if (!n) {
        assert(std::ranges::all_of(out,[](uint8_t b){return b==0x7c;}));
        return false;
    }
    assert(n==payload.size() && std::ranges::equal(payload,Bytes(out).first(n)));
    return true;
}

struct Pair {
    Key a=fresh(),b=fresh();
    Gate tx,rx;
    explicit Pair(uint64_t limit=kCounterLimit, Gate::Clock clock=tick)
        :tx(a,b,1,trailer,deadline,clock,limit),rx(b,a,2,trailer,deadline,clock,limit) {}
    Buffer probe(bool withhold=false) {
        for (Gate* gate : {&tx,&rx}) {
            assert(send(*gate).empty() && !gate->allows(true) && !gate->allows(false));
            assert(!gate->arm(false,true) && !gate->arm(true,false) && gate->arm(true,true));
            assert(!gate->arm(true,true) && !gate->freeze());
            assert(!gate->releaseInput() && !gate->activate(0,true,true));
        }
        for (int i=0;i<2;++i) {
            assert(!receive(rx,send(tx)) && !receive(tx,send(rx)));
            assert(!tx.allows(true) && !rx.allows(true));
        }
        Buffer late;
        if (withhold) late=send(tx);
        for (Gate* gate : {&tx,&rx}) {
            assert(gate->freeze()==(withhold && gate==&tx ? 2 : 1) && send(*gate).empty());
            assert(!gate->activate(1,false,true) && !gate->activate(1,true,false));
            assert(!gate->allows(false) && !gate->allows(true));
        }
        return late;
    }
    void live() {
        probe();
        for (Gate* gate : {&tx,&rx}) {
            assert(gate->activate(1,true,true) && !gate->allows(false));
            assert(!gate->releaseInput() && gate->commitReceive() && !gate->commitReceive());
            assert(send(*gate).empty());
            assert(gate->releaseInput() && !gate->releaseInput());
            assert(gate->allows(false) && !gate->allows(true));
        }
    }
};

void lifecycle() {
    auto a=fresh(),b=fresh();
    Gate duplicate(a,a,1,trailer,deadline,tick), missing(a,{},2,trailer,deadline,tick);
    Gate invalid(a,b,0,trailer,deadline,tick), noTrailer(a,b,1,{},deadline,tick);
    for (Gate* g : {&duplicate,&missing,&invalid,&noTrailer}) {
        assert(g->snapshot().reason==Stop::config && !g->arm(true,true));
        assert(!g->allows(true) && !g->allows(false) && send(*g).empty());
    }
    Pair veto;
    veto.probe();
    assert(!veto.tx.activate(0,true,true) && !veto.tx.arm(true,true));
    Pair p;
    p.live();
    auto first=send(p.tx), second=send(p.tx), third=send(p.tx);
    assert(receive(p.rx,first) && p.rx.allows(true));
    assert(!receive(p.rx,first));
    assert(receive(p.rx,third) && !receive(p.rx,second));
    assert(p.rx.snapshot().delivered==2 && p.rx.snapshot().replay==2);
    assert(p.tx.drain() && !p.tx.drain() && !p.tx.allows(false) && send(p.tx).empty());
    assert(!p.tx.releaseInput() && !p.tx.activate(1,true,true));
    p.rx.stop(); p.rx.stop();
    assert(!p.rx.allows(true) && !receive(p.rx,first) && !p.rx.arm(true,true));
    Pair next;
    next.live();
    assert(!receive(next.rx,third) && next.rx.snapshot().reason==Stop::auth);
    assert(!receive(next.rx,send(next.tx)) && !next.rx.allows(true));
    Pair changed;
    changed.live();
    assert(send(changed.tx,10).empty() && changed.tx.snapshot().reason==Stop::sender);
    Pair bounded(3);
    bounded.live();
    assert(receive(bounded.rx,send(bounded.tx)));
    assert(send(bounded.tx).empty() && bounded.tx.snapshot().reason==Stop::budget);
    Pair cutoff(3);
    cutoff.probe();
    assert(!cutoff.rx.activate(2,true,true) && cutoff.rx.snapshot().reason==Stop::config);
    Pair watermark;
    auto late=watermark.probe(true);
    assert(watermark.rx.activate(2,true,true));
    assert(watermark.tx.activate(1,true,true) && watermark.tx.commitReceive() && watermark.tx.releaseInput());
    const auto early=send(watermark.tx);
    assert(!receive(watermark.rx,early) && !watermark.rx.allows(true));
    assert(watermark.rx.commitReceive());
    const auto pending=send(watermark.tx);
    assert(!receive(watermark.rx,pending) && !watermark.rx.allows(true));
    assert(watermark.rx.releaseInput());
    assert(!receive(watermark.rx,pending) && !watermark.rx.allows(true));
    assert(!receive(watermark.rx,early) && !receive(watermark.rx,late) && !watermark.rx.allows(true));
    assert(receive(watermark.rx,send(watermark.tx)));
}

void failures() {
    Buffer silence(80,0);
    silence[0]=0xf8; silence[1]=0xff; silence[2]=0xfe;
    silence.insert(silence.end(),trailer.begin(),trailer.end());
    for (int mode=0;mode<10;++mode) {
        Pair p;
        p.live();
        assert(!receive(p.rx,silence) && !receive(p.rx,{}) && !p.rx.allows(true));
        assert(p.rx.snapshot().silence==1);
        assert(receive(p.rx,send(p.tx)));
        Buffer wire=send(p.tx);
        switch (mode) {
            case 0: wire.back()^=1; break;
            case 1: wire[0]^=1; break;
            case 2: wire[10]^=1; break;
            case 3: wire.pop_back(); break;
            case 4: wire=payload; break;
            case 5: wire=silence; wire[3]^=1; break;
            case 6: wire=silence; wire.back()^=1; break;
            case 7: wire=send(p.rx); break;
            case 8: wire.resize(kMaxWire+1); break;
            case 9: wire[0]=0x18; wire[1]=3; break;
        }
        assert(!receive(p.rx,wire) && p.rx.snapshot().reason==Stop::auth);
        assert(!p.rx.allows(true) && !p.rx.allows(false) && !receive(p.rx,send(p.tx)));
    }
}

void expiry() {
    for (bool outbound : {true,false}) {
        timeNs=0;
        Pair p(kCounterLimit,advance);
        assert(p.rx.configure(false,false,false,Transport::normal,0,true));
        p.live();
        auto wire=send(p.tx);
        timeNs=deadline-3; // Entry succeeds. The completion check must fail.
        if (outbound) assert(send(p.tx).empty() && p.tx.snapshot().reason==Stop::expired);
        else {
            assert(!receive(p.rx,wire) && p.rx.snapshot().reason==Stop::expired);
            p.rx.stop();
            const auto receipts=p.rx.takeReceipts();
            assert(receipts && receipts->refused.size()==1);
            assert(receipts->refused.front().wire==wire && !receipts->refused.front().authentication);
        }
    }
    timeNs=0;
    Pair p;
    p.live();
    assert(receive(p.rx,send(p.tx)) && p.rx.allows(true));
    timeNs=deadline;
    assert(!p.rx.allows(true) && !p.tx.allows(false) && !p.rx.arm(true,true));
    timeNs=0;
}

void timestampPolicy() {
    MediaClock wrap;
    assert(!wrap.advance(0,5) && wrap.advance(11,UINT32_MAX-10));
    assert(wrap.advance(11,949) && !wrap.advance(11,949));
    assert(!wrap.advance(11,948) && !wrap.advance(12,1909));
    assert(wrap.advance(11,1909));
    MediaClock span;
    assert(span.advance(5,123) && span.advance(5,0x40000000u+123));
    assert(span.advance(5,0x80000000u+122) && !span.advance(5,0x80000000u+123));
    assert(!span.advance(5,0));
    auto iv=[](uint32_t source,uint32_t ts,uint32_t ordinal) {
        Buffer result;
        for (auto value:{source,ts,ts-ordinal})
            for (int shift=24;shift>=0;shift-=8) result.push_back(uint8_t(value>>shift));
        return result;
    };
    MediaClock watermark;
    assert(!watermark.probeBoundary(iv(5,100,4),4,4));
    assert(watermark.advance(5,100));
    assert(!watermark.probeBoundary({},4,4) && !watermark.probeBoundary(Buffer(13),4,4));
    assert(!watermark.probeBoundary(iv(6,100,4),4,4));
    assert(!watermark.probeBoundary(iv(5,100,5),4,4));
    assert(!watermark.probeBoundary(iv(5,101,4),4,4));
    assert(!watermark.probeBoundary(iv(5,100,3),3,4));
    assert(watermark.probeBoundary(iv(5,100,4),4,4));
    assert(!watermark.probeBoundary(iv(5,100,6),6,4));
    assert(!watermark.probeBoundary(iv(5,99,6),6,4));
    assert(watermark.probeBoundary(iv(5,2020,6),6,4));
    assert(!watermark.advance(5,2020) && watermark.advance(5,2980));
    assert(!watermark.probeBoundary(iv(5,3940,65535),65535,6));
    MediaClock rollover;
    assert(rollover.advance(1,UINT32_MAX-900));
    assert(rollover.probeBoundary(iv(1,59,65534),65534,65533));
    assert(!rollover.advance(1,59) && rollover.advance(1,1019));
}
void receiptLifecycle() {
    Pair p;
    assert(p.rx.observeBoundaries() && p.rx.configure(false,false,false,Transport::normal,0,true));
    p.live();
    assert(!p.rx.takeReceipts());
    const auto one=send(p.tx), two=send(p.tx);
    const Buffer header{0x80,111,0xff,0xff,0,0,0,1,0,0,0,42};
    assert(!p.rx.boundary(40,header,0) && !p.rx.boundary(15,one,65535));
    assert(!p.rx.boundary(10,{},0));
    assert(p.rx.boundary(5,payload,222));
    p.rx.stop();
    assert(p.rx.snapshot().discarded==1);
    assert(!p.rx.boundary(15,two,0) && !receive(p.rx,two));
    auto result=p.rx.takeReceipts();
    assert(result && !result->overflow && result->network.size()==1);
    assert(result->network[0].source==42 && result->network[0].sequence==65535);
    assert(!result->network[0].dropped && result->arrivals.size()==2);
    assert(result->arrivals.front().wire==one && result->arrivals.front().missing);
    assert(!result->arrivals.back().missing && result->arrivals.back().wire==two);
    assert(result->refused.size()==1 && result->refused.front().wire==two &&
        !result->refused.front().authentication);
    p.rx.stop();
    assert(!p.rx.takeReceipts() && p.rx.snapshot().discarded==1);
    Pair invalid;
    assert(invalid.tx.observeBoundaries() && invalid.tx.configure(false,false,false,Transport::normal,0,true));
    assert(!invalid.tx.boundary(10,{},0));
    invalid.tx.stop();
    assert(invalid.tx.takeReceipts()->overflow);
}
void boundaries() {
    auto watch=[](Pair& p) {
        for (Gate* g : {&p.tx,&p.rx}) {
            assert(!g->boundary(3,{},0) && g->observeBoundaries() && !g->observeBoundaries());
            assert(!g->boundary(3,{},0) && !g->boundary(4,{},0));
            assert(g->boundary(6,Buffer(960,0),0));
        }
        p.live();
    };
    // Pause each actual synchronous action after admission. A reason alone
    // must never permit replacement before the call returns.
    for (unsigned event : {1u,2u}) {
        Pair pending;
        watch(pending);
        const auto wire=send(pending.tx);
        assert(receive(pending.rx,wire));
        auto& gate=event==1 ? pending.tx : pending.rx;
        std::barrier step(2);
        std::thread job([&] {
            assert(!gate.perform(event,event==1 ? wire : payload,event==1 ? 9 : 42,[&] {
                step.arrive_and_wait();
                step.arrive_and_wait();
                return true;
            }));
        });
        step.arrive_and_wait();
        std::thread retire([&] { gate.stop(); });
        while (gate.snapshot().reason==Stop::none) std::this_thread::yield();
        assert(!gate.isDrained() && !gate.allows(false) && !gate.allows(true));
        step.arrive_and_wait();
        job.join();
        retire.join();
        assert(gate.isDrained() && gate.snapshot().late==1);
        assert(gate.snapshot().drainTimeout==1 && gate.snapshot().reason==Stop::internal);
        assert(!gate.perform(event,payload,9,[]{ std::abort(); return true; }));
    }
    // At stop request new work closes immediately. An already-admitted
    // operation can return only while the synchronous fence is joining it.
    for (unsigned event : {1u,2u}) {
        Pair p;
        watch(p);
        auto bytes=send(p.tx);
        assert(receive(p.rx,bytes));
        auto& gate=event==1?p.tx:p.rx;
        std::barrier entered(2);
        std::thread callback([&] {
            assert(!gate.perform(event,event==1?bytes:payload,event==1?9:42,[&] {
                entered.arrive_and_wait();
                while (!gate.isStopping()) std::this_thread::yield();
                assert(!gate.allows(false) && !gate.allows(true));
                assert(!gate.perform(event,bytes,9,[]{std::abort(); return true;}));
                return true;
            }));
        });
        entered.arrive_and_wait();
        gate.stop();
        callback.join();
        auto counts=gate.snapshot();
        assert(gate.isDrained() && !counts.late && !counts.drainTimeout && counts.reason==Stop::requested);
        assert(counts.joinedSend==(event==1) && counts.joinedInsert==(event==2));
    }
    // Force wrong-key validation to contend with a synchronous send.
    // On a stalled send the timed exclusion itself must retire the endpoint.
    for (const bool stalled:{false,true}) {
        Pair p;
        watch(p);
        const auto wire=send(p.tx);
        auto damaged=send(p.rx);
        damaged.back()^=1;
        std::barrier step(2);
        std::thread job([&] {
            const bool admitted=p.tx.perform(1,wire,9,[&] {
                step.arrive_and_wait();
                step.arrive_and_wait();
                return true;
            });
            assert(admitted!=stalled);
        });
        step.arrive_and_wait();
        std::atomic<bool> checking=false;
        std::thread validation([&] {
            checking=true;
            assert(!receive(p.tx,damaged));
        });
        while (!checking) std::this_thread::yield();
        if (stalled) validation.join();
        else std::this_thread::sleep_for(std::chrono::milliseconds(5));
        assert(p.tx.snapshot().reason==(stalled ? Stop::internal : Stop::none));
        step.arrive_and_wait();
        job.join();
        if (!stalled) validation.join();
        p.tx.stop();
        assert(p.tx.snapshot().reason==(stalled ? Stop::internal : Stop::auth));
        assert(p.tx.snapshot().late==unsigned(stalled) && p.tx.isDrained());
    }
    Pair p;
    watch(p);
    assert(p.tx.boundary(3,{},0) && !p.rx.boundary(4,{},0));
    auto frame=send(p.tx);
    assert(p.tx.boundary(1,frame,9) && p.tx.boundary(1,frame,9));
    assert(p.tx.boundary(7,{},0) && p.tx.boundary(7,{},0) && p.tx.snapshot().sent==2);
    assert(p.tx.snapshot().network==1 && p.tx.snapshot().repeats==1);
    assert(receive(p.rx,frame) && !p.rx.boundary(4,{},0));
    assert(p.rx.boundary(2,payload,42) && p.rx.boundary(4,{},0));
    assert(p.rx.boundary(8,{},0) && p.rx.snapshot().inserted==1);
    assert(!p.rx.boundary(2,payload,42) && !p.rx.allows(true));
    p.tx.stop();
    assert(!p.tx.boundary(7,{},0) && p.tx.snapshot().late==1);
    assert(!p.rx.boundary(8,{},0) && p.rx.snapshot().late==1);
    assert(!p.tx.boundary(1,frame,9) && !p.tx.boundary(3,{},0));
    assert(!p.tx.boundary(5,payload,111) && !p.rx.boundary(4,{},0));
    for (int mode=0;mode<7;++mode) {
        Pair q;
        watch(q);
        Buffer wire=send(q.tx), out(kMaxWire);
        switch (mode) {
            case 0: assert(!q.tx.boundary(1,payload,9)); break;
            case 1: assert(!q.tx.boundary(1,wire,10)); break;
            case 2: assert(!q.tx.boundary(1,frame,9)); break;
            case 3: assert(!q.tx.seal(9,payload,out)); break;
            case 4:
                assert(q.tx.boundary(5,payload,111));
                assert(!q.tx.seal(9,Buffer(160,33),out));
                break;
            case 5: assert(!q.tx.boundary(2,payload,42)); break;
            case 6: assert(!q.tx.boundary(6,payload,0)); break;
        }
        assert(!q.tx.allows(false) && q.tx.snapshot().reason!=Stop::none);
    }
}

void renderAccounting() {
    Pair p;
    assert(p.rx.observeBoundaries());
    p.live();
    p.rx.stop();
    std::barrier pause(2);
    std::thread render([&] {
        assert(!p.rx.boundary(4,{},0));
        pause.arrive_and_wait();
        pause.arrive_and_wait();
        assert(p.rx.boundary(6,Buffer(960,0),0));
    });
    pause.arrive_and_wait();
    const auto partial=p.rx.snapshot();
    assert(partial.renderMute==1 && !partial.verifiedZero);
    pause.arrive_and_wait();
    render.join();
    const auto final=p.rx.snapshot();
    assert(final.renderMute==1 && final.verifiedZero==1 && !final.render && !final.late);
}

void networkEvents() {
    for (auto trial : {Transport::nack,Transport::reorder,Transport::blackout}) {
        timeNs=0;
        Pair p;
        assert(!p.rx.configure(false,false,false,trial));
        assert(p.rx.observeBoundaries() && p.rx.configure(false,false,false,trial));
        p.live();
        for (int i=0;i<24;++i) {
            assert(receive(p.rx,send(p.tx)));
            assert(p.rx.boundary(2,payload,42) && p.rx.boundary(8,{},0));
        }
        Buffer packet{0x80,111,0xff,0xff,0,0,0,1,0,0,0,41};
        assert(!p.rx.boundary(40,packet,0) && !p.rx.boundary(43,packet,0));
        packet[11]=42;
        const bool reorder=trial==Transport::reorder;
        assert(p.rx.boundary(40,packet,0)==!reorder);
        if (trial==Transport::blackout) {
            assert(p.rx.boundary(40,packet,0) && p.rx.snapshot().disrupted==2);
            continue;
        }
        assert(p.rx.boundary(43,packet,0)==reorder);
        assert(!p.rx.boundary(40,packet,0) && !p.rx.boundary(43,packet,0));
        assert(!p.rx.boundary(44,packet,0));
        packet[2]=packet[3]=0;
        assert(p.rx.boundary(44,packet,0)==reorder);
        if (!reorder) {
            Buffer nack{0x80,201,0,1,0,0,0,7, 0x81,205,0,3,0,0,0,7,0,0,0,41,0xff,0xfd,0,2};
            auto check=[&](uint64_t count) {
                assert(!p.rx.boundary(41,nack,0) && p.rx.snapshot().feedback==count);
            };
            check(0); // Wrong SSRC
            nack[19]=42; nack[23]=1; check(0);
            nack[23]=2; check(1); // Bitmask, two after PID
            nack[21]=0xff; nack[23]=0; check(2);
            nack.pop_back(); check(2);
        }
        auto late=send(p.tx);
        assert(receive(p.rx,send(p.tx)));
        assert(!p.rx.boundary(15,late,65535));
        assert(!receive(p.rx,late));
        auto c=p.rx.snapshot();
        assert(c.returned==1 && c.replay==1 && c.delivered==25 && c.disrupted==1);
        p.rx.stop();
        auto m=p.rx.takeMeasurements();
        assert(m.lateCounter==26 && m.lateWire==late);
    }
}
void retainedTask() {
    using namespace sc_fixture;
    static unsigned refusals=0;
    callback.store([](unsigned event, const uint8_t*, size_t, uint32_t site, uint64_t id) {
        if (event==51 && site==2) ++refusals;
        assert(event!=11);
        return event==30 || (event==50 && id==1);
    });
    unsigned called=0;
    auto make=[&](unsigned n) {
        return Queued<2>([value=std::make_unique<unsigned>(n),&called]{ called+=*value; });
    };
    generation.store(1);
    make(100)();
    assert(!called && !refusals);
    auto stale=make(1000);
    generation.store(2);
    stale();
    std::thread fresh(make(1));
    fresh.join();
    assert(called==1 && refusals==1 && active==0);
    callback.store(nullptr);
}
void delayedJobs() {
    using namespace sc_fixture;
    callback.store([](unsigned, const uint8_t*, size_t, uint32_t, uint64_t id) {
        return id==generation.load();
    });
    // Hold a queued task for each handoff, roll over while the previous
    // scope is still active and start the held work on a different thread.
    for (unsigned event : {3u,5u,1u,2u,4u}) {
        ++generation;
        Ticket held;
        {
            Scope capture;
            assert(capture.current() && Allowed(event));
            ++generation;
            assert(!capture.current() && !Allowed(event));
            Scope nested;
            assert(!nested.current() && !Allowed(event));
        }
        std::thread worker([held,event] {
            Scope queued(held);
            assert(!queued.current() && !Allowed(event));
            Ticket downstream;
            assert(downstream.id==held.id);
            Scope child(downstream);
            assert(!child.current() && !Allowed(event));
        });
        worker.join();
        assert(active==0 && !Allowed(event));
        Scope next;
        assert(next.current() && Allowed(event));
    }
    callback.store(nullptr);
}

void races() {
    for (int i=0;i<100;++i) {
        Pair p;
        p.live();
        auto wire=send(p.tx);
        std::barrier start(3);
        std::thread encoding([&] { start.arrive_and_wait(); for (int j=0;j<20;++j) send(p.tx); });
        std::thread receiving([&] { start.arrive_and_wait(); for (int j=0;j<20;++j) receive(p.rx,wire); });
        start.arrive_and_wait();
        p.tx.stop(); p.rx.stop();
        auto tx=p.tx.snapshot(), rx=p.rx.snapshot();
        encoding.join(); receiving.join();
        assert(p.tx.snapshot().sealed==tx.sealed && p.rx.snapshot().delivered==rx.delivered);
        assert(rx.delivered<=1 && !p.tx.allows(false) && !p.rx.allows(true));
    }
}
}
int main() {
    lifecycle(); failures(); expiry(); timestampPolicy(); receiptLifecycle(); boundaries(); renderAccounting(); networkEvents(); retainedTask(); delayedJobs(); races();
    std::puts("SFrame gate passed activation, ordering, rejection, expiry, delayed jobs and 100 concurrent retirements");
}
