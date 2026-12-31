#import "Media.h"
#import <LiveKitWebRTC/LiveKitWebRTC.h>
#include "Install.h"
#include "Gate.hpp"
#include "../RTC/Fence.hpp"
#include <mach/mach_time.h>

@interface LKRTCRtpSender (SecureCom)
+ (BOOL)scInstallProtection:(sc_media::Check)check
                    perform:(sc_media::Invoke)invoke
                    prepare:(sc_media::Prepare)prepare
                  transform:(sc_media::Transform)transform
                     ticket:(uint64_t)ticket;
- (BOOL)scBindReceiver:(LKRTCRtpReceiver*)receiver ticket:(uint64_t)ticket trailer:(NSData*)trailer;
@end

namespace {
using namespace protected_audio;
using Shared = std::shared_ptr<Gate>;
uint64_t continuous() {
    static const auto scale=[] {
        mach_timebase_info_data_t value;
        mach_timebase_info(&value);
        return value;
    }();
    return uint64_t(__uint128_t(mach_continuous_time())*scale.numer/scale.denom);
}
Bytes bytes(NSData* data) { return {static_cast<const uint8_t*>(data.bytes),data.length}; }

// One WebRTC audio device per process. Never reuse a ticket, including on
// phase changes, or keep a terminated call alive through the global registry.
std::mutex registry;
RealtimeFence audioFence;
std::weak_ptr<Gate> participant;
uint64_t ticket=0;
Shared lookup(uint64_t entered, bool sameOwner=false) {
    std::lock_guard guard(registry);
    const bool matches=sameOwner ? (entered>>3)==(ticket>>3) : entered==ticket;
    return entered && matches ? participant.lock() : Shared{};
}
bool check(sc_media::Event event, uint64_t entered, const void* instance, uint32_t source) {
    if (event==sc_media::kCapture || event==sc_media::kPlayout)
        return audioFence.allows(entered,event==sc_media::kPlayout,continuous());
    const bool encoded=event==sc_media::kEncoded || event==sc_media::kEncodedDrop ||
                       event==sc_media::kSubmitted;
    auto gate=lookup(entered,encoded);
    if (!gate) return false;
    if (event==sc_media::kEncoded) return gate->beginEncoded(entered);
    if (encoded) return gate->finishEncoded(entered,event==sc_media::kSubmitted);
    switch (event) {
        case sc_media::kBindSender: return gate->bind(true,instance,source);
        case sc_media::kBindReceiver: return gate->bind(false,instance,source);
        case sc_media::kEncoder: return gate->endpoint(true,instance,source);
        case sc_media::kDecoder: return gate->endpoint(false,instance,source);
        default: gate->invalidate(); return false;
    }
}
bool perform(sc_media::Event event, uint64_t entered, const uint8_t* data, size_t n,
             uint32_t source, bool (*action)(void*), void* arg) {
    auto gate=lookup(entered);
    if (!gate || !action) return false;
    auto run=[&] { return action(arg); };
    if (event==sc_media::kSend && data) return gate->send({data,n},source,run);
    if (event==sc_media::kInsert && !data && !n) return gate->insert(source,run);
    gate->stop(Reason::binding);
    return false;
}
// All buffers are borrowed for one synchronous call. WebRTC constructs
// and destroys its frame interfaces internally, using its own C++ ABI.
static_assert(kMaxOpus==sc_media::kMaxAudio && kMaxWire-kMaxOpus==sc_media::kMaxOverhead);
bool prepare(uint64_t entered, const void* tx, const void* rx, const uint8_t* trailer, size_t n) {
    auto gate=lookup(entered);
    if (!gate || !trailer || !n || n>128) return false;
    try { return gate->attach(tx,rx,{trailer,n}); }
    catch (...) { gate->stop(Reason::internal); return false; }
}
size_t transform(uint64_t entered, bool outgoing, uint32_t ssrc, const uint8_t* input,
                 size_t size, uint8_t* dest, size_t capacity) {
    auto gate=lookup(entered);
    if (!gate) return 0;
    if (!input || !size || !dest || !capacity || outgoing!=(ssrc!=0)) {
        gate->stop(Reason::binding);
        return 0;
    }
    try {
        return outgoing ? gate->seal(ssrc,{input,size},{dest,capacity},entered)
                        : gate->open({input,size},{dest,capacity},entered);
    } catch (...) { gate->stop(Reason::internal); return 0; }
}
bool issue(const Shared& gate, bool initial=false) {
    std::lock_guard guard(registry);
    auto old=participant.lock();
    // Three low bits identify an activation phase within one owner.
    const auto next=initial ? ((ticket >> 3)+1)<<3 : ticket+1;
    if ((initial ? (old && !old->drained()) : old!=gate) || next<=ticket ||
        !gate->setTicket(next) ||
        ![LKRTCRtpSender respondsToSelector:@selector(scInstallProtection:perform:prepare:transform:ticket:)] ||
        ![LKRTCRtpSender scInstallProtection:check perform:perform prepare:prepare transform:transform ticket:next]) {
        gate->stop(Reason::binding);
        return false;
    }
    ticket=next;
    participant=gate;
    return true;
}

}

uint64_t SCMediaClock(void) { return continuous(); }
struct SCMedia { Shared gate; };
SCMedia *sc_media_create(const uint8_t local[32], const uint8_t remote[32],
                         unsigned slot, uint64_t deadline) {
    try {
        auto g=std::make_shared<Gate>(Bytes{local,32},Bytes{remote,32},slot,deadline,continuous,&audioFence);
        if (g->snapshot().reason!=Reason::none) return nullptr;
        return new SCMedia{std::move(g)};
    } catch (...) { return nullptr; }
}

@implementation SCProtectedGate {
    Shared _gate;
    std::atomic<bool> _claimed;
    __weak LKRTCRtpSender *_sender;
    __weak LKRTCRtpReceiver *_receiver;
}
- (instancetype)initWithPeer:(SCPeer*)peer generation:(uint32_t)n context:(NSData*)context
                    recovery:(NSData*)recovery deadline:(uint64_t)ns {
    if (!(self=[super init]) || !ns) return nil;
    const auto g=bytes(context), r=bytes(recovery);
    std::unique_ptr<SCMedia> result(sc_install(peer,n,g.data(),g.size(),r.data(),r.size(),ns));
    if (!result) return nil;
    _gate=std::move(result->gate);
    _claimed=false;
    return self;
}
- (void)dealloc { if (_gate) _gate->stop(); }
- (BOOL)reserve { return issue(_gate,true); }
- (BOOL)attachSender:(id)sender receiver:(id)receiver trailer:(NSData*)trailer {
    if (_claimed.exchange(true) || ![sender isKindOfClass:LKRTCRtpSender.class] ||
        ![receiver isKindOfClass:LKRTCRtpReceiver.class] ||
        ![sender respondsToSelector:@selector(scBindReceiver:ticket:trailer:)]) {
        _gate->stop(Reason::binding);
        return NO;
    }
    uint64_t entered=0;
    {
        std::lock_guard guard(registry);
        if (participant.lock()==_gate) entered=ticket;
    }
    if (!entered || (entered&7)) { _gate->stop(Reason::binding); return NO; }
    _sender=sender;
    _receiver=receiver;
    if (![sender scBindReceiver:receiver ticket:entered trailer:trailer] ||
        !_gate->bound() || ![self matchesSender:sender receiver:receiver]) {
        _gate->stop(Reason::binding);
        return NO;
    }
    return YES;
}
- (BOOL)matchesSender:(id)sender receiver:(id)receiver {
    if (sender && receiver && _sender==sender && _receiver==receiver &&
        _gate->snapshot().reason==Reason::none) return YES;
    _gate->stop(Reason::binding);
    return NO;
}
- (BOOL)arm { return _gate->arm() && issue(_gate); }
- (BOOL)ready { return _gate->ready(); }
- (BOOL)beginProbeDrain { return _gate->beginProbeDrain(); }
- (BOOL)probesDrained { return _gate->probesDrained(); }
- (NSNumber*)freeze {
    auto value=_gate->freeze();
    return value && issue(_gate) ? @(*value) : nil;
}
- (BOOL)commit:(uint64_t)last { return _gate->commit(last); }
- (BOOL)releaseInput { return issue(_gate) && _gate->release(); }
- (BOOL)renew:(uint64_t)ns { return _gate->renew(ns); }
- (BOOL)shorten:(uint64_t)ns { return _gate->shorten(ns); }
- (BOOL)confirmDuplex:(uint64_t)since sent:(uint64_t)sent inserted:(uint64_t)inserted {
    return _gate->confirmDuplex(since,sent,inserted);
}
- (BOOL)permitsCapture { return _gate->capture(); }
- (BOOL)permitsRender { return _gate->render(); }
- (BOOL)beginPause { return _gate->beginPause(); }
- (BOOL)finishPause { return _gate->finishPause(); }
- (void)stop { _gate->stop(); }
- (void)invalidate { _gate->invalidate(); }
- (BOOL)safeToPark { return _gate->safeToPark(); }
- (BOOL)stopped { return _gate->snapshot().reason==Reason::stopped; }
- (BOOL)drained { return _gate->drained(); }
- (NSUInteger)failure { return NSUInteger(_gate->snapshot().reason); }
- (uint64_t)encodedFrames { return _gate->snapshot().encoded; }
- (uint64_t)submittedFrames { return _gate->snapshot().submitted; }
- (uint64_t)discardedEncodes { return _gate->snapshot().discarded; }
- (uint64_t)protectedFrames { return _gate->snapshot().sealed; }
- (uint64_t)sentFrames { return _gate->snapshot().sent; }
- (uint64_t)receivedFrames { return _gate->snapshot().received; }
- (uint64_t)acceptedProbes { return _gate->snapshot().probes; }
- (uint64_t)decodedFrames { return _gate->snapshot().inserted; }
- (uint64_t)discardedFrames {
    auto c=_gate->snapshot();
    return c.ignored+c.replay+c.blank;
}
@end
