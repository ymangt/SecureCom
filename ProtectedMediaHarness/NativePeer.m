// Test executable only. No AVAudioSession, microphone, speakers or server.
// Standard I/O is a private, in-memory pipe to Observer, never a log.
#import <LiveKitWebRTC/LiveKitWebRTC.h>
#import <unistd.h>

static void require(BOOL ok, int line) {
    if (!ok) { fprintf(stderr, "Native fixture failed at %d\n", line); _exit(2); }
}
#define CHECK(x) require((x), __LINE__)

@interface SyntheticDevice : NSObject <LKRTCAudioDevice>
@property (atomic, strong) id<LKRTCAudioDeviceDelegate> sink;
@property (atomic) BOOL isRecording, isPlaying, isRecordingInitialized, isPlayoutInitialized;
@end

@implementation SyntheticDevice
- (double)deviceInputSampleRate { return 48000; }
- (double)deviceOutputSampleRate { return 48000; }
- (NSInteger)inputNumberOfChannels { return 1; }
- (NSInteger)outputNumberOfChannels { return 1; }
- (NSTimeInterval)inputIOBufferDuration { return .01; }
- (NSTimeInterval)outputIOBufferDuration { return .01; }
- (NSTimeInterval)inputLatency { return 0; }
- (NSTimeInterval)outputLatency { return 0; }
- (BOOL)isInitialized { return self.sink != nil; }
- (BOOL)initializeWithDelegate:(id<LKRTCAudioDeviceDelegate>)sink { self.sink = sink; return YES; }
- (BOOL)terminateDevice { self.sink = nil; return YES; }
- (BOOL)initializeRecording { self.isRecordingInitialized = YES; return YES; }
- (BOOL)initializePlayout { self.isPlayoutInitialized = YES; return YES; }
- (BOOL)startRecording { self.isRecording = YES; return YES; }
- (BOOL)startPlayout { self.isPlaying = YES; return YES; }
- (BOOL)stopRecording { self.isRecording = NO; return YES; }
- (BOOL)stopPlayout { self.isPlaying = NO; return YES; }
@end

static NSData *readBlob(void) {
    uint32_t n;
    CHECK(fread(&n, 4, 1, stdin) == 1);
    n = ntohl(n);
    CHECK(n > 0 && n <= 100000);
    NSMutableData *data = [NSMutableData dataWithLength:n];
    CHECK(fread(data.mutableBytes, n, 1, stdin) == 1);
    return data;
}
static void writeBlob(NSData *data) {
    uint32_t n = htonl((uint32_t)data.length);
    CHECK(fwrite(&n, 4, 1, stdout) == 1 && fwrite(data.bytes, data.length, 1, stdout) == 1);
    fflush(stdout);
}

static void waitFor(dispatch_semaphore_t sem) {
    CHECK(dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 5*NSEC_PER_SEC)) == 0);
}

static void run(NSString *mode) {
    CHECK(LKRTCInitializeSSL());
    NSData *a = readBlob(), *b = readBlob(), *pcm = readBlob();
    CHECK(a.length == 32 && b.length == 32 && pcm.length == 96000);
    SyntheticDevice *device = [SyntheticDevice new];
    LKRTCPeerConnectionFactory *factory =
        [[LKRTCPeerConnectionFactory alloc] initWithEncoderFactory:nil decoderFactory:nil audioDevice:device];
    LKRTCConfiguration *config = [LKRTCConfiguration new];
    config.sdpSemantics = LKRTCSdpSemanticsUnifiedPlan;
    config.iceServers = @[];
    if ([mode isEqual:@"required"]) {
        config.cryptoOptions = [[LKRTCCryptoOptions alloc]
            initWithSrtpEnableGcmCryptoSuites:YES srtpPreferGcmCryptoSuites:NO
            srtpEnableAes128Sha1_32CryptoCipher:NO srtpEnableAes128Sha1_80CryptoCipher:YES
            srtpEnableEncryptedRtpHeaderExtensions:NO sframeRequireFrameEncryption:YES];
    }
    LKRTCMediaConstraints *constraints = [[LKRTCMediaConstraints alloc]
        initWithMandatoryConstraints:nil optionalConstraints:nil];
    LKRTCPeerConnection *pc = [factory peerConnectionWithConfiguration:config constraints:constraints delegate:nil];
    LKRTCAudioTrack *track = [factory audioTrackWithTrackId:@"synthetic"];
    LKRTCRtpSender *sender = [pc addTrack:track streamIds:@[@"fixture"]];
    CHECK(sender != nil);
    LKRTCFrameCryptorKeyProvider *provider = [[LKRTCFrameCryptorKeyProvider alloc]
        initWithRatchetSalt:[@"LKFrameEncryptionKey" dataUsingEncoding:NSUTF8StringEncoding]
        ratchetWindowSize:0 sharedKeyMode:NO uncryptedMagicBytes:[NSData data] failureTolerance:0
        keyRingSize:1 discardFrameWhenCryptorNotReady:YES
        keyDerivationAlgorithm:LKRTCKeyDerivationAlgorithmHKDF keySize:256];
    if (![mode isEqual:@"missing"]) [provider setKey:a withIndex:0 forParticipant:@"A"];
    [provider setKey:b withIndex:0 forParticipant:@"B"];
    LKRTCFrameCryptor *(^attach)(void) = ^{
        LKRTCFrameCryptor *c = [[LKRTCFrameCryptor alloc] initWithFactory:factory rtpSender:sender
            participantId:@"A" algorithm:LKRTCCryptorAlgorithmAesGcm keyProvider:provider];
        CHECK(c != nil);
        c.keyIndex = 0;
        c.enabled = YES;
        return c;
    };
    __attribute__((objc_precise_lifetime)) LKRTCFrameCryptor *tx = nil;
    if (![mode isEqual:@"late"] && ![mode isEqual:@"clear"] && ![mode isEqual:@"parked"]) tx = attach();
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block LKRTCSessionDescription *offer;
    [pc offerForConstraints:constraints completionHandler:^(LKRTCSessionDescription *s, NSError *e) {
        CHECK(!e && s); offer = s; dispatch_semaphore_signal(sem);
    }];
    waitFor(sem);
    [pc setLocalDescription:offer completionHandler:^(NSError *e) { CHECK(!e); dispatch_semaphore_signal(sem); }];
    waitFor(sem);
    writeBlob([offer.sdp dataUsingEncoding:NSUTF8StringEncoding]);
    NSString *answer = [[NSString alloc] initWithData:readBlob() encoding:NSUTF8StringEncoding];
    [pc setRemoteDescription:[[LKRTCSessionDescription alloc] initWithType:LKRTCSdpTypeAnswer sdp:answer]
        completionHandler:^(NSError *e) { CHECK(!e); dispatch_semaphore_signal(sem); }];
    waitFor(sem);
    CHECK(pc.receivers.count == 1);
    __attribute__((objc_precise_lifetime)) LKRTCFrameCryptor *rx = [[LKRTCFrameCryptor alloc]
        initWithFactory:factory rtpReceiver:pc.receivers.firstObject participantId:@"B"
        algorithm:LKRTCCryptorAlgorithmAesGcm keyProvider:provider];
    CHECK(rx != nil);
    rx.keyIndex = 0;
    rx.enabled = YES;
    for (int i=0; i<600 && pc.connectionState != LKRTCPeerConnectionStateConnected; ++i) usleep(10000);
    CHECK(pc.connectionState == LKRTCPeerConnectionStateConnected);
    CHECK(device.isRecording && device.sink != nil);
    // Release no synthetic samples until attachment, on the negotiated sender.
    if ([mode isEqual:@"parked"]) tx = attach();
    unsigned active = 0, renders = 0;
    for (int i=0; i<140; ++i) {
        if (i==50 && [mode isEqual:@"late"]) tx = attach();
        if (i==70 && [mode isEqual:@"disabled"]) tx.enabled = NO;
        int16_t in[480], out[480] = {0};
        memcpy(in, (const int16_t *)pcm.bytes + (i%100)*480, sizeof in);
        AudioTimeStamp ts = { .mSampleTime = i*480, .mFlags = kAudioTimeStampSampleTimeValid };
        AudioUnitRenderActionFlags flags = 0;
        AudioBufferList input = {1, {{1, sizeof in, in}}};
        CHECK(device.isRecording);
        CHECK(device.sink.deliverRecordedData(&flags,&ts,1,480,&input,NULL,nil) == noErr);
        if (device.isPlaying) {
            AudioBufferList output = {1, {{1, sizeof out, out}}};
            CHECK(device.sink.getPlayoutData(&flags,&ts,0,480,&output) == noErr);
            renders++;
            for (int j=0; j<480; ++j) if (abs(out[j])>500) { active++; break; }
        }
        usleep(10000);
    }
    [pc close];
    uint32_t counters[] = { htonl(renders), htonl(active) };
    writeBlob([NSData dataWithBytes:counters length:sizeof counters]);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        CHECK(argc==2);
        NSString *mode = [NSString stringWithUTF8String:argv[1]];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0), ^{
            @autoreleasepool { run(mode); }
            exit(0);
        });
        dispatch_main();
    }
}
