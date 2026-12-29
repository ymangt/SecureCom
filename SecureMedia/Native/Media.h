#pragma once
#import <Foundation/Foundation.h>
#include "../TLS/PeerTLS.h"
NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT uint64_t SCMediaClock(void);

// The immutable shared owner protects its native state with a mutex. Raw RTC
// identities are read and installed only on LiveKit's serial RTC executor.
__attribute__((swift_attr("@Sendable")))
@interface SCProtectedGate : NSObject
- (instancetype)init NS_UNAVAILABLE;
- (nullable instancetype)initWithPeer:(SCPeer *)peer generation:(uint32_t)generation
                              context:(NSData *)context recovery:(NSData *)recovery
                            deadline:(uint64_t)ns;
- (BOOL)reserve;
- (BOOL)attachSender:(id)sender receiver:(id)receiver trailer:(NSData *)trailer;
- (BOOL)matchesSender:(id)sender receiver:(id)receiver;
- (BOOL)arm;
- (BOOL)ready;
- (BOOL)beginProbeDrain;
- (BOOL)probesDrained;
- (nullable NSNumber *)freeze;
- (BOOL)commit:(uint64_t)peerLast;
- (BOOL)releaseInput;
- (BOOL)confirmDuplex:(uint64_t)since sent:(uint64_t)sent inserted:(uint64_t)inserted;
- (BOOL)renew:(uint64_t)ns;
- (BOOL)shorten:(uint64_t)ns;
- (BOOL)permitsCapture;
- (BOOL)permitsRender;
- (BOOL)beginPause;
- (BOOL)finishPause;
- (void)stop;
- (void)invalidate;
- (BOOL)safeToPark;
- (BOOL)stopped;
- (BOOL)drained;
@property(nonatomic,readonly) NSUInteger failure;
@property(nonatomic,readonly) uint64_t encodedFrames;
@property(nonatomic,readonly) uint64_t submittedFrames;
@property(nonatomic,readonly) uint64_t discardedEncodes;
@property(nonatomic,readonly) uint64_t protectedFrames;
@property(nonatomic,readonly) uint64_t sentFrames;
@property(nonatomic,readonly) uint64_t receivedFrames;
@property(nonatomic,readonly) uint64_t acceptedProbes;
@property(nonatomic,readonly) uint64_t decodedFrames;
@property(nonatomic,readonly) uint64_t discardedFrames;
@end
NS_ASSUME_NONNULL_END
