# SFrame on the iOS audio path

**Historical experiment.** The [integrated SFrame profile](protected-audio.md) now uses the Phase 1A channel and a separate protected build. The results and open questions below refer to the earlier comparison binaries.

**24 December 2026 · Phase 1B remains open.** Two simulator processes protected synthetic Opus in both directions through a loopback LiveKit server. The instrumented build checked every outgoing audio payload at the network handoff, each accepted decoder input and the contents of denied output buffers. This is sufficient to continue evaluating SFrame. The [production audio path](e2ee-acceptance.md) is unchanged and the server still has access to ordinary call audio.

## What ran

Both clients used an isolated [Swift SDK copy](../ProtectedMediaHarness/Mandatory/prepare_sdk.py), the existing [synthetic inputs](../scripts/synthetic-audio.mjs), manual rendering and a local room with two microphone-source grants. No physical capture or audible output. The service received no SFrame keys. A private parent process supplied disposable keys and synchronization messages, so this exercise does **not** authenticate the peers or test the Phase 1A exporter.

| Build | What the test can observe |
| --- | --- |
| Published LiveKitWebRTC 150.7871.08 with the [Objective-C++ adapter](../ProtectedMediaHarness/Mandatory/NativeGate.mm) | Native frame protection and opening, exact sender and receiver bytes, track identity, capture and mixed output processing. The binary exports the native setters, though its packaged headers omit their declarations. The adapter uses the corresponding upstream headers. |
| [Source-built derivative](../ProtectedMediaHarness/Mandatory/boundaries.py) of the same revision | Additional checks on single-sender capture, Opus from the encoder, RTP after pacing and before SRTP, successful transport returns, successful jitter-buffer insertions and the resampled buffer returned to the manual audio engine. These checks exist only on this derivative. |

The [SDK copy](../scripts/build-sframe-sdk.sh) requires frame encryption at peer connection creation, disables the default Swift logger, signals CUSTOM, and restricts publication, data, track changes and automatic recovery. A second GCM manager is excluded. Both clients negotiate with the audio engine parked, validate the participant and explicitly subscribe to the expected track. The [client](../ProtectedMediaHarness/Mandatory/Room.swift) checks sender and receiver continuity after enabling the engine. Upstream behavior can be checked in [ChannelSend](https://github.com/livekit/libwebrtc/blob/7c1a802ab4e0d74f28ee997678346b3e753ef42a/audio/channel_send.cc), [ChannelReceive](https://github.com/livekit/libwebrtc/blob/7c1a802ab4e0d74f28ee997678346b3e753ef42a/audio/channel_receive.cc) and [AudioTransportImpl](https://github.com/livekit/libwebrtc/blob/7c1a802ab4e0d74f28ee997678346b3e753ef42a/audio/audio_transport_impl.cc).

## Protocol exercised

- [Cisco SFrame](https://github.com/cisco/sframe/tree/6a37f061f4eda0c6594c91ecf99b5ff498c8c124) uses [RFC 9605](https://www.rfc-editor.org/rfc/rfc9605.html) cipher suite 0x0005 with AES-256-GCM, HKDF-SHA-512, the complete 16-byte tag and no external metadata. The entire Opus payload is encrypted. RTP headers and call metadata remain visible to the SFU.
- Each generation has two fresh 32-byte inputs and separate sender and receiver contexts. Directional KIDs are 1 and 2. Counters start at zero. This experiment uses a strict increasing receive counter, rejects nonminimal encodings and caps the sender below `UINT32_MAX`. Reordered older frames are discarded even if authentic. The synthetic ledger has a separate 1,024-record cap. This short fixture cannot be used as a long-call profile.
- [The gate](../ProtectedMediaHarness/Mandatory/SFrameGate.hpp) admits only zero-input probes after both ends attach. A 60 ms start skew alternates sides. Stopping probes as soon as one side was ready previously starved the later peer. Both now keep probing until both report readiness, freeze, exchange the last probe counters and commit both receive paths before input release. No probes reach the decoder. Exact recognized server blank frames are discarded. Missing or damaged ciphertext never becomes a clear fallback.
- A continuous-clock deadline, authentication failure or lifecycle closure retires the gate. The sender and receiver cannot be rearmed. The gate clears the known derived key records. The fixture still holds secrets in process memory and synthetic buffers in a bounded ledger for the [independent Node verifier](../ProtectedMediaHarness/Mandatory/verify-room.mjs). Neither this storage nor its locks and allocations belong on a production real-time path.
- The verifier reopens each sealed duplex and omission-test frame, compares Opus bytes and ciphertext after forwarding, checks the counters, tests a wrong key and changed tag, and checks the previous generation's key when available. It requires zero unexplained missing frames. The native pre-decode gate compares each active plaintext once. A successful transport return, a remote open and a successful NetEq insertion are counted separately.

## Results

### Packet accounting at shutdown

The previous transport run recorded 552 sender observations without a successful receiver open. That total includes intentional failures and sends after a peer closed. Those runs retained counts only. The original packet identities cannot be recovered. The follow-up repeats the scenarios with live correlation and reports its own totals separately.

**Follow-up results.** The verification set passed 432 room executions including stress repetitions, the installed server and the clear controls. Across 250 observed runs, the terminal checks matched 10,308 opens from 11,458 sends or published-control seals. Of the remaining 1,150, the receiver refused 738 after shutdown, reported 174 missing handlers and rejected 52 wrong-key or damaged inputs. The fixture deliberately erased 110 outage packets and 17 final probes. One packet reached the server RTP buffer with no subsequent forwarding observation. The remaining 58 had individual server writes and matching aggregate receive statistics on the published control. Their internal decoder disposition remains unknown. Twenty-four retransmissions reached closed gates and are counted once in the 738.

All 104 measured directions recovered all 50 markers in order. The decoder reported 55,079 concealed samples across those streams, including impaired controls. A complete marker sequence does not imply uninterrupted speech. No signed device test or production media change is part of this result.

The [private server overlay](../ProtectedMediaHarness/Mandatory/relay.py) reads the fixed RTP header on the server's loopback socket before ICE dispatch. It hashes each nonempty RTP payload at server input, subscriber forwarding and writer return. It also records the actual mute, empty fanout, nonwritable track and write-failure branches. It uses a private descriptor and never receives media keys. The [verifier](../ProtectedMediaHarness/Mandatory/receipts.mjs) matches digests across header translation. Each instrumented terminal receive also needs the outgoing server header at client ingress and matching encrypted bytes after SRTP, except for an exact intentional drop or observed server discard. For the source-built clients, the original SSRC and encoder timestamp must also match the header seen at the server socket. A forced disconnect can leave a packet at that socket without a server RTP buffer record. Only a contiguous sequence on the same source with the exact timestamp counts as a socket observation. It establishes no authenticated payload or successful delivery. The verifier checks the reverse direction for unused evidence before accepting a generation. Only the negotiated blank frame can originate at the relay. A server write alone cannot establish an open.

A local rejection can include a parsing failure. Changed and shortened frames use a modified copy at the receiving adapter. A refusal after closure, an absent handler, a deliberate probe erasure and an outage drop are distinct outcomes. During an outage the server can retry a dropped packet. Each retry needs another server write with identical payload and subscriber header, plus another matching arrival. A retry recovered after shutdown must be refused. A packet observed only at the server buffer during forced teardown records its last known location, without inferring why it went no further.

The published framework lacks the internal hooks. With its receiver detached the verifier checks the stream, packet count, loss and byte total from receiver-scoped WebRTC statistics. The individual records still stop at server egress. With the unmodified server the test preserves unobserved counts where a sender record cannot be mapped to a specific drop or the receiver lacks its handler.

Explicit stop closes admission to new work and waits up to 5 ms for a previously issued synchronous send or decoder insertion before declaring a timeout. Calls crossing that interval fail. The gate separately waits for outstanding native ownership to end before allowing replacement. Authentication failure, expiry and stall retirement do not receive that interval. The fixture serializes validation against the two native calls, fails closed on lock timeout and wipes its queued encoder copies on retirement. This test locking strategy and the retained comparison data are unsuitable for a production audio callback.

### Transport and replacement

The earlier run passed **141 room executions**, counting repeats and controls. Each protected format passed 41 baseline and fault scenarios, 11 additional transport and replacement cases, three extra signaling cuts and one extra reorder run. The remaining runs covered the published framework (6), independent rebuild (11) and two matched three-format comparisons with and without loss (12).

All 74 measured directional streams recovered 50 labels in order with no foreign labels. The four outage observations closed in 352–359 ms. In the retransmission cases each subscriber issued two matching requests and rejected exactly one late return. All four subscriber mute trials observed 51 server-generated blanks each. In the terminal tests 552 sender observations had no corresponding successful open, including intentional rejection and traffic after the receiving side closed. Those counts predate the per-packet observer.

The [driver](../scripts/test-frame-room.mjs) exercises both protected formats with the same isolated clients. These results concern the source-built WebRTC fixture. Its test-only switches, in-memory packet ledger, manual mixer, and feedback observer are excluded from the app.

| Test | Evidence required in each direction |
| --- | --- |
| Reordering | The subscriber owns one encrypted datagram until the adjacent packet on that track arrives. Both go through normal SRTP processing. The older authenticated frame must match the original sender bytes and counter and must never reach the decoder. |
| Retransmission | Discard one arriving datagram before SRTP processing. Observe an outgoing [Generic NACK](https://www.rfc-editor.org/rfc/rfc4585#section-6.2.1) covering that sequence on the subscribed stream. Require its return through the network, byte match, successful authentication, one late rejection and no second insertion. The fixture sends no manual request. |
| SFU silence | After draining the publishers, disable each remote subscription. Require new incoming packets matching the entire server blank and negotiated trailer. Authenticated progress, delivered frames and NetEq insertions must stay fixed. This is separate from the injected blank. |
| Signaling | Reject an obsolete first callback. Independently mute both real publications through the local admin API during setup and during active media. Validate each participant and track before opening the gate. This prototype discarded join refresh tokens and retired on every later refresh. The [integrated SDK](protected-audio.md#provider-refresh-during-a-call) distinguishes matching updates from changes in scope. |
| Media outage | Stop admitting incoming media after 24 delivered frames. Both native gates must close after 350–499 ms without progress while signaling remains up. The deadline applies only to this fixture. |
| Replacement | Repeat after interrupted signaling, interrupted media, or holding an actual encoder, worker or network task. Start new rooms in the same processes with fresh credentials and keys. Require stale tasks to refuse dispatch before calling their old objects. The old input occupies the other frequency band. Check the entire replacement stream for stale markers. |

The [native gate](../ProtectedMediaHarness/Mandatory/SFrameGate.hpp) records only an authenticated late frame for matching inside the disposable test processes. The [independent receiver](../ProtectedMediaHarness/Mandatory/verify-room.mjs) verifies every sender seal. For GCM it also checks the original authenticated source and cumulative timestamp span. The clear control must positively match the original Opus.

Two timing observations changed the test. One loaded run retained all labels but reached 7.17 seconds, over the 7.15-second limit. The measured source now uses actual 10 ms capture progress to schedule at most four 20 ms buffers after authorization. The limit and detector are unchanged. A signaling interruption once failed a combined counter assertion. A host barrier reproduced a snapshot between render denial and zero-buffer verification. The client now joins I/O, stops the engine and compares settled counts to the original cutoff. Each discrepancy is reported separately. The original error lacked enough detail to attribute it conclusively.

### Extended simulator verification

Before the transport extension, the driver passed 41 scenarios each for SFrame and the GCM format reference. The two separately linked controls and SFrame also completed two matched comparison runs. The published framework passed its six SFrame scenarios. The rebuild passed eleven. See [timings and scope](frame-comparison.md#matched-room-measurements).

The table counts only streams with full frame matching. It excludes terminal cases and the two matched comparisons. The rebuilt run includes its marker trials. Each row accounts for both directions.

| Build | Sealed | Sent | Opened | Withheld probes after open | Decoder inserts | Denied outputs verified zero |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| SFrame | 1,504 | 1,502 | 1,496 | 101 | 1,395 | 503 |
| GCM reference | 1,499 | 1,497 | 1,492 | 103 | 1,389 | 507 |
| SFrame rebuild | 2,595 | 2,593 | 2,586 | 101 | 2,485 | 502 |
| SFrame with published framework | 568 | unavailable | 568 | 42 | unavailable | unavailable |

Each instrumented row withheld two packets at the sender. Probe suffix erasures account for six, five and five sent packets respectively. The rebuild also discarded two active packets at the receiver. No successful late handoff or paced repeat was observed in those rows. The host race tests deliberately force a late completion and require detection before replacement.

For terminal tests, the SFrame derivative verified another 1,998 seals. Of 1,992 sent, 1,791 were matched to opens. The 201 unmatched packets belonged to wrong-key, missing-receiver, intentional corruption and suspended callback trials. The GCM reference verified 1,995 seals, 1,989 sends and 1,790 matched opens in the corresponding trials. These unmatched tails are explicitly excluded from delivery claims. No early capture or decoder admission was allowed in the authorization-withdrawal trials.

A second teardown failure surfaced on the published framework when a native removal callback arrived after the next publication. Before republishing in the same room the fixture now waits for completion of the native removal task as well as disappearance of the remote publication. The count is meaningful for this single-track test. Multiple concurrent tracks would need independent ownership checks.

**Earlier build with queue ownership checks.** All seven scenarios passed three times. Across the duplex and controlled omission rooms, the sender sealed 2,259 frames and deliberately withheld six. Every one of the 2,253 sent frames opened correctly. The receiver withheld 163 probes and inserted all 2,090 active payloads into NetEq. Of 397 post-stop mixed callbacks, 382 contained residual samples before muting. All 769 denied final output buffers, including startup and shutdown, read back as zero. There were no observed late transport or NetEq completions. A separate host test held jobs across a generation change and verified rejection on another thread.

### Earlier instrumented comparison

Across **four instrumented runs before adding queue ownership checks** of duplex and controlled omission, 3,004 frames were sealed. The test withheld eight by design. All 2,996 sent frames arrived and opened exactly. The gate withheld 215 authenticated probes and NetEq accepted 2,781 active payloads. All 1,022 denied resampled buffers read back as zero. The runs observed zero late transport or NetEq completions, zero repeats and zero recognized server blank frames. Retransmission and server blanks therefore still need live coverage.

The following table breaks down **one** of those runs across both directions. Timing and counts vary with simulator scheduling. The separate refusal, expiry and server-deletion rooms do not contribute to the totals above.

| Check | Outcome |
| --- | --- |
| Initial publication, explicit unpublish and republish, then disconnect and fresh room connection in the same processes | 562 encoder admissions, one blocked before sealing, 561 sealed, 561 transport successes, 561 exact remote opens. All 40 probes were withheld and all 521 active payloads entered NetEq. Zero late completions observed. |
| Deliberately withheld the 15th active frame in each direction in a separate room | 189 sealed, exactly two withheld after pacing, 187 transport successes and matching opens. 13 probes and 174 successful active insertions. The receiver continued after both gaps. |
| Wrong receive key and missing handlers | The wrong-key client closed on authentication failure before activation. The other endpoint was stopped by the controller. The missing-sender case counted 29 refusals, the missing-receiver case 27. There was positive traffic in the unaffected direction. No active audio admission in these rooms. |
| Both controllers paused while streaming | The 3.5-second lease expired through native callbacks. Observing the counters cannot itself retire a gate. The test requires continued capture muting, output zeroing and rejection of encoder work while closed. |
| Server deleted an active room | Both clients were closed at inspection 500 ms after deletion, with unchanged protected, admitted and completed counts over another 160 ms. The precise time to silence remains unmeasured. |
| Refused quick reconnect, full reconnect and automatic republish | First two stops followed a drain. The third was requested during active flow. No new admission during the 160 ms observation windows. These checks call the actual refusal paths. They do not demonstrate successful automatic recovery. |

**Why shutdown needs its own check.** In the duplex run, 80 of 100 post-stop mixed callbacks still contained nonzero samples before in-place muting. The raw track observer also received late callbacks. All 191 denied buffers checked after final resampling, including startup and teardown, contained only zeros. This checks the manual audio engine. Device mode has a separate [audio device path](https://github.com/livekit/libwebrtc/blob/7c1a802ab4e0d74f28ee997678346b3e753ef42a/modules/audio_device/audio_engine_device.mm) with additional buffering.

The same C++ gate ran in optimized host tests, Address plus Undefined Behavior Sanitizers, and Thread Sanitizer. Each configuration exercised 100 concurrent retirements, missing and reused inputs, stale generations, malformed or changed frames, replay, order, delayed probes, lease expiry, counter budget, SSRC changes, duplicate decoder handoff and retransmission checks. This sanitizer coverage includes Cisco's source in the host test. It excludes the complete iOS media stack and prebuilt OpenSSL.

## Reproduce

First run the [baseline setup and comparisons](frame-comparison.md#reproduce) on an Apple silicon Mac with a booted disposable simulator. The WebRTC build also needs Python 3.13, Git and access to Chromium's build dependencies. The test machine used Xcode 27.3. Allow tens of GB for a fresh isolated checkout plus build products. The source build can be reused until its inputs change.

```sh
bash scripts/build-sframe-webrtc.sh
bash scripts/test-sframe-room.sh "$FIXTURE_SIMULATOR_ID"
```

The [recipe](../scripts/build-sframe-webrtc.sh) uses the [upstream Apple build](https://github.com/webrtc-sdk/webrtc-build/tree/0d1a5f8344c05bf0cf92efd313edcf3f4caf398c) and [LiveKit libwebrtc](https://github.com/livekit/libwebrtc/tree/7c1a802ab4e0d74f28ee997678346b3e753ef42a). It applies the upstream prefix patch and the test overlay in a new ignored directory. The device build uses Apple's linker and retains symbols because the bundled linker could not parse the iOS 27.3 SDK and the bundled strip tool produced a misaligned string table. Both arm64 simulator and generic arm64 iPhone clients linked. Only the simulator ran. The clean repeat used a second checkout, with the final overlay applied to both trees. Their source diffs and generated scope headers matched. The [rebuild check](../ProtectedMediaHarness/Mandatory/verify_rebuild.py) matched framework resources, headers and the contents, locations and sizes of all 31 file-backed Mach-O sections on each platform. Earlier builds differed in linker metadata. In the generic device slice, 2,134 object-file records embedded absolute checkout paths. The fixture now uses the linker’s `-oso_prefix` option to keep paths relative. On this Mac the two separately located source trees produced identical complete framework binaries on both targets, including UUIDs. The verifier requires equal SHA-256 hashes of the entire image plus matching resources and headers. This result concerns these framework builds only.

To repeat the source check, first run the standard build and tests above. The alternate output directory preserves the first build.

```sh
bash scripts/build-sframe-webrtc.sh --verify-rebuild
python3 -B ProtectedMediaHarness/Mandatory/verify_rebuild.py
bash scripts/link-sframe-room.sh --rebuilt iphonesimulator iphoneos
bash scripts/node.sh scripts/test-frame-room.mjs "$FIXTURE_SIMULATOR_ID" --rebuilt
```

To repeat the extra packet checks, run the [observer suite](../scripts/test-frame-receipts.sh) after both builds. The [build script](../scripts/build-frame-receipts.sh) uses the baseline Go toolchain, checks a byte-identical rebuild of the installed server, then modifies a separate disposable copy. The driver checks its binary and patch hashes. It never replaces the local service. The observer runs on loopback with synthetic clients only. Keep the build directory private.

```sh
bash scripts/test-frame-receipts.sh "$FIXTURE_SIMULATOR_ID"
```

## Qualification runs

All room modes use the same [local driver](../scripts/test-frame-room.mjs). After the full build, pass a single mode to `bash scripts/node.sh scripts/test-frame-room.mjs "$FIXTURE_SIMULATOR_ID" MODE`. Only aggregate output is suitable for retention. Child pipes contain disposable keys and synthetic media. Keep build outputs, logs and fixtures outside source control.

| Mode | Evidence |
| --- | --- |
| `--sframe` | Published framework with the isolated Swift module and native adapter. No internal network or NetEq observations. |
| `--sframe-strict` | Instrumented WebRTC. Three generations, wrong key, missing sender or receiver, deadline, server disconnect and deliberate omission. |
| `--barriers` | Withdrawal before arm, freeze, activation or commit. Invalid participant, publication, permission or manager updates, including a clear publication before subscription. |
| `--recovery` | Changed tag, truncation, duplicate, recognized blank, withdrawal after commit, interrupted signaling and lost final probes. |
| `--jobs` | Pause one peer at each of twelve native sites and repeat on the other peer. The last five cover capture and output rechecks, NetEq pull and the final matched-send and matched-insert checks. |
| `--probe-iv` | Match the last GCM probe IV against its sealed sender record. Reject missing IV, altered source or altered ordinal with and without the final probe. Require successful activation and recovery with a valid lost suffix. The private controller carries the boundary. TLS integration remains separate. |
| `--replacements` | Test three generations on each of four builds. A deliberate full leave must empty the server roster before identity reuse. Require two active new participant IDs matching the publications. |
| `--cutoff`, `--disconnects` | Repeat wrong-key shutdown with both receiver roles and force server teardown on the two source builds and the GCM reference. |
| Append `--receipts` | Require the extra relay evidence on a protected room mode. Clear benchmarks use the installed server without the observer. |
| `--gcm-matrix` | The same instrumented scenarios for the GCM format reference. This control uses the shared CUSTOM test path and short ordinal cutoff. It does not exercise the stock manager or the signed suite's IV control. |
| `--transport` | Eleven additional scenarios per format. Run any one by name, for example `--reorder`, `--nack`, `--serverBlank`, `--blackout` or `--networkJob`. Use `--signal` to repeat signaling recovery for both. |
| `--compare` | Clean and impaired playout for separately linked clear, GCM reference and SFrame binaries. Only the marker trials can use the clear executable. |
| `--rebuilt` | SFrame with the other framework, including new-session recovery, loss and markers. |

### What changed after the first runs

- The [gate](../ProtectedMediaHarness/Mandatory/SFrameGate.hpp) withholds authenticated media until release, including the interval after receive commit. It remembers early counters so the same frame cannot be admitted later. The cutoff must leave room for a new frame. The [tests](../ProtectedMediaHarness/Mandatory/GateTests.cpp) cover both edges.
- The [native overlay](../ProtectedMediaHarness/Mandatory/boundaries.py) checks the negotiated Opus mapping, tags NetEq state with its owner and checks final denied buffers for zeros. Transport and NetEq actions retain the same gate through return. Stop refuses new work and waits for admitted synchronous calls before publishing the drained state. Completions joined during the explicit stop have separate counters. A completion past closure counts as late and fails the room test. The test exercises the ordering, without assuming a completed send can be recalled.
- The [Swift overlay](../ProtectedMediaHarness/Mandatory/prepare_sdk.py) watches before subscription, checks a grant against both expected IDs and decodes test updates with the pinned nanopb implementation. Blocking the expected positive grant originally prevented setup. Keeping the publication check active after retirement also prevented track removal. The current sequence closes the gate, removes the completed watch and only then permits unpublish. A new generation installs its own watch. Recording, alternate renderer registration and standard manager attachment are restricted in the fixture.
- An erasure trial discards the probe suffix after five successful probes on each side. Activation uses the frozen sender cutoff. Normal rooms keep the exact delivery check. A separate signaling trial cuts both loopback TCP connections during active audio and joins a new room session in the same processes with fresh tokens, keys and publication IDs. The automatic reconnect paths still retire the gate.
- Twelve bounded pauses cover capture, the encoder, encryption, paced send, decryption, decoder insertion, decoder pull and render. Holding both receivers simultaneously could stall the sender needed for the other side's test. Each direction now gets its own run. Across replacement, the separate [ticket test](../ProtectedMediaHarness/Mandatory/QueueScope.hpp) retains copies on the original callback threads. No destroyed RTC object is retained.
- The [verifier](../ProtectedMediaHarness/Mandatory/verify-room.mjs) opens every seal independently, including failure runs. It checks successful opens against the exact sent prefix in terminal scenarios and reconciles the tail separately. A closed-gate refusal counts as an arrival without an open. The normal and controlled-loss scenarios require exact delivery apart from the specified omissions.
- The [marker detector](../ProtectedMediaHarness/Mandatory/markers.mjs) examines every 10 ms window without fitting or cropping. The initial three repetitions per label gave short or extra runs around the injected loss. Seven repetitions place the same loss inside a steady marker, cover the 256 counter transition and retain all 50 distinct labels. Every label needs 4–19 confident windows, correct order and band, with 6.86–7.15 seconds from first to last. [Negative fixtures](../ProtectedMediaHarness/Mandatory/markers.test.mjs) reject a single inserted foreign marker window, missing edges, gaps, repetitions and wrong senders. The short-label failures remain part of the record. This establishes identity on the longer stimulus, without a claim about arbitrary speech quality.

## Remaining checks

1. Repeat the individual packet checks on the intended integration. The marker verifier partitions NetEq concealment increases by the receiver's sample times before, within and after its detected marker span. The first sample establishes a baseline. Report times cannot establish which speech samples a listener missed. A complete marker sequence alone cannot demonstrate gap-free speech.
2. Verify retained media, pacing and queued ownership through replacement on the supported shipping path. The fixture exercises three retained task types and twelve callback sites. Manual rendering cannot establish disposal of every buffered sample in a distributable build. It has no physical output FIFO or microphone. Verify destruction, latency and interruption behavior on any enabled hardware path.
3. Repeat the build comparison for a distributable configuration and verify logging, key lifetime, notices and binary provenance there. Keep the test taps, pause mechanism, secrets and clear controls out of release products.
4. Keep signed suite 1 tied to LiveKit GCM. The GCM reference cannot qualify the stock manager. It stops before the modulo-65,535 IV index transition and checks the final probe against the local controller. An authenticated activation exchange remains outstanding. SFrame selection requires a distinct signed profile, directional exporter labels, generation and activation binding and renewed peer verification. No production selection or runtime fallback is enabled.
