#include "GateFixture.hpp"

static Gate *owner=nullptr;
static bool account(sc_media::Event event, uint64_t ticket, const void*, uint32_t) {
    if (event==sc_media::kEncoded) return owner->beginEncoded(ticket);
    return owner->finishEncoded(ticket,event==sc_media::kSubmitted);
}

// A delayed callback during simulator startup must never extend the time
// available for the first decoder insertion or keep an old renderer alive.
static void checkAudioDeadlines() {
    for (bool alreadyPlaying : {false,true}) {
        for (bool insertInTime : {false,true}) {
            RealtimeFence fence;
            Pair p(keyA,keyB,&fence);
            p.probes();
            constexpr uint64_t ticket=11;
            assert(p.b.setTicket(ticket) && p.a.release() && p.b.release());
            Buffer plain{};
            size_t size;
            auto receive=[&] {
                auto wire=Pair::seal(p.a,size);
                assert(p.b.open({wire.data(),size},plain,ticket)==sizeof(opus));
            };
            if (alreadyPlaying) {
                tick+=kSecond;
                receive();
                assert(p.b.insert(99,[]{return true;}));
            }
            tick+=(alreadyPlaying ? 2 : 4)*kSecond-1;
            assert(fence.allows(ticket,false,clockNow()) && p.b.capture());
            assert(fence.allows(ticket,true,clockNow())==alreadyPlaying && p.b.render()==alreadyPlaying);

            // Even an outgoing send and a newly authenticated arrival do
            // not count as receiver progress until insertion succeeds.
            Pair::seal(p.b,size,ticket);
            receive();
            if (insertInTime) {
                assert(p.b.insert(99,[]{return true;}));
                assert(p.b.confirmDuplex(clockNow(),4,uint64_t(alreadyPlaying)+1));
                tick+=2*kSecond-1;
                assert(fence.allows(ticket,true,clockNow()) && p.b.render());
            }
            ++tick;
            // The audio callback sees the exact cutoff even before a
            // control operation notices the stall and retires the owner.
            assert(!fence.allows(ticket,false,clockNow()) && !fence.allows(ticket,true,clockNow()));
            assert(!p.b.insert(99,[]{assert(false);return true;}));
            const auto state=p.b.snapshot();
            assert(state.reason==Reason::stalled && state.inserted==uint64_t(alreadyPlaying)+insertInTime);
            assert(!p.b.capture() && !p.b.render() && p.b.drained() && !p.b.safeToPark());
        }
    }
    std::cout << "Initial 4 s and ongoing 2 s receiver deadlines passed with the real-time fence\n";
}

// Keep the decoder moving independently of the correlated RTP sample. A
// blocked UI, a duplicate sample or a later lease cannot extend this fence.
static void checkDuplexDeadlines() {
    for (int offset : {-1,0,1}) {
        for (bool leaseFirst : {false,true}) {
            RealtimeFence fence;
            Pair p(keyA,keyB,&fence);
            p.probes();
            constexpr uint64_t ticket=11;
            assert(p.b.setTicket(ticket) && p.a.release() && p.b.release());
            auto progress=[&] {
                size_t n;
                Buffer plain{};
                Pair::seal(p.b,n,ticket);
                auto wire=Pair::seal(p.a,n);
                assert(p.b.open({wire.data(),n},plain,ticket)==sizeof(opus));
                assert(p.b.insert(99,[]{return true;}));
            };
            progress();
            const auto first=clockNow();
            tick+=kSecond/10;
            assert(p.b.confirmDuplex(first,4,1));
            if (leaseFirst) {
                assert(p.b.shorten(first+kSecond));
                assert(p.b.shorten(first+3*kSecond)); // A read cannot extend.
            }
            tick+=kSecond/2;
            progress();
            tick=first+(leaseFirst ? 1 : 2)*kSecond+offset;
            assert(fence.allows(ticket,true,clockNow())==(offset<0));
            assert(p.b.confirmDuplex(clockNow(),5,2)==(offset<0));
            ++tick;
            if (offset<0 && !leaseFirst) {
                assert(p.b.capture() && p.b.render());
                p.b.stop();
            } else {
                assert(!p.b.capture() && !p.b.render());
                assert(p.b.snapshot().reason==(leaseFirst ? Reason::expired : Reason::stalled));
            }
            assert(p.b.drained() && !fence.allows(ticket,false,clockNow()));
        }
    }
    for (unsigned fault=0;fault<6;++fault) {
        Pair p;
        p.live();
        size_t n;
        Buffer plain{};
        Pair::seal(p.b,n);
        auto wire=Pair::seal(p.a,n);
        assert(p.b.open({wire.data(),n},plain)==sizeof(opus) && p.b.insert(99,[]{return true;}));
        auto time=clockNow();
        if (fault==0) assert(p.b.confirmDuplex(time,4,1));
        if (fault==1) ++time;
        if (fault==2) tick+=kSecond;
        assert(!p.b.confirmDuplex(time,fault==3 ? 3 : fault==4 ? 5 : 4,fault==5 ? 2 : 1));
        assert(!p.b.capture() && !p.b.render() && p.b.drained());
    }
    std::cout << "Matched progress, frozen counters, earlier lease and exact duplex cutoff passed\n";
}

int main() {
    checkAudioDeadlines();
    checkDuplexDeadlines();
    // An already sealed probe in a queued task has no transport disposition.
    // Activation must not abandon it when it advances the worker ticket.
    {
        Pair p;
        size_t n=0;
        Buffer scratch{};
        for (int i=0;i<2;++i) {
            Pair::seal(p.a,n);
            auto response=Pair::seal(p.b,n);
            assert(!p.a.open({response.data(),n},scratch));
        }
        assert(p.a.ready() && p.a.seal(42,opus,scratch));
        assert(!p.a.freeze());
        assert(!p.a.capture() && !p.a.render());
    }
    // An orderly pause must bar new work immediately and join the one
    // handoff already entered. Hard abort or a failure still forbids reuse.
    for (int i=0;i<10;i++) {
        Pair p; p.live();
        Buffer packet{},out{};
        auto n=p.a.seal(42,opus,packet);
        const bool receiving=i%2;
        auto& g=receiving ? p.b : p.a;
        std::barrier fence{2};
        const auto saved=g.snapshot();
        bool actionResult=false;
        std::thread worker([&]{
            if (receiving) assert(p.b.open({packet.data(),n},out));
            auto act=[&] {
                fence.arrive_and_wait();
                fence.arrive_and_wait();
                return i/2!=4;
            };
            actionResult=receiving ? g.insert(99,act) : g.send({packet.data(),n},42,act);
        });
        fence.arrive_and_wait();
        assert(g.beginPause());
        assert(!g.capture() && !g.render() && !g.finishPause() && !g.safeToPark());
        assert(!g.send({packet.data(),n},42,[]{assert(false);return true;}));
        assert(!g.insert(99,[]{assert(false);return true;}));
        assert(!g.open({packet.data(),n},out) && !g.seal(42,opus,out));
        if (i/2==1) g.stop();
        if (i/2==2) tick+=31*kSecond;
        if (i/2==3) g.invalidate();
        fence.arrive_and_wait();
        worker.join();
        assert(actionResult==(i<2));
        assert(g.finishPause()==(i<2));
        assert(g.safeToPark()==(i<2));
        assert(!g.capture() && !g.render() && g.drained());
        auto counts=g.snapshot();
        assert(counts.sent==saved.sent+(i==0) && counts.inserted==saved.inserted+(i==1));
        assert(counts.reason==(i<2 ? Reason::stopped : i>=8 ? Reason::internal : Reason::late));
    }
    for (int i=0;i<3;i++) {
        Pair p; p.live();
        assert(p.a.beginPause());
        if (i==1) tick+=kSecond/10;
        if (i==2) p.a.stop();
        assert(p.a.finishPause()==(i==0));
        assert(p.a.finishPause()==(i==0));
        assert(p.a.safeToPark()==(i==0));
        if (i==1) assert(p.a.snapshot().reason==Reason::expired);
    }
    {
        Pair p; p.live();
        assert(p.a.setTicket(8) && p.b.setTicket(8));
        assert(p.a.setTicket(9) && p.b.setTicket(9));
        Buffer packet{},out{};
        const auto before=p.a.snapshot().sealed;
        for (auto ticket : {0u,8u,10u,16u}) assert(!p.a.seal(42,opus,packet,ticket));
        assert(p.a.snapshot().sealed==before);
        const auto n=p.a.seal(42,opus,packet,9);
        assert(n && p.a.send({packet.data(),n},42,[]{return true;}));
        const auto seen=p.b.snapshot().received;
        for (auto ticket : {0u,8u,10u,16u}) assert(!p.b.open({packet.data(),n},out,ticket));
        assert(p.b.snapshot().received==seen);
        assert(p.b.open({packet.data(),n},out,9)==sizeof(opus));
        assert(p.b.insert(99,[]{return true;}));
    }
    // Missing material, absent registration and incomplete directions can
    // never start either the packet worker or the device.
    for (int i=0;i<5;i++) {
        const Bytes a=i==0 ? Bytes{} : i==1 ? Bytes(keyA,31) : Bytes(keyA);
        const Bytes b=i==2 ? Bytes{} : i==3 ? Bytes(keyB,31) : i==4 ? Bytes(keyA) : Bytes(keyB);
        Gate gate(a,b,1,clockNow()+kSecond,clockNow);
        Buffer out{};
        assert(!gate.attach(&enc,&dec,trailer) && !gate.arm() && !gate.release());
        assert(!gate.seal(42,opus,out) && !gate.open(opus,out));
        assert(!gate.capture() && !gate.render() && gate.drained() && !gate.safeToPark());
    }
    {
        sc_media::generation=8;
        sc_media::Scope active;
        sc_media::EncodedWork rejected;
        assert(!rejected && !sc_media::Allowed(sc_media::kEncoder,&enc,42));
        assert(!sc_media::Perform(sc_media::kInsert,nullptr,0,99,[]{assert(false);return true;}));
        sc_media::generation=0;
    }
    for (uint64_t phase=8;phase<12;phase++) {
        sc_media::generation=phase;
        bool acted=false;
        auto stale=sc_media::Queued([&]{ acted=true; });
        sc_media::generation=16;
        auto live=sc_media::Queued([&]{ assert(sc_media::active==16); });
        std::thread worker([&]{
            assert(!sc_media::active);
            stale(); live();
            assert(!sc_media::active);
        });
        worker.join();
        assert(!acted);
        sc_media::generation=0;
    }
    for (int i=0;i<4;i++) {
        // The old generation's exact protected bytes cannot pass a new
        // generation, regardless of timestamp, SSRC reuse or activation.
        Pair prior;
        prior.live();
        size_t n;
        auto late=Pair::seal(prior.a,n);
        prior.a.stop(); prior.b.stop();
        assert(prior.a.safeToPark() && prior.b.safeToPark());
        uint8_t freshA[32]{5}, freshB[32]{6};
        Pair next(freshA,freshB);
        Buffer plain{};
        if (i==1) next.probes();
        if (i>=2) next.live();
        if (i==3) {
            size_t count;
            auto valid=Pair::seal(next.a,count);
            assert(next.b.open({valid.data(),count},plain)==sizeof(opus));
            assert(next.b.insert(99,[]{return true;}) && next.b.render());
        }
        const auto inserted=next.b.snapshot().inserted;
        plain.fill(0xcc);
        assert(!next.b.open({late.data(),n},plain));
        assert(std::ranges::all_of(plain,[](auto b){return b==0xcc;}));
        assert(!next.b.capture() && !next.b.render() && !next.b.safeToPark());
        assert(next.b.snapshot().reason==Reason::integrity && next.b.snapshot().inserted==inserted);
        assert(!next.b.insert(99,[]{assert(false);return true;}));
    }
    {
        // A real, valid Opus silence frame deliberately sent to the detector
        // without any SFrame envelope, after active insert and playout.
        Pair p; p.live();
        size_t n;
        auto x=Pair::seal(p.a,n);
        Buffer out{};
        assert(p.b.open({x.data(),n},out)==sizeof(opus));
        assert(p.b.insert(99,[]{return true;}) && p.b.render());
        assert(!p.b.open(opus,out) && p.b.snapshot().reason==Reason::integrity);
        assert(!p.b.render() && !p.b.capture() && p.b.snapshot().inserted==1);
    }
    for (int action=0; action<4; action++) {
        Pair p;
        owner=&p.a;
        assert(p.a.setTicket(8));
        sc_media::check=account;
        sc_media::generation=8;
        sc_media::Scope entering;
        bool executed=false;
        {
            sc_media::EncodedWork receipt;
            assert(receipt);
            auto task=sc_media::Queued([&, work=std::move(receipt)]() mutable {
                executed=true;
                if (action==0) {
                    size_t n;
                    Pair::seal(p.a,n,8);
                    work.Submitted();
                }
            });
            if (action==1) {
                assert(p.a.setTicket(9));
                sc_media::generation=9;
            }
            if (action!=2) task();
            assert(executed==(action==0 || action==3));
            p.a.stop();
            assert(p.a.drained()==(action==0));
        }
        const auto report=p.a.snapshot();
        assert(report.encoded==1 && report.submitted==(action==0) && report.discarded==(action!=0));
        assert(p.a.safeToPark());
        sc_media::check=nullptr;
        sc_media::generation=0;
        owner=nullptr;
    }
    static_assert(withinBytes(6,4,10) && !withinBytes(7,4,10));
    static_assert(!withinBytes(0,11,10) && !withinBytes(UINT64_MAX,1));
    static_assert(withinBytes(kBytes-1020,1020) && !withinBytes(kBytes-1019,1020));
    {
        Pair p;
        p.probes();
        assert(p.a.release());
        size_t n;
        auto x=Pair::seal(p.a,n);
        Buffer plain{};
        assert(!p.b.open({x.data(),n},plain) && !p.b.render());
        assert(p.b.release() && !p.b.open({x.data(),n},plain));
        for (unsigned i=4;i<=65536;i++) {
            x=Pair::seal(p.a,n);
            assert(Gate::counter({x.data(),n},1)==i);
            const auto len=p.b.open({x.data(),n},plain);
            assert(len==sizeof(opus) && !memcmp(plain.data(),opus,len));
            assert(p.b.insert(99,[]{return true;}));
        }
        assert(p.b.render());
        auto older=Pair::seal(p.a,n), newer=Pair::seal(p.a,n);
        assert(p.b.open({newer.data(),n},plain));
        assert(!p.b.open({older.data(),n},plain));
        assert(p.b.render());
        newer[n-1]^=1;
        plain.fill(0xcc);
        assert(!p.b.open({newer.data(),n},plain));
        assert(std::ranges::all_of(plain,[](uint8_t v){return v==0xcc;}));
        assert(!p.b.capture() && !p.b.render() && p.b.drained());
    }
    {
        Pair p;
        Buffer delayed{};
        const auto n=p.a.seal(42,opus,delayed);
        assert(n);
        // Each side needs at least two successful probe sends and opens.
        Buffer plain{},last{};
        size_t m=0;
        for(int i=0;i<2;i++) {
            last=Pair::seal(p.a,m);
            assert(!p.b.open({last.data(),m},plain));
            auto answer=Pair::seal(p.b,m);
            assert(!p.a.open({answer.data(),m},plain));
        }
        assert(p.a.beginProbeDrain() && p.b.beginProbeDrain());
        assert(!p.a.probesDrained() && p.b.probesDrained());
        assert(!p.a.seal(42,opus,plain));
        assert(!p.a.send({last.data(),m},42,[]{assert(false);return true;}));
        assert(p.a.send({delayed.data(),n},42,[&]{return !p.a.probesDrained();}));
        assert(p.a.probesDrained() && p.a.freeze()==2 && p.b.freeze()==1);
        bool called=false;
        auto unexpected=[&]{called=true;return true;};
        assert(!p.a.send({delayed.data(),n},42,unexpected));
        assert(p.a.commit(1) && p.b.commit(2) && p.a.release() && p.b.release());
        assert(!p.a.send({last.data(),m},42,unexpected));
        assert(!called && p.a.capture() && p.a.snapshot().sent==3);
    }
    // The probe drain never grants capture, switches owners, or extends a
    // lease. Test expiry, stop, a missing send, and an outstanding encoder.
    for (int action=0;action<5;++action) {
        Pair p;
        size_t n=0;
        Buffer scratch{};
        for (int i=0;i<2;++i) {
            Pair::seal(p.a,n);
            auto response=Pair::seal(p.b,n);
            assert(!p.a.open({response.data(),n},scratch));
        }
        if (action==2) assert(p.a.seal(42,opus,scratch));
        assert(p.a.setTicket(8) && p.a.beginEncoded(8));
        assert(p.a.beginProbeDrain() && !p.a.probesDrained());
        assert(!p.a.beginEncoded(8) && !p.a.seal(42,opus,scratch,8));
        if (action==0) tick+=kSecond/10;
        if (action==1) p.a.stop();
        if (action==3) assert(!p.a.beginProbeDrain());
        assert(p.a.finishEncoded(8,false));
        assert(p.a.probesDrained()==(action==4));
        assert(bool(p.a.freeze())==(action==4));
        assert(!p.a.capture() && !p.a.render());
        if (action==0) assert(p.a.snapshot().reason==Reason::expired);
    }
    // A decoder must consume exactly its own current admission. An earlier
    // unused open, a replay, or a second worker must not grant another insert.
    for (int i=0;i<4;++i) {
        Pair p; p.live();
        size_t n;
        auto x=Pair::seal(p.a,n);
        Buffer out{};
        assert(p.b.open({x.data(),n},out));
        bool acted=false;
        auto refuse=[&] {
            assert(!p.b.insert(99,[&]{acted=true;return true;}));
        };
        if (i==0) {
            assert(!p.b.open({x.data(),n},out));
            refuse();
        } else if (i==1) {
            std::thread another(refuse);
            another.join();
        } else if (i==2) {
            x=Pair::seal(p.a,n);
            assert(p.b.open({x.data(),n},out));
            assert(p.b.insert(99,[]{return true;}));
            refuse();
        } else {
            assert(!p.b.insert(99,[&]{refuse();return true;}));
        }
        assert(!acted && p.b.drained() && !p.b.safeToPark());
    }
    for(int i=0;i<9;i++) {
        Pair p;
        p.live();
        Buffer plain{};
        size_t n;
        auto x=Pair::seal(p.a,n);
        switch(i) {
        case 0: x[0]=0x23; break;
        case 1: x[1]^=1;break;
        case 2: n--;break;
        case 3: x[0]=0x18;x[1]=3;break;
        case 4: x[0]=0x90;break;
        case 5: tick+=4*kSecond;break;
        case 6: assert(!p.b.endpoint(true,&dec,42)); break;
        case 7: assert(!p.b.attach(&enc,&dec,trailer));break;
        case 8: p.b.stop();break;
        }
        assert(!p.b.open({x.data(),n},plain));
        assert(p.b.drained() && !p.b.capture() && !p.b.render());
    }
    {
        Pair p; p.live();
        size_t n;
        auto x=Pair::seal(p.a,n);
        bool called=false;
        x[n-1]^=1;
        assert(!p.a.send({x.data(),n},42,[&]{called=true;return true;}));
        assert(!called && p.a.drained());
    }
    for(int i=0;i<100;i++) {
        Pair p; p.live();
        Buffer x{}; auto n=p.a.seal(42,opus,x);
        std::barrier fence{2};
        std::thread task([&]{
            assert(!p.a.send({x.data(),n},42,[&]{
                fence.arrive_and_wait();
                fence.arrive_and_wait();
                return true;
            }));
        });
        fence.arrive_and_wait();
        p.a.stop();
        assert(!p.a.drained() && !p.a.capture() && !p.a.render());
        fence.arrive_and_wait();
        task.join();
        assert(p.a.drained() && !p.a.safeToPark() && !p.a.seal(42,opus,x));
        assert(p.a.snapshot().reason==Reason::late);
    }
    for (int i=0;i<100;i++) {
        Pair p; p.live();
        size_t n;
        auto x=Pair::seal(p.a,n);
        Buffer out{};
        std::barrier fence{2};
        std::thread task([&]{
            assert(p.b.open({x.data(),n},out));
            assert(!p.b.insert(99,[&]{
                fence.arrive_and_wait();
                fence.arrive_and_wait();
                return true;
            }));
        });
        fence.arrive_and_wait();
        p.b.stop();
        assert(!p.b.safeToPark() && !p.b.drained());
        fence.arrive_and_wait();
        task.join();
        assert(p.b.drained() && !p.b.safeToPark() && p.b.snapshot().reason==Reason::late);
    }
    for(int i=0;i<6;i++) {
        Gate a(keyA,keyB,1,clockNow()+30*kSecond,clockNow);
        assert(a.attach(&enc,&dec,trailer));
        if(i) assert(a.bind(true,&enc,42));
        if(i==2) assert(!a.bind(true,&enc,42));
        if(i==3) assert(!a.bind(false,&enc,99));
        if(i==4) assert(!a.bind(false,&dec,0));
        if(i==5) assert(!a.endpoint(false,&dec,99));
        assert(!a.arm() && a.drained() && !a.safeToPark());
    }
    {
        RealtimeFence r;
        r.publish(11,100,80,false);
        assert(r.allows(11,false,79) && !r.allows(11,true,79));
        assert(!r.allows(10,false,79) && !r.allows(11,false,80));
        r.publish(11,100,190,true);
        assert(r.allows(11,true,99) && !r.allows(11,true,100));
        r.revoke(8);
        r.publish(11,500,500,true);
        assert(!r.allows(11,true,1));
        r.publish(19,200,300,true);
        r.revoke(11);
        assert(r.allows(19,true,199) && !r.allows(11,true,199));
        std::atomic<bool> done{false};
        std::thread reader([&]{
            while (!done) {
                assert(!r.allows(11,true,9));
                assert(!r.allows(19,true,300));
            }
        });
        for (int i=0; i<10000; ++i) r.publish(19,200,300,i%2);
        r.revoke(19);
        done=true;
        reader.join();
        assert(!r.allows(19,false,1));
    }
    {
        Pair p; p.live();
        p.a.stop();
        p.a.invalidate();
        assert(p.a.safeToPark());
        p.b.invalidate();
        p.b.stop();
        assert(!p.b.safeToPark() && p.b.snapshot().reason==Reason::binding);
    }
    // The exact LiveKit silence indicator can never authorize playback.
    for (int i=0;i<5;++i) {
        Pair p; p.live();
        Buffer out{}, input{};
        std::copy_n(opus,sizeof(opus),input.data());
        std::copy_n(trailer,sizeof(trailer),input.data()+80);
        if (i!=0) input[std::array<int,4>{0,1,79,82}[i-1]] ^= 1;
        assert(!p.b.open({input.data(),80+sizeof(trailer)},out));
        const auto state=p.b.snapshot();
        assert(state.blank==(i==0) && !p.b.render() && state.inserted==0);
        assert(i ? state.reason==Reason::integrity : state.reason==Reason::none);
    }
    {
        Pair p; p.live();
        size_t n;
        auto x=Pair::seal(p.a,n);
        assert(p.a.send({x.data(),n},42,[]{return true;}));
        assert(p.a.snapshot().repeats==1 && p.a.snapshot().sent==4);
        for(int i=0;i<64;++i) Pair::seal(p.a,n);
        assert(!p.a.send({x.data(),sizeof(opus)+17},42,[]{assert(false);return true;}));
        assert(p.a.capture());
        assert(!p.a.seal(66,opus,x) && p.a.drained());
    }
    {
        Pair p; p.live();
        uint8_t wrong[32]{7};
        Gate b(keyB,wrong,2,clockNow()+30*kSecond,clockNow);
        assert(b.attach(&enc,&dec,trailer) && b.bind(true,&enc,42) && b.bind(false,&dec,99) && b.arm());
        size_t n;
        auto x=Pair::seal(p.a,n);
        Buffer plain{};
        assert(!b.open({x.data(),n},plain) && b.snapshot().reason==Reason::integrity);
        assert(!b.arm() && !b.capture() && !b.render());
    }
    for (int i=0;i<4;i++) {
        Pair p; p.live();
        Buffer x{}, out{};
        auto n=p.a.seal(42,opus,x);
        assert(n && p.b.open({x.data(),n},out));
        auto& g=i%2 ? p.b : p.a;
        assert(g.renew(clockNow()+kSecond));
        auto complete=[&] {
            tick+=kSecond;
            return i<2;
        };
        assert(!(i%2 ? g.insert(99,complete) : g.send({x.data(),n},42,complete)));
        assert(g.drained() && !g.safeToPark());
        assert(g.snapshot().reason==(i<2 ? Reason::late : Reason::expired));
    }
    {
        Pair p; p.live();
        // Even an unbroken sequence of short authorizations cannot renew
        // a single generation past its absolute lifetime.
        for (uint64_t i=0;i<kLifetime/kSecond;++i) {
            size_t n;
            Buffer plain{};
            auto a=Pair::seal(p.a,n);
            assert(p.b.open({a.data(),n},plain) && p.b.insert(99,[]{return true;}));
            auto b=Pair::seal(p.b,n);
            assert(p.a.open({b.data(),n},plain) && p.a.insert(99,[]{return true;}));
            for (auto* g : {&p.a,&p.b}) {
                assert(g->confirmDuplex(clockNow(),i+4,i+1));
                if (i%20==0) assert(g->renew(clockNow()+kLease));
            }
            tick+=kSecond;
        }
        assert(!p.a.renew(clockNow()+kLease));
        assert(p.a.snapshot().reason==Reason::expired && p.a.drained());
    }
#ifdef SC_EXHAUST
    {
        Pair p; p.live();
        Buffer out{},plain{};
        // Same Opus bytes every time. No RTP timestamp is an IV input.
        for (uint64_t i=3;i<kFrames;++i) {
            size_t n=p.a.seal(42,opus,out);
            assert(n && Gate::counter({out.data(),n},1)==i);
            assert(p.b.open({out.data(),n},plain)==sizeof(opus));
            assert(p.b.insert(99,[]{return true;}));
        }
        assert(p.a.snapshot().sealed==kFrames);
        assert(!p.a.seal(42,opus,out) && p.a.snapshot().reason==Reason::limit);
        // One missing probe on b. The first replay uses the last allowed
        // open attempt. The next attempt retires the receiver.
        assert(!p.b.open({out.data(),sizeof(opus)+20},plain));
        assert(p.b.snapshot().replay==1 && p.b.render());
        assert(!p.b.open({out.data(),sizeof(opus)+20},plain));
        assert(!p.b.render() && p.b.snapshot().reason==Reason::limit);
        std::cout << "Full budget of " << kFrames << " seals and opens enforced" << std::endl;
    }
#endif
    std::cout << "Protected gate: missing keys, stale workers, previous generation, clear Opus, counters, replay, missing probe, early media, tamper, 200 retirements, endpoint receipts, real-time fence passed\n";
}
