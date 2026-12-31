#include "GateFixture.hpp"
#include <TargetConditionals.h>
#if !TARGET_OS_SIMULATOR
#error "Simulator only"
#endif
extern "C" size_t sc_test_pack(uint8_t*,size_t,const uint8_t*,size_t,uint32_t,uint32_t,uint16_t);
extern "C" size_t sc_test_parse(uint8_t*,size_t,const uint8_t*,size_t,uint32_t,uint32_t,uint16_t);

static Buffer hop(Bytes frame, uint32_t source, uint32_t stamp, uint16_t seq) {
    std::array<uint8_t,1400> packet{};
    auto length=sc_test_pack(packet.data(),packet.size(),frame.data(),frame.size(),source,stamp,seq);
    assert(length==frame.size()+12);
    Buffer parsed{};
    assert(!sc_test_parse(parsed.data(),parsed.size(),packet.data(),11,source,stamp,seq));
    assert(sc_test_parse(parsed.data(),parsed.size(),packet.data(),length,source,stamp,seq)==frame.size());
    assert(std::equal(frame.begin(),frame.end(),parsed.begin()));
    return parsed;
}

int main() {
    // Include wrap, an identical timestamp, a backwards reset, and a
    // half-range jump. SFrame counters come from the gate, never from RTP.
    constexpr uint32_t stamps[]{0xfffff880u,0xfffffc40u,0,960,960,30,0x8000001eu,0,30,0xffffffffu,0,30};
    for (bool reverse : {false,true}) {
        Pair pair; pair.live();
        auto& sender=reverse ? pair.b : pair.a;
        auto& remote=reverse ? pair.a : pair.b;
        Buffer sealed{},out{};
        for (size_t i=0;i<std::size(stamps);++i) {
            auto n=sender.seal(42,opus,sealed);
            const auto seq=static_cast<uint16_t>(65534+i);
            const Bytes bytes{sealed.data(),n};
            assert(n && Gate::counter(bytes,reverse ? 2 : 1)==i+3);
            auto ingress=hop(bytes,42,stamps[i],seq);
            auto send=[&]{return sender.send({ingress.data(),n},42,[]{return true;});};
            assert(send());
            // The forwarding hop may change all the outer RTP fields.
            auto forwarded=hop({ingress.data(),n},99,stamps[std::size(stamps)-i-1],seq+91);
            assert(remote.open({forwarded.data(),n},out)==sizeof(opus));
            assert(!memcmp(out.data(),opus,sizeof(opus)));
            assert(remote.insert(99,[]{return true;}));
            assert(send());
            auto retry=hop(bytes,99,0,0);
            assert(!remote.open({retry.data(),n},out));
            assert(remote.snapshot().inserted==i+1 && remote.snapshot().replay==i+1);
            assert(remote.render());
        }
        assert(sender.snapshot().repeats==std::size(stamps));
        auto clear=hop(opus,99,0,0);
        assert(!remote.open({clear.data(),sizeof(opus)},out));
        assert(remote.snapshot().reason==Reason::integrity && !remote.capture() && !remote.render());
    }
    std::cout << "Pinned RTP codec: 24 fresh, 24 retries, two clear controls, wrap and reset passed\n";
}
