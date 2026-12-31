# LiveKit and SFrame on synthetic Opus

**Historical experiment.** The [integrated SFrame profile](protected-audio.md) now uses the Phase 1A channel and a separate protected build. The results and open questions below refer to the earlier comparison binaries.

**24 December 2026 · Phase 1B in progress.** Keep LiveKit as the transport. The [native SFrame prototype](sframe-prototype.md) now protects synthetic Opus between two iOS simulator clients. Neither candidate has passed all integration checks. The production app still sends WebRTC audio that the media server can access.

## What ran

| Experiment | Implementation | What it observes |
| --- | --- | --- |
| [Matched codec loop](../ProtectedMediaHarness/ProtectedMediaHarness.swift) | Two existing synthetic signals, portable libopus, [LiveKit format reference and Cisco SFrame](../ProtectedMediaHarness/FrameBridge.cpp) with OpenSSL and an independent CryptoKit receiver | The exact bytes entering and leaving each transform, every recovered packet and the entire decoded control |
| [Native WebRTC](../ProtectedMediaHarness/NativePeer.m) | The pinned iOS WebRTC binary and a custom in-memory audio device connected to [Pion on loopback](../ProtectedMediaHarness/Observer/main.go) | Actual RTP payloads after transport decryption, independent LiveKit frame verification in Go, return media and a silent sink. [Cisco SFrame reuses the recovered Opus in memory](../ProtectedMediaHarness/Observer/sframe.go) |
| [Server forwarding](../ProtectedMediaHarness/Forwarding/main.go) | Two host-side Go clients, the same codec and C++ transforms as the matched loop, and the pinned local server | Encoded payload equality after forwarding, wrong-key rejection, decoded control equality, per-direction arrival times and separate accounting for server silence |
| [Swift room](../ProtectedMediaHarness/RoomPeer.swift) | Two simulator processes using the pinned Release SDK, disposable keys and a local [LiveKit server](livekit-server.md) | Manual rendering, gated input availability, publication, explicit subscription, callbacks, signal activity and shutdown. No per-packet room tap |
| [Generation and playout tests](../FrameInteropTests/MediaGateTests.swift) | A synchronous contract model with injected timestamps | Which work can start, complete, reach decode or reach playout. The shipping SDK does not execute this model |
| [Mandatory SFrame prototype](sframe-prototype.md) | Two simulator processes with isolated Swift changes, the published framework and a separate instrumented WebRTC build | Encryption through the native interfaces, per-packet forwarding and pre-decode checks, manual output, interruption and retirement |

The direct WebRTC experiment and the room experiment use different devices and different boundaries. The Go endpoint has disposable keys to verify the test stream. The local room server receives no media keys. No capture device, audible sink, enrolled account or production approval service participates.

## Format and quality

The codec loop uses mono 48 kHz, 20 ms packets, constant 64 kbit/s, no DTX or in-band FEC, and no RED. Each direction has four zero probes, 50 synthetic blocks and a full tail packet. The encoder reported a delay of 312 samples. Fixed alignment gave minimum block correlations of 0.987 and 0.990 and minimum RMS ratios of 0.957 and 0.979 in the clear control. Nothing was shifted to improve the match. For each format both directions and two fresh generations reproduced the control PCM exactly. Each platform checked 220 protected payloads per format. Wrong, opposite and stale keys, changed header/body/tag and truncated payloads failed verification. Duplicate and reordered arrivals could not advance the model.

| Property | LiveKit GCM | RFC 9605 SFrame |
| --- | --- | --- |
| Key inputs | Per-participant 32-byte secrets, index 0, HKDF-SHA-256, AES-256-GCM | Independent per-direction, per-generation secrets, suite 0x0005, HKDF-SHA-512, AES-256-GCM |
| Framing tested | One authenticated clear Opus byte, 16-byte tag, 12-byte IV, 2-byte trailer | Full Opus packet encrypted, 16-byte tag, authenticated variable-width KID and counter, no external metadata |
| Extra bytes at counters 0, 7, 8, 255, 256, 65,535 and 65,536 | 30 throughout | 17, 17, 18, 18, 19, 19, 20 with compact KID |
| Extra traffic at 50 packets/s for counters 256–65,535 | 12.0 kbit/s per direction | 7.6 kbit/s per direction |
| First 70 packets of native Opus | 2,100 bytes added by the native sender | 1,252 bytes added by Cisco on the same recovered packet bodies |
| Integration | Already exposed by the Swift SDK. Its observer and enable switch cannot guarantee mandatory protection. | Requires native integration and a new signed suite. The local server forwarded SFrame using custom encryption metadata. The [separate iOS fixture](sframe-prototype.md) now exercises the native hooks. |

The [LiveKit source](https://github.com/livekit/libwebrtc/blob/7c1a802ab4e0d74f28ee997678346b3e753ef42a/api/crypto/frame_crypto_transformer.cc) defines the format. The [Cisco implementation](https://github.com/cisco/sframe/commit/6a37f061f4eda0c6594c91ecf99b5ff498c8c124) reproduced the [RFC 9605 Appendix C.3](https://www.rfc-editor.org/rfc/rfc9605.html#appendix-C.3) suite 5 vector, including nonempty metadata, and refused changed metadata and counter exhaustion. Only suite 5 was exercised. The test profile uses key IDs 1 and 2 with fresh generation keys. It rejects noncanonical widths, caps counters below 2³²−1 and uses an authenticated counter as the activation watermark. The LiveKit model uses the embedded original SSRC and timestamp, with a span below half the timestamp space. Both models drop late or duplicate payloads. Key limits still require an integration decision.

### Simulator timing

One optimized process per profile, 65,538 seal/open pairs for source A. Percentiles below cover counters 256–65,535. The LiveKit timing is for the OpenSSL **wire-format reference**. Both implementations use the same crypto backend. The clear row measures loop overhead with Swift copy-on-write. The clock can return the same tick twice.

| Profile | Seal p50 / p95 / p99, ns | Open p50 / p95 / p99, ns | First pair, µs | Process CPU during loop, ms | Peak process RSS, bytes |
| --- | ---: | ---: | ---: | ---: | ---: |
| Clear | 0 / 42 / 42 | 0 / 42 / 42 | 7.0 | 2.33 | 29,376,512 |
| LiveKit reference | 334 / 417 / 459 | 375 / 500 / 542 | 141.0 | 54.88 | 32,145,408 |
| Cisco SFrame | 458 / 583 / 625 | 500 / 625 / 667 | 159.2 | 69.48 | 32,112,640 |

Both formats were below one microsecond at p99 for each transform in this run. These numbers exclude key installation, codec work and transport. CPU includes harness checks. Peak RSS includes the process and timing arrays. The comparison cannot establish native queue latency, call startup time, battery cost or performance on an iPhone.

A deterministic arrival trace accepted the same 51 of 55 distinct packets under all three profiles. It omitted two, dropped one reordered arrival and one past 60 ms, and rejected one extra duplicate. Admitted delays were 5–13 ms. The final smoothed variation was 6.90 ms. These are modeled arrival times and four missing slots. Actual jitter-buffer concealment, underruns and audible quality under impairment remain unmeasured.

## What the pinned binary actually did

The [native script](../scripts/test-native-frame.sh) ran nine modes independently for both sources. Each run supplied 140 ten-millisecond input chunks. In modes expecting output, the observer required exactly 70 sequential Opus packets with 960-sample timestamp increments. Each authenticated payload was also tried with an incorrect key and a modified tag.

| Mode | Authenticated / clear packets per run | Observed outcome |
| --- | ---: | --- |
| Clear synthetic control | 0 / 70 | The isolated Opus decoder detected signal. |
| Attach before negotiation | 70 / 0 | The first and last observed packets authenticated. Return signal reached the test sink. |
| Hold samples until negotiated sender has a cryptor | 70 / 0 | Same result. This tests controlled input release. |
| Delay attachment by 50 input chunks | 45 / 25 | The first observed packet was clear. |
| Disable after 70 input chunks | 35 / 35 | The last observed packet was clear. |
| Wrong return key or altered return tag, separate runs | 70 / 0 outbound | No return signal exceeded the sink threshold. |
| No sender key | 0 / 0 | No RTP payload observed. |
| WebRTC require-frame-encryption flag plus LiveKit cryptor | 0 / 0 | No RTP payload observed even with valid keys. |

Late attachment and disabling are intentional negative controls. The tests require their reproduction. They show why those sequences are disallowed. They do not demonstrate that a normal Swift room emitted a clear frame. The direct observer counts received packets, with no access to the native pre-encode queue. In the three clear controls only, it classifies unauthenticated packets by reference decoding and aggregate activity. The correct-key and wrong-key tests have no clear fallback.

The [LiveKit cryptor](https://github.com/livekit/libwebrtc/blob/7c1a802ab4e0d74f28ee997678346b3e753ef42a/sdk/objc/api/peerconnection/RTCFrameCryptor.mm) attaches a frame transformer. The [audio sender](https://github.com/livekit/libwebrtc/blob/7c1a802ab4e0d74f28ee997678346b3e753ef42a/audio/channel_send.cc#L393-L428) and [receiver](https://github.com/livekit/libwebrtc/blob/7c1a802ab4e0d74f28ee997678346b3e753ef42a/audio/channel_receive.cc#L738-L793) check distinct encryption interfaces when the required flag is on. This explains why turning on that flag alone cannot integrate either candidate.

## Forwarding through LiveKit

The [host clients](../ProtectedMediaHarness/Forwarding/main.go) joined a fresh two-person room per profile. The [driver](../scripts/test-frame-room.mjs) issued the same microphone-only publishing permissions for each. The Go clients used the LiveKit SDK to transport prepared RTP payloads. The C++ bridge supplied the LiveKit reference and Cisco transforms. The receiving endpoint required the expected identity, Opus, microphone source and matching encryption metadata. No keys went to the server.

Both final runs delivered **55 of 55 packets in each direction for each profile**. Every measured payload matched the sender byte for byte. The receiver checked each protected payload with a wrong key before authenticating it with the correct key. All decoded samples matched the clear codec loop. The clear profile added zero bytes. The LiveKit reference added 1,650 and SFrame added 982 per direction over the 55 packets.

| Profile and signaling | A to B p50 / p95 / p99, µs | B to A p50 / p95 / p99, µs | First arrival A / B, µs |
| --- | ---: | ---: | ---: |
| Clear · NONE | 242 / 384 / 421 | 174 / 270 / 368 | 326 / 270 |
| LiveKit reference · GCM | 253 / 395 / 444 | 186 / 279 / 358 | 244 / 209 |
| Cisco SFrame · CUSTOM | 252 / 426 / 678 | 187 / 328 / 586 | 678 / 586 |

The first run above measures from just before writing RTP until the opposite reader copies the packet, on one Mac. The second run had first arrivals of 460 / 454 µs for LiveKit and 272 / 228 µs for SFrame. The ordering reversed. A 55-packet p99 is the maximum. The test prepares ciphertext before starting, waits one second after binding, then sends at 20 ms intervals. These observations cannot rank call latency. Both clients share a test process, distinct per-direction keys and one clock. The independent cryptographic implementations run in the separate tests above.

The initial receiver queue overflowed because the server also sent startup silence. Each final run counted 38 extra silence packets per direction per room. The test excludes only the pinned [80-byte Opus silence payload](https://github.com/livekit/livekit/blob/v1.14.1/pkg/sfu/downtrack.go#L116-L127) with the exact [room trailer on encrypted tracks](https://github.com/livekit/livekit/blob/v1.14.1/pkg/rtc/subscribedtrack.go#L137-L141). It drops these before decode and gives them no credit for progress. Empty RTP padding carries no media and is skipped. Any other unexpected payload fails the comparison. The receiver checks for extra payloads for 200 ms after the final pair. Shutdown queues remain outside that interval. This explicit filter is confined to the host test.

## Swift SDK rooms on the simulator

The [two simulator clients](../ProtectedMediaHarness/RoomPeer.swift) ran in manual rendering mode on one simulator. The parked case kept the engine unavailable through publication and explicit subscription. The other case enabled the engine before publication. Both fed synthetic samples only after subscription. In the final run publication took 6 ms on each parked client and 23 ms on each other client. Immediately after publish returned, both clients in both rooms had counted zero local encryption success callbacks. By shutdown each reported one local and one remote success, zero errors and a stopped engine. Callback delivery is asynchronous. This snapshot cannot establish attachment order or classify a packet.

With the original capture and encoding settings, one receiver saw as few as 15 active buffers in 261. For the synthetic test we disabled speech processing and requested 64 kbit/s together. We did not isolate which change mattered. The final parked receivers saw 226 and 227 active buffers out of 230. The other two saw 229 of 231 each. The test requires at least 100 renderer buffers and activity above the amplitude threshold in at least half. That checks liveness only. It cannot prove source identity, first or last marker recovery, correct authentication or speech quality.

## Reproduce

Use an Apple silicon Mac, Xcode 27, the [pinned Node setup and Phase 1A archives](testing.md#isolated-swift-fixtures), CMake 3.22 or later and the [reviewed local server](livekit-server.md). Install the locked backend dependencies first. Use a booted disposable iOS 27 simulator. The room script builds the Release simulator SDK into the existing isolated derived data directory and verifies its source and binary pins. It never installs the app. Run it before the native script on a new checkout.

```sh
bash scripts/build-peer-tls.sh
bash scripts/build-frame-fixture.sh
bash scripts/test-frame-fixture.sh "$FIXTURE_SIMULATOR_ID"
bash scripts/test-frame-room.sh --forward
bash scripts/test-frame-room.sh "$FIXTURE_SIMULATOR_ID"
bash scripts/test-native-frame.sh "$FIXTURE_SIMULATOR_ID"
xcodebuild -project SecureCom.xcodeproj -scheme FrameInteropTests \
  -destination "id=$FIXTURE_SIMULATOR_ID" -parallel-testing-enabled NO test
```

The codec script can run without a simulator ID for Mac checks and device/simulator compilation. [Test dependency recipe](../scripts/build-frame-fixture.sh) pins Cisco SFrame (BSD-2-Clause), [Opus 1.6.1](https://opus-codec.org/downloads/) (BSD-style) and the RFC text by SHA-256. It builds static test libraries separately for macOS, iOS simulator and generic iOS, using the Phase 1A OpenSSL 3.5.10 archives. The [host peer builder](../scripts/build-frame-peer.sh) downloads a pinned Go 1.27.5 toolchain under the ignored build directory and verifies [Pion v4.2.30](https://github.com/pion/webrtc/releases/tag/v4.2.30) and its [module checksums](../ProtectedMediaHarness/Observer/go.sum). The forwarding test separately pins the [LiveKit Go SDK v2.20.1](https://github.com/livekit/server-sdk-go/tree/v2.20.1) and [its module checksums](../ProtectedMediaHarness/Forwarding/go.sum). These dependencies are test-only. Keep source notices and recheck licenses before any distribution. Do not direct child process pipes to files. They carry disposable secrets and synthetic media.

## Verification scope

- All seven frame tests passed in Debug, Release, Address plus Undefined Behavior sanitizers, and Thread Sanitizer. A separate host run instrumented the C++ bridge for address and undefined behavior checks. Prebuilt libraries were outside that instrumentation.
- The native script completed 18 cases. Both simulator room modes passed. Both Go modules passed vet. All three host forwarding profiles also passed with the Go race detector.
- The app suite passed 87 tests with the [private benchmark collector](diagnostics-experiments.md#reproduction), including the opt-in controller cost test. The peer suite passed 26 tests. The fast checks passed 74 Node tests, 12 collector tests and 16 Python tests.
- Release builds succeeded for the simulator and unsigned generic iOS. No physical device participated. The harness and its dependencies remain outside the app targets.

## Matched room measurements

### Follow-up with callback-paced input

The [transport follow-up](sframe-prototype.md#transport-and-replacement) included two serial passes through the same clear and protected comparison. Each row aggregates four directions for each condition. The byte counts include probes. Impairment removes one active packet in each direction after transport.

| Control | Frames, clean / impaired | Extra bytes, clean / impaired | Concealed samples, clean / impaired |
| --- | ---: | ---: | ---: |
| Clear | 1,474 / 1,476 | 0 / 0 | 1,954 / 3,267 |
| GCM reference | 1,475 / 1,475 | 44,250 / 44,250 | 1,631 / 4,728 |
| SFrame | 1,476 / 1,476 | 26,988 / 26,988 | 1,440 / 4,570 |

All 24 directional streams recovered all 50 labels. SFrame averaged 18.3 extra bytes per payload in this run and the GCM reference averaged 30. Even the clear control had some NetEq concealment without injected loss. These samples cannot establish a causal link to a specific protection format or predict audible quality on a phone.

### Earlier wall-clock-paced comparison

The [extended fixture](sframe-prototype.md#qualification-runs) ran twice with both directions active on one disposable simulator. Each row covers four directional observations and includes setup probes in the byte totals. The comparison uses a separately linked clear control and a GCM format reference. The latter shares the SFrame harness's native path with a timestamp tap. These are distinct from the published LiveKit transformer and its key manager. There is no runtime mode switch in a protected client.

| Control | Loss | Frames | Added bytes | First marker ms | Last marker ms | Seal p95 µs | Open p95 µs | Concealed samples |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Clear | None injected | 1,476 | 0 | 22.6–27.4 | 34.5–54.3 | 0.7–1.0 | 1.3–1.9 | 0 |
| GCM reference | None injected | 1,475 | 44,250 | 22.1–27.5 | 32.8–47.6 | 15.6–24.0 | 13.5–20.9 | 0 |
| SFrame | None injected | 1,474 | 26,950 | 21.2–30.1 | 47.6–53.2 | 22.0–27.1 | 15.2–17.9 | 1,048 |
| Clear | One per direction | 1,474 | 0 | 23.1–30.0 | 40.2–49.8 | 0.9–1.2 | 1.0–1.9 | 3,800 |
| GCM reference | One per direction | 1,475 | 44,250 | 23.9–25.5 | 34.2–45.6 | 18.1–25.2 | 15.5–19.4 | 3,031 |
| SFrame | One per direction | 1,477 | 27,007 | 23.4–28.1 | 43.0–53.1 | 15.9–27.8 | 12.0–20.9 | 5,231 |

All 24 input/output pairs recovered all 50 labels in order. Of 8,851 transmissions, the fixture dropped 12 after transport. It matched the remaining 8,839, withheld 158 probes and recorded 8,681 inserts. All 759 denied mixed buffers checked as zero. First and last values are delays between corresponding input and output windows. Timing columns show ranges across directions and repeats, including the individual stream p95s. The driver also records p50/p95/p99 queue, pacing and transit variation, per-stream jitter buffering and stop times.

SFrame added 53,957 bytes over 2,951 frames, about 18.3 per frame against 30 for the GCM reference. The short run crosses counters 8 and 256. Longer calls can cross further header widths. Seal and open costs include test bookkeeping. Across both conditions total process CPU per endpoint ranged from 306–531 ms for clear, 349–508 ms for GCM and 431–546 ms for SFrame. Peak resident sizes spanned 169–172 MB. These measurements include the simulator, codec and instrumentation. They do not isolate power consumption or establish a latency winner.

NetEq reported no interruptions. It did conceal samples on the SFrame path even without injected packet loss, despite complete transport accounting. That is a playout observation. No causal attribution to encryption is supported by these runs. Manual rendering cannot measure hardware underruns.

## Decision

Keep both formats out of the app pending the remaining enforcement checks. We prototyped SFrame first at the mandatory interfaces. It used less bandwidth, interoperated with independent code and carries its own counter. The [native encryptor interface](https://github.com/livekit/libwebrtc/blob/7c1a802ab4e0d74f28ee997678346b3e753ef42a/api/crypto/frame_encryptor_interface.h) does not pass the original audio timestamp needed by the current LiveKit IV scheme. Retain LiveKit GCM as the compatibility baseline. Its existing integration and lower reference CPU cost matter if a smaller change can enforce the same guarantees.

A native SFrame integration would add an iOS build and maintenance obligation for a separate C++ dependency, plus key provisioning, counter ownership and a custom signaling path. LiveKit GCM reuses the current Swift key provider and signaling, but still needs native enforcement. An SDK success callback, a room encryption label and the WebRTC required-encryption flag alone all fall short of the acceptance criteria.

The [native follow-up](sframe-prototype.md#remaining-checks) now covers initial publication, replacement, forced signaling loss and a fresh connection. Keep SFrame as the leading candidate for its lower framing cost and explicit counter. The common-path GCM reference requires extra metadata and policies and cannot qualify the stock integration. Resolve the transport, buffered-output and build checks before selection. A switch to SFrame requires a new signed suite and renewed peer verification. No production suite has been selected.
