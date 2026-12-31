// Isolated manual-rendering executable only.
#pragma once
#import <Foundation/Foundation.h>
NS_ASSUME_NONNULL_BEGIN
__attribute__((swift_attr("@Sendable")))
@interface SCNativeGate : NSObject
- (instancetype)init NS_UNAVAILABLE;
- (nullable instancetype)initWithSend:(NSData *)send receive:(NSData *)receive
                               slot:(NSUInteger)slot trailer:(NSData *)trailer
                         lifetimeMs:(NSUInteger)lifetimeMs;
- (BOOL)attachSender:(id)sender receiver:(id)receiver;
- (BOOL)matchesSender:(id)sender receiver:(id)receiver;
// Fault injection on the RTC executor, before any probes or input.
- (BOOL)detachForTest:(BOOL)outbound;
- (BOOL)configureTrial:(NSString *)trial;
- (void)setTestMode:(NSString *)mode;
- (NSDictionary<NSString *, id> *)takeMeasurements;
- (BOOL)arm;
- (nullable NSNumber *)freeze;
- (NSData *)probeIV;
- (BOOL)activate:(uint64_t)peerLast iv:(NSData *)iv;
- (BOOL)commitReceive;
- (BOOL)releaseInputWithLoss:(BOOL)loss;
- (BOOL)drain;
- (BOOL)pauseNext:(unsigned)site;
- (BOOL)permitsCapture;
- (BOOL)permitsRender;
- (void)stop;
- (NSDictionary<NSString *,NSNumber *> *)counts;
// Single-use readout over a private pipe. Contains synthetic Opus only.
- (NSArray<NSDictionary<NSString *, id> *> *)takeRecords;
- (NSDictionary<NSString *, id> *)takeReceipts;
@end
NS_ASSUME_NONNULL_END
