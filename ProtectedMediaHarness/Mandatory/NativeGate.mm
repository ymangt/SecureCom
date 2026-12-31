#import "NativeGate.h"
#import <LiveKitWebRTC/LiveKitWebRTC.h>
#import "RTCRtpSender+Native.h"
#import "RTCRtpReceiver+Native.h"
#include "api/make_ref_counted.h"
#include "SFrameGate.hpp"
#include <mach/mach_time.h>
#include <memory>
#include <sys/resource.h>

// Present only on the optional source-built fixture framework.
@interface LKRTCRtpSender (SCFixture)
+ (void)scSetAudioFixture:(bool (*)(unsigned, const uint8_t*, size_t, uint32_t, uint64_t))check
                   invoke:(bool (*)(unsigned, const uint8_t*, size_t, uint32_t, uint64_t, bool (*)(void*), void*))invoke
               generation:(uint64_t)generation;
@end

namespace {
using namespace fixture;
enum class Trial { ordinary, duplicate, changed, shortened, serverBlank };
uint64_t cpuUs() {
    rusage u{};
    getrusage(RUSAGE_SELF,&u);
    return uint64_t(u.ru_utime.tv_sec+u.ru_stime.tv_sec)*1000000+
        u.ru_utime.tv_usec+u.ru_stime.tv_usec;
}
using Shared = std::shared_ptr<Gate>;
std::mutex endpointMutex;
std::weak_ptr<Gate> endpoint;
uint64_t generation=0;
bool observe(unsigned event, const uint8_t* data, size_t size, uint32_t source, uint64_t entered) {
    Shared gate;
    {
        std::lock_guard lock(endpointMutex);
        if (entered!=generation) return false;
        gate=endpoint.lock();
    }
    if (!gate) return false;
    try { return gate->boundary(event,{data,size},source); }
    catch (...) { gate->stop(Stop::internal); return false; }
}
bool perform(unsigned event, const uint8_t* data, size_t size, uint32_t source, uint64_t entered,
             bool (*action)(void*), void* context) {
    Shared gate;
    {
        std::lock_guard lock(endpointMutex);
        if (entered!=generation) return false;
        gate=endpoint.lock();
    }
    if (!gate || !action) return false;
    try { return gate->perform(event,{data,size},source,[&]{ return action(context); }); }
    catch (...) { gate->stop(Stop::internal); return false; }
}
uint64_t continuous() {
    static const auto tb=[] { mach_timebase_info_data_t t; mach_timebase_info(&t); return t; }();
    return uint64_t(__uint128_t(mach_continuous_time())*tb.numer/tb.denom);
}
Bytes view(NSData *data) { return {static_cast<const uint8_t *>(data.bytes), data.length}; }
NSString *encoded(const std::vector<uint8_t>& bytes) {
    return [[NSData dataWithBytes:bytes.data() length:bytes.size()] base64EncodedStringWithOptions:0];
}

class Encryptor : public webrtc::FrameEncryptorInterface {
    Shared gate;
public:
    explicit Encryptor(Shared g) : gate(std::move(g)) {}
    size_t GetMaxCiphertextByteSize(webrtc::MediaType, size_t n) override {
        return std::min(n,kMaxOpus)+sframe::Context::max_overhead;
    }
    int Encrypt(webrtc::MediaType type, uint32_t ssrc, Bytes aad, Bytes plain,
                Output out, size_t* written) override {
        *written=0;
        if (type!=webrtc::MediaType::AUDIO || !aad.empty()) {
            gate->stop(Stop::config); return 1;
        }
        try { *written=gate->seal(ssrc,plain,out); }
        catch (...) { gate->stop(Stop::internal); }
        return *written ? 0 : 1;
    }
};

class Decryptor : public webrtc::FrameDecryptorInterface {
    Shared gate;
public:
    Trial trial;
    std::atomic<bool> injected{false};
    std::vector<uint8_t> blank;
    Decryptor(Shared g,Trial mode,Bytes trailer) : gate(std::move(g)),trial(mode) {
        if (trial==Trial::serverBlank) {
            blank.resize(80,0);
            blank[0]=0xf8; blank[1]=0xff; blank[2]=0xfe;
            blank.insert(blank.end(),trailer.begin(),trailer.end());
        }
    }
    size_t GetMaxPlaintextByteSize(webrtc::MediaType, size_t n) override { return std::min(n,kMaxWire); }
    Result Decrypt(webrtc::MediaType type, const std::vector<uint32_t>&, Bytes aad,
                   Bytes wire, Output out) override {
        if (type!=webrtc::MediaType::AUDIO || !aad.empty()) {
            gate->stop(Stop::config); return {Status::kFailedToDecrypt,0};
        }
        size_t n=0;
        bool invalid=false;
        try {
            if (trial!=Trial::ordinary && wire.size()>18 &&
                gate->snapshot().delivered>=12 && !injected.exchange(true)) {
                if (trial==Trial::changed || trial==Trial::shortened) {
                    std::vector<uint8_t> input(wire.begin(),wire.end());
                    if (trial==Trial::changed) {
#if defined(SC_GCM_REFERENCE)
                        if (input.size()<31) { gate->stop(Stop::internal); return {Status::kFailedToDecrypt,0}; }
                        input[input.size()-15]^=1;
#else
                        input.back()^=1;
#endif
                    } else input.pop_back();
                    if (gate->open(input,out,&invalid,wire) || !invalid) gate->stop(Stop::internal);
                    return {Status::kFailedToDecrypt,0};
                }
                if (trial==Trial::serverBlank && (gate->open(blank,out,&invalid) || invalid))
                    gate->stop(Stop::internal);
                n=gate->open(wire,out,&invalid);
                if (trial==Trial::duplicate) {
                    std::array<uint8_t,kMaxWire> scratch{};
                    if (!n || gate->open(wire,scratch,&invalid) || invalid) {
                        gate->stop(Stop::internal);
                        return {Status::kFailedToDecrypt,0};
                    }
                }
            } else n=gate->open(wire,out,&invalid);
        }
        catch (...) { invalid=true; gate->stop(Stop::internal); }
        return {n ? Status::kOk : invalid ? Status::kFailedToDecrypt : Status::kRecoverable,n};
    }
};
}

@implementation SCNativeGate {
    Shared _gate;
    NSData *_trailer;
    Trial _trial;
    uint64_t _started;
    // Only accessed synchronously on the SDK's RTC executor.
    __weak LKRTCRtpSender *_sender;
    __weak LKRTCRtpReceiver *_receiver;
    std::atomic<bool> _claimed, _bound;
}
- (instancetype)initWithSend:(NSData *)send receive:(NSData *)receive slot:(NSUInteger)slot
                     trailer:(NSData *)trailer lifetimeMs:(NSUInteger)ms {
    if (!(self=[super init]) || !ms || ms>60000 || (slot!=1 && slot!=2)) return nil;
    _claimed=false; _bound=false;
    _trailer=[trailer copy];
    try {
        _gate=std::make_shared<Gate>(view(send),view(receive),unsigned(slot),view(trailer),
                                    continuous()+ms*1000000,continuous);
        if (_gate->snapshot().reason!=Stop::none) return nil;
    } catch (...) { return nil; }
    return self;
}
- (BOOL)configureTrial:(NSString *)trial {
    if (!_bound) return NO;
    const auto network=[trial isEqual:@"reorder"] ? Transport::reorder :
                       [trial isEqual:@"nack"] ? Transport::nack :
                       [trial isEqual:@"blackout"] ? Transport::blackout : Transport::normal;
    const bool measure=[trial isEqual:@"markers"] || [trial isEqual:@"impaired"] ||
                       network==Transport::reorder || network==Transport::nack;
    const unsigned queued=[trial isEqual:@"encoderJob"] ? 1 :
                          [trial isEqual:@"workerJob"] ? 2 : [trial isEqual:@"networkJob"] ? 3 : 0;
    return _gate->configure(measure,[trial isEqual:@"impaired"],[trial isEqual:@"probeLoss"] || [trial hasSuffix:@"Erased"],network,queued,
                            !measure && ![trial isEqual:@"serverBlank"] &&
                            ![trial isEqual:@"loss"] && ![trial isEqual:@"probeLoss"] &&
                            ![trial isEqual:@"duplicate"] && ![trial isEqual:@"blank"]);
}
- (void)setTestMode:(NSString *)mode {
    if (_claimed) { _gate->stop(Stop::config); return; }
    if ([mode isEqual:@"duplicate"]) _trial=Trial::duplicate;
    if ([mode isEqual:@"changed"]) _trial=Trial::changed;
    if ([mode isEqual:@"shortened"]) _trial=Trial::shortened;
    if ([mode isEqual:@"blank"]) _trial=Trial::serverBlank;
}
- (void)dealloc { if (_gate) _gate->stop(); }
- (BOOL)attachSender:(id)sender receiver:(id)receiver {
    if (_claimed.exchange(true) || ![sender isKindOfClass:LKRTCRtpSender.class] ||
        ![receiver isKindOfClass:LKRTCRtpReceiver.class] ||
        ![sender respondsToSelector:@selector(setFrameEncryptor:)] ||
        ![receiver respondsToSelector:@selector(setFrameDecryptor:)]) {
        _gate->stop(Stop::config); return NO;
    }
    if ([LKRTCRtpSender respondsToSelector:@selector(scSetAudioFixture:invoke:generation:)]) {
        std::lock_guard lock(endpointMutex);
        // A replacement may not drain an active session under the registry lock.
        if (auto old=endpoint.lock(); old && !old->isDrained()) return NO;
        if (!_gate->observeBoundaries()) return NO;
        endpoint=_gate;
        [LKRTCRtpSender scSetAudioFixture:observe invoke:perform generation:++generation];
    }
    _sender=sender; _receiver=receiver;
    [_sender setFrameEncryptor:webrtc::make_ref_counted<Encryptor>(_gate)];
    [_receiver setFrameDecryptor:webrtc::make_ref_counted<Decryptor>(_gate,_trial,view(_trailer))];
    _bound=true;
    return YES;
}
- (BOOL)matchesSender:(id)sender receiver:(id)receiver {
    if (_bound && _sender && _receiver && sender==_sender && receiver==_receiver) return YES;
    _gate->stop(Stop::config);
    return NO;
}
- (BOOL)detachForTest:(BOOL)outbound {
    if (!_bound || !_sender || !_receiver || _gate->allows(false)) return NO;
    if (outbound) [_sender setFrameEncryptor:nullptr];
    else [_receiver setFrameDecryptor:nullptr];
    return YES;
}
- (BOOL)arm { return _gate->arm(_bound.load(),true); }
- (NSNumber *)freeze {
    auto last=_gate->freeze();
    return last ? @(*last) : nil;
}
- (NSData *)probeIV {
    const auto bytes=_gate->probeIV();
    return [NSData dataWithBytes:bytes.data() length:bytes.size()];
}
- (BOOL)activate:(uint64_t)peerLast iv:(NSData *)iv {
    return _gate->activate(peerLast,true,true,view(iv));
}
- (BOOL)commitReceive { return _gate->commitReceive(); }
- (BOOL)releaseInputWithLoss:(BOOL)loss { _started=cpuUs(); return _gate->releaseInput(loss); }
- (BOOL)pauseNext:(unsigned)site { return _gate->pauseNext(site); }
- (BOOL)drain { return _gate->drain(); }
- (BOOL)permitsCapture { return _gate->allows(false); }
- (BOOL)permitsRender { return _gate->allows(true); }
- (void)stop { _gate->stop(); }
- (NSDictionary *)counts {
    auto c=_gate->snapshot();
    return @{@"attempts":@(c.attempts),@"sealed":@(c.sealed),@"received":@(c.received),
             @"opened":@(c.opened),@"delivered":@(c.delivered),@"probes":@(c.probeOpens),
             @"silence":@(c.silence),@"replay":@(c.replay),@"ignored":@(c.ignored),
             @"blocked":@(c.blocked),@"reason":@(int(c.reason)),@"instrumented":@(c.instrumented),
             @"joinedSend":@(c.joinedSend),@"joinedInsert":@(c.joinedInsert),@"drainTimeout":@(c.drainTimeout),
             @"discarded":@(c.discarded),@"transitioned":@(c.transitioned),
             @"encoded":@(c.encoded),@"encoderDrops":@(c.encoderDrops),@"network":@(c.network),
             @"repeats":@(c.repeats),@"neteq":@(c.neteq),@"capture":@(c.capture),@"render":@(c.render),
             @"captureMute":@(c.captureMute),@"renderMute":@(c.renderMute),@"zero":@(c.verifiedZero),
             @"networkDrops":@(c.networkDrops),@"decoderDrops":@(c.decoderDrops),
             @"sent":@(c.sent),@"inserted":@(c.inserted),@"late":@(c.late),
             @"paused":@(c.paused),@"resumedClosed":@(c.resumedClosed),
             @"disrupted":@(c.disrupted),@"returned":@(c.returned),@"blanks":@(c.blanks),
             @"feedback":@(c.feedback),@"parked":@(c.parked),@"rejected":@(c.rejected),@"stallMs":@(c.stallMs),
             @"oldWork":@(c.oldWork),@"postLoss":@(c.postLoss),
             @"missingSender":@(c.missingSender),@"missingReceiver":@(c.missingReceiver)};
}
- (NSDictionary *)takeMeasurements {
    auto m=_gate->takeMeasurements();
    if (!m.sampled) return @{};
    rusage u{};
    getrusage(RUSAGE_SELF,&u);
    auto delta=[&](size_t i){return @(m.last[i]-m.first[i]);};
    auto times=[](const std::vector<uint64_t>& values){
        NSMutableArray* result=[NSMutableArray array];
        for (auto t:values) [result addObject:@(t)];
        return result;
    };
    return @{@"cpuUs":@(cpuUs()-_started),@"rss":@(u.ru_maxrss),@"start":@(m.activated),
             @"concealedAt":times(m.concealedAt),@"concealedSamples":times(m.concealedSamples),
             @"lateWire":encoded(m.lateWire),@"lateCounter":@(m.lateCounter),
             @"concealed":delta(0),@"events":delta(1),@"delay":delta(2),@"samples":delta(3),
             @"interruptions":delta(4),@"interruptionMs":delta(5),@"input":encoded(m.capture),
             @"output":encoded(m.render),@"inputTimes":times(m.captureTimes),@"outputTimes":times(m.renderTimes)};
}
- (NSDictionary *)takeReceipts {
    auto r=_gate->takeReceipts();
    if (!r || r->overflow) return @{};
    NSMutableArray* packets=[NSMutableArray array], *arrivals=[NSMutableArray array], *refused=[NSMutableArray array];
    for (const auto& p:r->network)
        [packets addObject:@[@(p.source),@(p.sequence),@(p.dropped)]];
    for (const auto& p:r->arrivals)
        [arrivals addObject:@[encoded(p.wire),@(p.sequence),@(p.missing)]];
    for (const auto& p:r->refused)
        [refused addObject:@[encoded(p.wire),@(p.authentication)]];
    return @{@"network":packets,@"arrivals":arrivals,@"refused":refused};
}
- (NSArray *)takeRecords {
    NSMutableArray *rows=[NSMutableArray array];
    for (const auto& r : _gate->take()) {
        [rows addObject:@{@"out":@(r.outbound),@"probe":@(r.probe),@"counter":@(r.counter),
                         @"senderSource":@(r.senderSource),@"senderTimestamp":@(r.senderTimestamp),
                         @"queuedAt":@(r.queuedAt),@"pacedAt":@(r.pacedAt),
                         @"start":@(r.start),@"finish":@(r.finish),@"opus":encoded(r.opus),
                         @"wire":encoded(r.wire),@"passes":@(r.passes),@"withheld":@(r.withheld)}];
    }
    return rows;
}
@end
