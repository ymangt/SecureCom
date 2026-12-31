# Protected audio integration

The private [SecureMedia](../SecureMedia) library connects the Phase 1A peer channel to encrypted audio in LiveKit. The [app](approval-service.md#initial-audio-authorization) uses one protected owner for approval, the TLS handshake and initial audio. Its public controls still stop at peer acceptance. The [hosted app check](testing.md#initial-protected-audio) exercises the operating system microphone path separately from the synthetic pipeline, publication and recovery tests below. Neither establishes speech quality on physical phones.

## Where the audio goes

Each endpoint uses the authenticated TLS session to derive matching sender keys locally. Audio follows a separate path. The diagram shows one direction. In the other direction, the peers use the other sender key.

```text
Control     Peer A  <--- encrypted TLS records via the relay --->  Peer B
               |                                                     |
          derive key A                                          derive key A
               |                                                     |
Audio      Opus → SFrame  ---->  LiveKit forwards  ---->  verify SFrame → Opus
```

The [pairing and approval checks](pairing.md) drive the public package up to bilateral ACCEPT with audio off. The [simulator client](../ProtectedMediaHarness/Integrated/Client.swift) compiled with `SC_PACKAGE` shows the public call interface. Its disposable grant issuer and synthetic identities are test inputs. The [device consumer](../ProtectedMediaHarness/Integrated/Consumer.swift) only checks that the library links.

## What the two endpoints trust

- The caller supplies provisioned origins, a locally verified device pair, the exact approval submitted for this call and the two immutable accepted records. [CallConsent](../SecureMedia/Session/CallConsent.swift) checks the pair, signatures, order, clocks and signed suite `0002`. Slots are stable. The initiator is the TLS client. The order in which people approve does not determine either slot.
- Each [ProtectedAudioCall](../SecureMedia/Session/ProtectedAudioCall.swift) generates one ephemeral peer credential. Send its `publicKey` in the challenge request. Sign the exact 224-byte message that binds the key to the call. Construct a fresh owner for a new attempt. The other key must match the signed peer record. The [TLS adapter](../SecureMedia/TLS/PeerTLS.c) requires TLS 1.3, raw public keys, ML-DSA-65, X25519MLKEM768, TLS_AES_256_GCM_SHA384 and ALPN `securecom-call/3`. No tickets, resumption, early data or negotiation down to another profile.
- TLS carries control records. Each generation binds the approval transcript, generation number and optional recovery UUID. OpenSSL derives a 32-byte secret per sender using this context and separate `EXPERIMENTAL-SecureCom-v3-SFrame-slot1` and `EXPERIMENTAL-SecureCom-v3-SFrame-slot2` labels. The native installer receives the pair once. There is no public media-key API. See [OpenSSL exporters](https://docs.openssl.org/3.5/man3/SSL_export_keying_material/) and the [installation checks](../ProtectedMediaHarness/Integrated/TLSTests.c).
- [RFC 9605 SFrame](https://www.rfc-editor.org/rfc/rfc9605.html) protects the compressed Opus frames. The [pinned Cisco transform](../SecureMedia/Native/cisco.patch) uses cipher suite `0x0005`, AES-256-GCM with HKDF-SHA512, full tags, the sender slot as key ID and no external metadata. The counter starts at zero under each new sender key. RTP timestamps do not supply nonces. The server can still observe participants, timing, packet sizes and routing metadata.
- The [protected SDK](../SecureMedia/RTC/livekit.patch) and [WebRTC build](../SecureMedia/RTC/webrtc.patch) admit a single custom-encrypted microphone publication per participant. Opus has DTX and RED disabled. The [native gate](../SecureMedia/Native/Gate.hpp) checks attachment, direction, source, generation, deadlines and actual send and decoder handoffs. A metadata flag alone never releases audio. See the [earlier comparison](frame-comparison.md) for why the stock LiveKit integration was excluded.

The private SDK starts audio without LiveKit’s camera discovery observers. Camera enumeration returns an empty list and camera capture fails. The [package check](../scripts/verify-protected-release.py) rejects the former discovery symbols in SecureMedia and in the simulator clients. The WebRTC dependency still contains video APIs. The stock SDK remains separate.

WebRTC creates and destroys its encoder and decoder adapters inside its own binary. The bridge passes borrowed byte buffers, lengths and scalar values synchronously. [The build check](../scripts/verify-protected-abi.py) checks for the expected native methods and rejects WebRTC C++ types on the application side. This keeps the two C++ standard library implementations separate.

### Provider refresh during a call

The pinned [LiveKit server](https://github.com/livekit/livekit/blob/v1.14.1/pkg/service/roommanager.go) issues a join refresh and periodic updates. The Go issuer repeats the participant identity, names the standard participant kind and includes the [server's join timestamp](https://github.com/livekit/livekit/blob/v1.14.1/pkg/service/rtcservice.go). That timestamp is [filtered from participant updates](https://github.com/livekit/livekit/blob/v1.14.1/pkg/rtc/participant_signal.go).

The [single-use SDK room](../SecureMedia/RTC/livekit.patch) treats a matching refresh as a notification. It keeps the original token. It never installs the offer, extends the lease, reconnects or starts a new publication. The first matching notification records the join stamp and expiry. Later notifications must keep the stamp and cannot shorten the expiry. Compare the remaining scope, including issuer, subject, room, permissions and sources, with the original. This comparison classifies a callback and grants no authority.

A malformed notification, a change in scope or an attempted room move retires the room. This also applies during setup, before the track watcher is installed, and while pausing. A valid refresh during a pause leaves the gate closed. The app still needs an independent [service decision and fresh authenticated media progress](approval-service.md#established-audio) to renew. The feature remains limited to a single owner and generation in the app.

## Driving one call

The [app adapter](../SecureCom/CallHandshake.swift) verifies zero media counters and closed input and playout through peer acceptance. In the [opt-in hosted check](testing.md#initial-protected-audio) it continues the same call through setup, activation and release, reporting media progress without exposing keys. The [attempt driver](../SecureCom/CallAttemptDriver.swift) owns relay order, cancellation and closure. The separate harness also exercises renewal and recovery.

Use only the public module in `SecureMedia.xcframework`. Embed and sign the accompanying `LiveKitWebRTC` and `RustLiveKitFFI` frameworks with the application. Keep the supplied notices. The SDK is linked inside SecureMedia. Do not simultaneously load the stock LiveKit SDK or another RTC audio owner. The library assumes a trusted process, one exclusive engine, arm64 and iOS 27 or later. Device builds accept canonical HTTPS and WSS origins. Simulator connections use a loopback WebSocket. On the simulator, `ProtectedAudioCall()` selects manual rendering for the lifetime of the call. Synthetic clients use this path. The integrated client also rejects a running system input. The app selects `ProtectedAudioCall.microphoneCall()` before signing on both platforms. Creation never requests access or starts audio.

A microphone call runs the protected probes in manual mode. During release, the owner parks the engine, checks the original track binding again and switches to system I/O. Input starts only after validating the permission, current grant, probe freshness and native gate. The owner verifies the binding and permission again after start. `systemInputRunning` means the nonmanual engine is running with input and output available. Use the post-release counters to check frame progress separately. The simulator cannot attest to acoustic playback or microphone quality.

Create a `CallDescriptor` with the **local** expected origins, the directory origins, the frozen call and the verified pair. Use `call.approval(for:challengeID:issuedAt:expires:nonce:payload:now:)` for each validation of the same challenge. Keep signing in `DeviceIdentity`. Supply the two original record bodies in slot order and the local signed envelope to `CallConsent`. [ApprovalConsumer.swift](../ProtectedMediaHarness/ApprovalConsumer.swift) exercises the entire sequence against a separate Node encoder.

Drive one event at a time using `try await call.advance(event)`. A concurrent operation revokes the call. Associate every result with its attempt and generation. Relay all returned `wire` chunks in order on the same bounded peer lane. Feed peer chunks back as `.wire`, including partial TLS records. Pass transport EOF as `.endOfStream`. Never treat relay delivery, a local write or an SDK connection as proof that the peer accepted a control.

| Point in the flow | Owner action and required evidence |
| --- | --- |
| Fresh | Start with `.start(consent)`. The peer handshake, CONFIRM and ACCEPT must succeed before room access. |
| Accepted | Supply a current local [MediaGrant](../SecureMedia/Session/Authorization.swift) and the exact authorized LiveKit token with `.begin`. Check the intended room, participant and publication before subscribing. |
| Preparing | Drive peer messages and `.poll` at a reasonable cadence. The actor exchanges track IDs under TLS and binds both native endpoints before ARMED. Probes are protected silence. Require authenticated progress on the same receiver, with two advances spaced by at least 100 ms, before READY. |
| Refreshing | Submit a new `.activate` grant. Stop new probes and allow up to 100 ms for the remaining encoder jobs and send handoffs to finish. Every sealed probe must have a successful send. Exchange ACTIVE with each final counter and verify both counters in the two-way RECEIPT. Counters at or below the peer cutoff cannot authorize speech. |
| Confirmed | Submit another current grant with `.release`. The actor rechecks attachment, progress younger than one second and device permission. Capture admission and playout admission are separate. Playout also needs a successful authenticated decoder insertion. |
| Released | Continue processing peer input and polling. Use `.renew` only after a new session-scoped renewal and fresh two-way progress. Foreground, permission, intent and both presence waits must still hold. Each grant needs a strictly increasing revision, the request’s monotonic start time and a conservative deadline. |
| Recovery | Use `.pause` only for an authorized voluntary pause. Stop capture, playout and new handoffs immediately. Join any executing send or insertion within 100 ms, then retire. Disconnect and drain the old generation before PARKED. Replace with fresh sessions and tokens via `.replaced`, initiator first. Supply the same fresh recovery identifier to both sides via `.available`. At resuming, send `.resume` with a fresh grant. Repeat negotiation, probes and both activation checks under new keys. No implicit reconnect or republish. |
| End | Use `.finish` for an orderly local end and deliver its returned close bytes. On peer termination also forward the returned reply. For immediate cancellation or lost authorization use `revoke()` synchronously, then await `close()`. A false return retains ownership and requires another shutdown attempt. Abort on any thrown error. An already revoked call cannot be restarted. |

The actor checks each activation, release and renewal grant before waiting on the SDK and again before acting. A shorter deadline applies immediately. The setup lease cannot be extended by intermediate grants. Limits are 35 seconds per lease, two hours per call, 2^20 seals and incoming authentication attempts per generation, 1 GiB per direction and 1,000 bytes per Opus frame. After release the native gate independently enforces both decoder insertion and two-way progress. Each has four seconds to start and two seconds between advances. The earliest applicable cutoff wins, including at equality. A deadline or integrity failure, ambiguous retirement, participant replacement or lost binding ends the attempt. The caller must still revoke on lifecycle changes and loss of local authority. The engine monitor and drain timeout cannot guarantee completion of a permanently blocked platform operation.

`Output.duplexProgress` contains the start time and the exact send and decoder counts of the last qualifying sample. Live totals can advance while the statistics read is suspended. Only matching samples advance the proof. Release discards probe credit and retains the stream identity and packet baseline. The [receiver](../SecureMedia/Session/ReceiverProgress.swift) requires two new advances at least 100 ms apart. Incoming packet counts, the statistics timestamp and authenticated decoder insertions must advance on the same stream. A fresh local send must accompany the proof. Even a sample that advances only one of these counters sets a lower bound for later samples.

For renewal, use the `MediaGrant` initializer with `requestedAt` from the start of the service request. The actor resamples before applying a positive response, allowing up to 500 ms for lagging statistics inside the one-second authorization limit and the old native deadlines. Use `shortenLease(to:)` for a stricter concurrent read. It cannot grant more time. Use `revoke()` immediately on lost authority, then await `close()`. A failed close retains the owner. A non-nil `retirement` snapshot follows confirmed engine shutdown, callback drain and disconnection and contains only a fixed checkpoint, outcome, generation, release state and counters.

`encoded` counts encoder callbacks. At a drained boundary each is either `submitted` to the pacer or `droppedBeforePacer`. A sealed frame can still be refused at the final send boundary. `sent` counts distinct successful handoffs. A receiver may withhold valid probes or early frames. `inserted` counts successful handoffs to NetEq. Use separate renderer measurements to claim playout. An orderly TLS shutdown proves local queueing only. See [OpenSSL shutdown](https://docs.openssl.org/3.5/man3/SSL_shutdown/).

## Reproduce a candidate

Use a private Apple silicon build machine, the Xcode version in [the lock](../Vendor/ProtectedMedia.json), an isolated iOS 27 simulator, Python 3.13, GnuPG, the pinned Node environment, Git, Perl, Make and the [peer and frame prerequisites](testing.md#isolated-swift-fixtures). Work from the repository root. Set `FIXTURE_SIMULATOR_ID` to the specific booted disposable simulator. The two endpoints run as processes on that simulator. The loopback server and Go receipt build require the pinned [frame prerequisites](sframe-prototype.md#reproduce). No user account, mic, recording or personal simulator is needed.

Prepare the peer and comparison dependencies first. The two WebRTC source builds need substantial time and disk space. A previously downloaded unmodified source tree is usable after verification. A fresh sync and a build from a verified local copy are different claims.

```bash
set -eu
umask 077
bash scripts/build-peer-tls.sh
bash scripts/build-peer-reference.sh
bash scripts/build-frame-fixture.sh
mkdir -p "$PWD/build/Phase1B/production"
w=$(mktemp -d "$PWD/build/Phase1B/production/run.XXXXXXXX")
bash scripts/build-peer-tls.sh --protected "$w/tls"
bash scripts/build-protected-crypto.sh "$w"
bash scripts/sync-protected-rtc.sh "$w"
bash scripts/build-protected-rtc.sh "$w"
python3.13 -B scripts/verify-protected-source.py "$w" --applied
bash scripts/build-protected-sdk.sh "$w"
bash scripts/build-protected-call.sh "$w" iphonesimulator iphoneos
bash scripts/package-protected-call.sh "$w"
python3.13 -B scripts/verify-protected-release.py "$w"
```

The [dependency checks](../scripts/sdk-dependencies.mjs) are shared by the app and protected SDK recipes. Mac packaging changes can be validated separately. `build-protected-sdk.sh` resolves and checks the [independent host](../Vendor/ProtectedSDK/ProtectedSDK.xcodeproj) against its own lockfile under `$w/SourcePackages`. It applies the overlays to a private copy of the SDK. The installed application's Xcode project and dependency graph are outside this build.

Repeat in a different private root with independent build outputs. Compare both roots with `python3.13 -B scripts/verify-protected-release.py "$w" "$second"`. It checks the complete input digest, distribution inventory, architecture, binary and API hashes, link maps, notices and independently linked consumers. A mismatch blocks use of that package. Review changes before updating the pins. Only `shipment/Distribution` is the integration payload. Consumers, link maps, build trees, raw tool logs and instrumentation stay private. The package is unsigned for distribution. Use `python3.13 -B scripts/archive-protected-call.py "$w" "$second" "$destination"` with a new destination directory. The [archiver](../scripts/archive-protected-call.py) requires both builds to produce identical ZIP bytes, checks every entry and writes separate archive and content checksums. Verify the archive with `shasum -a 256 -c archive.sha256` in that directory and verify the extracted Distribution against `contents.sha256`.

Run `python3.13 -B scripts/test-protected-release.py "$w" "$destination/"*.zip` to check [invalid packages](../scripts/test-protected-release.py) against a disposable copy. The checks cover missing or extra files, executable permissions, embedded test or host references, mismatched consumers and modified archive contents. Only the six framework binaries should have the executable bit set.

Run `bash scripts/test-protected-consent.sh "$w" "$FIXTURE_SIMULATOR_ID" "$destination/"*.zip` to exercise the [public consent API](../ProtectedMediaHarness/ConsentTests.swift) from a checked extraction. This uses the same packaged framework twice, first with a fixture that signs the selected profile and then with a fixture that signs the historical profile. Correctly signed historical approvals must pass their own fixture verifier and fail at the current framework, including when the outer profile is relabeled. The same command then compiles a [separate consumer](../ProtectedMediaHarness/ApprovalConsumer.swift) against the extracted public API and runs [independent Node checks](../scripts/test-protected-approval.mjs) for three deployments, two initiators and two approval orders.

## Exercise the boundaries

The following commands use the same private root. The optional trailing numbers on the matrix runner select the initiator and first approver, each either 1 or 2. Omit both to run all four combinations. Run one simulator group at a time.

For **steady-state manual audio measurements**, use an isolated simulator with no other builds or simulator launches in progress. Once after each simulator boot, let the system settle before launching the timing harness. This wait belongs to the benchmark setup. The app’s call path has no startup delay.

```bash
xcrun simctl bootstatus "$FIXTURE_SIMULATOR_ID" || exit 1
sleep 30
```

Record immediate-start trials separately. At package adoption the simulator sometimes reported a finished boot while audio callbacks still had long gaps. Some runs already had missing or extended markers at the synthetic input. Check both input and receiver measurements, preserve every failure and apply the same limits to each. A later pass cannot explain a previous failure. For a targeted check after building the SDK probe client and setting the variables below, use the [recovery scenario](#recovery-timing-check).

```bash
bash scripts/test-fast.sh
export SC_TEST_SUITE=0002 SC_TLS_ARCHIVES="$w/tls" SC_PEER_BIN="$w/peer-checks"
bash scripts/test-peer-tls.sh "$FIXTURE_SIMULATOR_ID"
bash scripts/test-peer-reference.sh "$FIXTURE_SIMULATOR_ID"
bash scripts/test-protected-controls.sh "$w"
bash scripts/test-protected-gate.sh "$w"
bash scripts/test-protected-vectors.sh "$w" "$FIXTURE_SIMULATOR_ID"
bash scripts/test-protected-vectors.sh "$second" "$FIXTURE_SIMULATOR_ID"
bash scripts/test-protected-packets.sh "$w" "$FIXTURE_SIMULATOR_ID"
bash scripts/test-protected-packets.sh "$second" "$FIXTURE_SIMULATOR_ID"
bash scripts/build-protected-probes.sh "$w"
bash scripts/build-observed-client.sh "$w"
python3.13 -B scripts/test-protected-offer.py "$w" "$FIXTURE_SIMULATOR_ID"
python3.13 -B scripts/test-protected-offer.py "$w" "$FIXTURE_SIMULATOR_ID" --publication
python3.13 -B scripts/test-protected-offer.py "$w" "$FIXTURE_SIMULATOR_ID" --transport
bash scripts/build-frame-peer.sh Forwarding
bash scripts/build-frame-receipts.sh
bash scripts/build-frame-receipts.sh --integrated "$w"
python3.13 -B scripts/test-protected-stops.py "$w" "$FIXTURE_SIMULATOR_ID"
bash scripts/node.sh scripts/test-protected-classifier.mjs "$w"
for group in direct package sdk observed external; do
    bash scripts/test-protected-matrix.sh "$w" "$FIXTURE_SIMULATOR_ID" "$group"
done
```

| Group | What is exercised |
| --- | --- |
| direct | Optimized library, SDK and RTC objects with a separately linked manual audio harness. Tests both legitimate media and refusal across setup, activation, recovery, cancellation and shutdown. |
| package | Consumer of only the public framework API. The suite excludes private engine inspection and sample injection. A separate unprivileged client exercises replacement under the same identity. |
| sdk | A separately compiled SDK with [internal callback probes](../ProtectedMediaHarness/Integrated/SDKProbes.swift). Exercise setup refusal, reconnect, republish, room moves, track, participant, permission and token changes. Require fresh two-way progress after matching updates and silence while waiting for peer PAUSE. Check the earlier native lease cutoff during pending renewal with and without a matching update. |
| observed | Independent simulator-only CryptoKit verifier and ephemeral per-frame ledger joined to the local server and socket receipts. Includes first and last synthetic markers across recovery. After finite input, hold further synthetic silence outside the gate and wait for a stable, matched boundary. |
| external | The unchanged packaged client and a separate keyless server. Match final encoder dispositions, counters, header shape, ingress, writes and receiver counts. The test waits for a bidirectional progress checkpoint and counts any subsequent traffic through close. A missing observation fails this run. The server cannot authenticate SFrame or prove playout. |

Set `direct`, `package`, `sdk`, `observed` and `external` to the five private evidence directories printed by the runner. The [report](../scripts/report-protected-matrix.py) requires all four role pairs per group. It checks input and result hashes, each required outcome, peer refusals, individual sender and receiver counts, marker generations and timing before aggregating. The [negative tests](../scripts/test-protected-report.py) alter disposable copies and require rejection even after recomputing log hashes. A focused rerun provides debugging evidence only.

```bash
python3.13 -B scripts/report-protected-matrix.py "$direct" "$package" "$sdk" "$observed" "$external"
python3.13 -B scripts/test-protected-report.py "$direct" "$package" "$sdk" "$observed" "$external"
python3.13 -B scripts/verify-protected-release.py "$w" "$second"
```

After the five groups finish, run the [two focused regressions](../scripts/test-protected-repeats.py) on the same isolated simulator. The first launches 64 fresh pairs in the role order of the camera discovery crash and requires every pair to reject a changed binding message. The second runs three rounds of the ten-call sequence that once lost three labels. The same checks for receiver observations, first and last marker timing and both recovery generations apply. These results are separate from the five groups. Set `repeats` to the evidence directory printed at the start of the run. The offline check reads the retained logs and fingerprints without launching any process on the simulator.

```bash
python3.13 -B scripts/test-protected-repeats.py "$w" "$FIXTURE_SIMULATOR_ID"
# For an offline check, use the directory printed by that command.
python3.13 -B scripts/test-protected-repeats.py --verify "$repeats"
```

Build the observer and use the controller from the same revision. In `markers` and `recover`, the observer requests [scheduling for each synthetic feed](#calls-after-a-restart) after release. The controller requires confirmation and increasing callback timestamps for both input and playout. An old client or controller fails this check. The direct client, ordinary SDK probes, packaged consumer and external verifier retain their existing behavior. Keep the original signal, order, timing and delivery checks in every run.

The [driver](../ProtectedMediaHarness/Integrated/rooms.mjs) also accepts explicit scenario names for a narrow rerun. The [ledger](../ProtectedMediaHarness/Integrated/ledger.mjs) keeps only counts and timing summaries in its output. Its per-frame joins and marker measurements use synthetic material in memory. The production library exposes no digest stream, key observer or test source. Each matrix group fingerprints its inputs and retains private verdicts. Preserve failed runs. A later finite-input run cannot establish the fate of a packet from an earlier abrupt shutdown.

The [packet checks](../ProtectedMediaHarness/Integrated/PacketTests.cpp) use the pinned WebRTC packet writer and parser. They change timestamps, sequence numbers and source identifiers across a forwarding hop, exercise retries, and verify that clear Opus closes playback. The [separate host control](../scripts/test-protected-classifier.mjs) sends known clear Opus and known SFrame to the keyless observer. A valid-looking header alone cannot establish confidentiality or integrity.

The manual audio tests check the original [calibrated marker criteria](sframe-prototype.md) at both the input and the receiver. The [simulator fixture](../ProtectedMediaHarness/Integrated/Client.swift) prepares the complete synthetic reference before the first mixer submission starts the player. Each submission holds up to ten 20 ms blocks, at most 9,600 frames at 48 kHz. That fits the pinned mixer converter and reduces the risk of running out of queued input during a scheduling pause. The reference, trailing silence, ten-millisecond callback measurements and elapsed-time limits stay the same.

Each direction must recover all 50 ordered labels in the correct band, with 4–19 confident 10 ms windows per label and a total of 6.86–7.15 seconds. First and last marker delays must each be between zero and 250 ms on the shared simulator clock. A single stretched label can fail even when the total duration passes. Check each generation separately. A count, order or band error fails even if there is also a [restart timing miss](#calls-after-a-restart).

The [conformance fixture](../ProtectedMediaHarness/ProtectedVectors.cpp) links each build’s actual SFrame and OpenSSL static libraries. It reads 289 header examples and the [suite 5 example](https://www.rfc-editor.org/rfc/rfc9605.html#appendix-C.3) from a pinned public test file. It checks both directions, disabled suites, key replacement, metadata and tags. The example’s extended key ID and metadata are confined to this fixture. The call profile uses only IDs 1 and 2 with no external metadata.

The [shutdown fixture](../ProtectedMediaHarness/ProtectedShutdown.cpp) inserts a valid frame before every interruption. Its original 104 cases close the gates with work queued, sealed, sent, opened or already inserted. It checks both directions with a stop, a voluntary pause, a lost binding and an expired grant. After the stop it retries pending operations and requires zero new send or decoder callbacks at the retired endpoint.

An additional 16 cases retire the receiver just before the sender hands off a frame or during that handoff. The sender is still active and must report success. The receiver must refuse the late frame, leave the output buffer untouched, preserve its final counts and keep playout off. These native checks establish local behavior. They cannot locate an individual packet from a separate call.

The [matched shutdown test](../scripts/test-protected-stops.py) keeps immediate hangup separate from two controlled endings. For the packaged consumer the [checkpoint](../ProtectedMediaHarness/Integrated/ledger.mjs) needs fresh sends on both sides, matching receives and at least one decoder insertion per endpoint since startup. Both advances must be less than 16 ms old and the reply must arrive within 250 ms of starting the check. Equality fails. The final ledger still includes any later sends through close. A checkpoint timeout fails the trial and reports aggregate poll counts. It cannot establish packet loss. Immediate hangup never waits for that checkpoint.

In the two observer arms, both processes use the same simulator clock. The [observer](../ProtectedMediaHarness/Integrated/Observed.mm) brackets each successful send and the local stop, invalidation or successful pause. Repeated notifications contribute the earliest entry and earliest return for that generation. The [reader](../ProtectedMediaHarness/Integrated/ledger.mjs) reports how many handoffs finished before the peer began stopping, overlapped that interval or started after the peer returned. Equality counts as overlap. It counts local overlaps separately and rejects sends starting after local retirement or plaintext opened from a send that began after peer retirement. Each missing frame keeps only its distance in nanoseconds from the peer's stop. These clocks cannot show the exact instant a packet reached the other device or explain an earlier trial that lacked timestamps.

Each immediate stop reports two results. Stopped always has to pass. Both phones confirm the stop, neither starts a send after its own stop and nothing sent after the peer stopped is ever opened. Delivery is one of three results.

| Delivery | Meaning | Verdict |
| --- | --- | --- |
| Complete | Every sent frame arrived. | Pass |
| Explained tail | Only the last frames are missing. Each finished sending no more than 0.4 ms before the peer's stop began and started no later than 20 ms after it finished. Add any gap the test planned between the two stops to the second limit. | Allowed and recorded as missing |
| Unexplained | Anything else, including a gap before a later received frame or a missing timestamp. | Fail |

The first limit is the longest send to receive time measured on a settled simulator. The second is one audio frame. The [stop suite](../scripts/test-protected-stops.py) rechecks both limits and reports both signed distances in nanoseconds for every missing frame. Even when the server wrote no copy of a missing frame, the write count for all other frames must reconcile. A repeated write cannot explain a tail. Controlled endings must deliver every frame. Direct, packaged and SDK clients have no such clocks in the matrix, so a missing receive at their close is a record only. A receive count above the peer's sends fails. Seven matrix scenarios that differed at close also run on the observer client, which has the clocks.

[Native tests](../ProtectedMediaHarness/Integrated/GateTests.cpp) exercise key absence, deliberate clear Opus, replay, reordering, source binding, lifetime, counter exhaustion, stale workers, in-flight handoffs and the real-time fence. Sanitizers cover the host gate, harness and Cisco sources. The OpenSSL archive and full RTC application are outside that sanitizer claim. These checks complement the [acceptance plan](e2ee-acceptance.md) and [earlier synthetic measurements](sframe-prototype.md). They do not establish real microphone, speaker, route-change or physical interruption behavior.

### Initial sender negotiation

Publication can finish before the sender has a synchronization source identifier (SSRC) or both connections report readiness. The session watches the exact track and transport pair before waiting. The original six-second subscription budget covers the initial sender source and both initial connections together. Only a single active encoding awaiting its first SSRC or the original connections reporting new or connecting may wait. Failure, disconnect, retirement, an invalid binding or expiry closes the attempt. Recheck before the one native bind. After binding, both connections must stay connected.

Use `--publication` to delay each endpoint independently just before and just after its real audio publication by 125 or 4,639 ms. With `--transport`, a disposable SDK reports an already connected initial publisher or subscriber as new or connecting for 350 ms. The call must still complete. A persistent wait must time out and a failed state must stop on the first check, both before probes. Each group runs 32 cases across the caller and approval orders. No test delay or readiness override enters the distributed SDK.

The [publisher ordering check](../scripts/test-protected-offer.py) above copies the test SDK into a new private directory. It holds the responder’s first publisher offer until that endpoint observes the missing SSRC. Run these three cases with each caller and both approval orders.

- Send the delayed offer. Require both endpoints to release and close.
- Send the offer but keep reporting the initial identifier as unavailable. Record that an identifier did arrive underneath the fixture. Require the original subscription timeout and confirmed shutdown.
- Keep the offer back. The pinned server sends a participant update that no longer matches the binding. Require the watcher to retire the gate and the endpoint to stop before probes.

Each test checks which endpoint actually ran the scheduling action. It records the exit code and checks the steps on each phone independently. Both phones must accept and enter setup in order. A successful run needs both probe and receipt sequences, release and a clean close. A refusal needs exactly one matching retirement cause, then the [expected checkpoint](#replay-startup-checks-offline) before the terminal error. A launch error or another refusal cannot satisfy the requested outcome. The fixture uses manual rendering only. Its changes stay out of the distributed SDK.

### First boot and next call

The instrumented simulator clients check the input and output independently. Both must have callbacks before release. Each probe checks for early non-silent samples under the same lock that starts measurement. It also checks for early samples before discarding a generation or acknowledging a clean exit. A peer can close without reaching release, so a successful close alone does not establish that it had callbacks. The packaged consumer has no PCM probes.

On the SDK simulator client, the [startup observer](../ProtectedMediaHarness/Integrated/Startup.mm) reads the current capture and playout permissions immediately before and after checking an unexpected non-silent buffer. It also keeps the reading from the previous audio callback. The driver logs only categories. An unobserved boundary has no release ticket yet. Closed, capture, render and both describe the permissions at each read. A raw render callback happens upstream of the final output check. Each direction is judged by its own permission. Sound fails the call if that permission was closed or unobserved immediately before or after the check. A capture buffer was filled after the previous callback, so capture must have been open there too. The receiver mutes incoming audio in each callback until playout opens, so its first buffer can only arrive in the first open callback and playout needs only the two current readings. Otherwise the driver logs a `permittedSound` row with all three readings and the call continues. Clients without these readings fail on any early sound. Every SDK run reports a setup refusal with a named stage from a fixed list or `other`. No ticket, sample value or participant identifier appears in these observations.

Use a private SDK probe build with the iOS 27.2 runtime. The [startup check](../scripts/test-protected-startup.py) creates its own iPhone SE simulator, runs the two-process recovery case immediately after boot completion and runs it once more on the same simulator. Neither call requests microphone access. Leave the Mac free of unrelated builds and simulator runs while measuring.

```bash
python3.13 -B scripts/test-protected-startup.py --run "$w"
# Set startup to the private startup directory printed by the runner.
python3.13 -B scripts/test-protected-startup.py --verify "$startup"
```

The runner deletes only the temporary simulator. It keeps the boot log, both trial logs, relative start and end times, exit codes and input and result hashes. The second call is a separate control. If either call fails, the comparison fails. Read the source rows first, then the receiver rows, marker delays and final shutdown result. A first boot of a new simulator and a restart of a previously provisioned simulator can have different workloads. Neither is a substitute for the [application check](testing.md#initial-protected-audio).

### Calls after a restart

The [restart test](../scripts/test-protected-restart.py) creates its own iPhone SE simulator and makes one call to turn it into a used one. It then restarts the simulator eight times, alternating between a 30-second wait and an immediate call. Each restart makes a first call and a next call. The runner refuses to start unless the Mac is on power and idle with no other simulator or build running. Once it has started, every call counts and none is repeated.

Use the current [SDK probe client](../scripts/build-protected-probes.sh). The restart client and the [independent observer](../scripts/build-observed-client.sh) both request the [ordinary application scheduling role](../ProtectedMediaHarness/Integrated/RestartScheduling.hpp) when they play a measured synthetic signal. Only the restart schedule also launches the pinned local server with `/usr/sbin/taskpolicy -a` and records the separate elapsed-time rows. Both client processes exit after each call. The app, library, WebRTC clock and simulator services stay unchanged.

At the start of each synthetic feed, the manual audio thread requests interactive quality of service so that the encoder can inherit priority. The feed also depends on WebRTC's network and worker threads. The fixture temporarily raises their priority for the feed and releases both overrides on success or error. The client fails the measurement if it cannot confirm the application role, renderer setting, unique worker pair or successful cleanup. A change to WebRTC's thread names requires review.

The [standalone simulator test](../ProtectedMediaHarness/Integrated/RestartSchedulingTests.cpp) checks both generations through the Swift bridge, queue inheritance, absent and duplicate workers, unrelated threads and early-exit cleanup. To check both fixture builds on an existing test simulator, set `id` to that simulator’s UDID.

```bash
for fixture in SC_SDK_PROBES SC_OBSERVER; do
  xcrun --sdk iphonesimulator clang++ -target arm64-apple-ios27.0-simulator -std=c++20 \
    -D"$fixture"=1 -Wall -Wextra -Werror ProtectedMediaHarness/Integrated/RestartSchedulingTests.cpp \
    -o "$w/scheduling-$fixture" || exit 1
  xcrun simctl spawn "$id" "$w/scheduling-$fixture" || exit 1
done
```

Run the restart schedule separately on a quiet Mac with no simulators booted.

```bash
python3.13 -B scripts/test-protected-restart.py --run "$w"
# Set restart to the private restart directory printed by the runner.
python3.13 -B scripts/test-protected-restart.py --verify "$restart"
```

Every waited call and every next call must meet the original playback limits. A call made at once records its playback timing as deferred to v0.6 phones, whether or not it met the limits, and is never counted as a pass. The first call on the new simulator is preparation and records its timing in the same way. Any other failure in these calls still fails the test.

Use `--verify` with the exact inputs that produced the run, including the original reader scripts. When reviewing an earlier run with newer rules, verify the original input and result hashes first. Record the newer interpretation separately and keep the original manifests intact.

Check the audio windows and the elapsed time separately. Counting 10 ms windows can miss a pause that affects both participants. Each `markerSpanUs` row identifies a generation and sender, then gives the elapsed microseconds from first to last detected marker at that source and its peer. The restart check requires both spans in 6.86–7.15 seconds, including on immediate calls. Their difference must equal the change from first to last delay on the next `markerLatencyUs` row. The separate checks on individual tones and delays still apply. A missing span or a slow shared clock cannot be deferred as a receiver timing issue.

Only receiver timing can be deferred. A stretched label can be the sole timing miss. Require all 50 labels in the correct order and band, at least four confident windows per label, valid source and callback measurements, nonnegative delays and both directions in each generation. Check the permission readings, retirement and final counters even on a timing miss. A marker error with no measured timing miss fails. The summary keeps the receiver slots and the two signed send-minus-receive differences in sender order, including the preparation call.

### Replay startup checks offline

Keep the successful startup pair and the three setup directories from the same build. Set `offer`, `publication` and `transport` to the result directories printed by the corresponding commands.

```bash
python3.13 -B scripts/test-protected-startup-evidence.py "$startup" "$offer" "$publication" "$transport"
```

Each scheduled refusal must show a single checkpoint for the responding endpoint after its retirement cause. A pending or withheld sender offer reports `senderSource`. An initial transport timeout or failure reports `initialTransport`. Successful schedules have no refusal checkpoint.

The [replay test](../scripts/test-protected-startup-evidence.py) rechecks the originals before and after changing temporary copies. It checks for a failed first call hidden by a successful next call, altered timing or roles, missing receipts, conflicting shutdown results and progress attributed to the wrong phone. It needs no simulator, microphone or service. Use a new publisher run if your old records lack exit codes.

### Recovery timing check

Use the private build and the disposable simulator selected above. This checks two generations of synthetic audio with slot 2 starting and approving first. Keep the steady-state run and any separate startup experiment in different logs. Run once for each condition. Use the original exit status and do not retry a failed trial into a passing result.

```bash
(
  set -eu
  umask 077
  unset SC_PACKAGE SC_AUDIT SC_EXTERNAL SC_ABRUPT SC_TRACE
  export SC_TEST_SUITE=0002 SC_TLS_ARCHIVES="$w/tls" SC_PEER_BIN="$w/peer-checks"
  export SC_SDK_PROBES=1 SC_INITIATOR=2 SC_FIRST=2
  python3.13 -B scripts/verify-protected-release.py "$w"
  python3.13 -B scripts/verify-protected-release.py --audio-only "$w/sdk-probe-client" "$w/protected-client"
  log=$(mktemp "$w/recovery.XXXXXXXX")
  echo "Synthetic timing log in $log"
  bash scripts/node.sh ProtectedMediaHarness/Integrated/rooms.mjs "$w" "$FIXTURE_SIMULATOR_ID" recover >"$log" 2>&1
)
```

A pass requires the command to succeed and end with `trials 1 2 2`. Look for the two `source` and two `markers` rows per generation, the `callbackGapUs` measurements and both directions of `markerLatencyUs`. A malformed source sequence cannot establish a transport delay. A valid source with a bad receiver sequence still fails. No measured result from this setup establishes ordinary microphone availability or speech quality.

## Simulator measurements for the selected build

**Current SecureMedia distribution** `9422d84958e1`

The fast suite checks this identifier and the [archive name](../Vendor/ProtectedApp/archive.sha256) against the [distribution manifest](../Vendor/ProtectedMedia.json). Local preparation checks the ZIP against its separate full SHA-256 and verifies the extracted inventory. Release checks compare the embedded frameworks with that distribution.

This Phase 3.2 distribution supersedes the Phase 3.1 build `deecbf4ed964` and the initial microphone build `b2e7dbb52433`. The Phase 2 package was `7f92c1cb3d7c`. The [Phase 2.1 recheck](pairing.md#package-recheck) and [Phase 2.2 recheck](pairing.md#phase-22-recheck) each covered 996 scenarios, including the additional grant and replacement controls. The measurements below preserve the original Phase 1B baseline.

### Phase 3.2 package and startup

Two independent builds matched on 268 files, six framework slices and the archive. Only the simulator and device SecureMedia binaries changed from the earlier Phase 3.2 checkpoint. The public interface stayed the same. The package verifier rejected all 26 altered inputs.

All 1,152 cases passed the five-group matrix across four caller and approval orders. The receiver recovered 3,200 markers. All 137 altered reports were rejected. The independent observer matched 11,379 sends, server writes and receives. The external observer matched 1,861. Across the 184 immediate-close snapshots in the other three groups, 20,219 seals and sends corresponded to 20,217 receives at close. Both differences occurred in direct calls. The additional 64 refusal cases and 30 repeated trials passed, including 1,200 receiver markers and 11,492 matched sends.

In a separate instrumented startup comparison, four calls immediately after restarting the same SE simulator missed playback deadlines. The independent observer matched all 6,691 sends in those calls to server writes and receives. The first call on that new simulator and all five warm calls passed. These results show why the reader evaluates frame delivery and on-time playout separately. The comparison used a temporary timing observer, with no changes to app scheduling, marker limits or audio settings.

With the selected SDK client, all eight immediate and warm trials on four fresh SE simulators passed. A fifth SE passed its first two calls and every warm control, but two of three calls immediately after restarting it missed playback requirements. One stretched a marker. The other identified only 198 of 200 receiver labels and exceeded the duration and latency limits. A settled 17 Pro control passed, giving 15 of 17 overall. A separate timing run also stopped once during attachment before playback measurement. Twelve shorter setup checks subsequently passed without identifying the failed binding condition.

A simulator-only experiment limited the rate at which the manual renderer caught up after a scheduling delay. It eliminated rapid callback bursts but still failed three of four immediate restart trials. The original loop failed four of four in that comparison. All eight warm controls passed. The experiment is excluded from this build. Keep the original timing requirements and record fresh boot, restart and warm outcomes separately.

In the final matched shutdown run, all 18 controlled cases matched 2,795 sends to writes and receives. Eight of nine immediate stops passed strict delivery. In the remaining case the server wrote the final frame and the receiver had no matching observation by close. Both clients reported retirement. Completing a local stop does not establish delivery of every frame.

A separate 108-call comparison varied caller order and delayed the pause handshake. Three of 36 immediate endings in the original observer missed one final receive each. The timed observer matched all sends in 36 immediate and 36 controlled calls. One immediate call had a sealed frame with no successful send. The timed calls do not explain the three earlier differences. No delay was added to hangup and no failed delivery was reclassified.

A separate 20-call synthetic comparison varied which participant paused first. All four simultaneous cases and four controlled endings matched every send. With requests staggered by 2, 8 or 24 ms, seven of twelve calls failed strict delivery. All ten unmatched sends went toward the participant asked to pause first. In five of the seven cases, the last successful send handoff began after the other participant’s gate had completed its pause operation. One handoff overlapped that operation and one finished just before it. This demonstrates an ordering that can produce an unmatched send. It cannot establish what happened to a frame in a different call.

On 31 December 2026 UTC the [updated checks](#calls-after-a-restart) ran on the same distribution. The stricter reader verified the saved 1,152 matrix cases and 3,200 receiver labels and rejected 151 altered reports. All 41 stop cases passed. All 40 immediate directions delivered every sent frame.

On the original simulator build all four waited first calls and eight next calls met the playback limits. One immediate call met the limits and two had timing-only misses. In the other immediate call receiver 2 detected 52 runs for 50 source labels, with two order errors and a 442.440 ms final delay. The final delay in the opposite direction was 487.502 ms. The sequence failed independently of the timing deferral. The preparation call also recorded 423 sends against 422 peer receives in one direction. The totals alone cannot explain that difference.

### Separate simulator clock experiment

One isolated 17-call run resumed manual audio at normal intervals after a missed wakeup. The 68 receiver sequences contained all 3,400 labels in order. All four waited first calls and eight next calls met the playback limits. One immediate call measured 7.24 seconds of audio against the 7.15-second limit. Timing on all four immediate calls remains deferred. Two final snapshots each had one unmatched send.

Counting 10 ms audio windows excludes stalls between callbacks. On one immediate call the longest receiver sequence measured 7.12 seconds in audio windows, while the first and last detected receiver timestamps were up to 8.47 seconds apart. The source also slowed down. This fixture used a different simulator framework and cannot qualify the distributed build or establish the cause of the original sequence failure.

### Simulator scheduling results

On 31 December 2026 UTC the [restart check](#calls-after-a-restart) used the original distributed framework. Scheduling the renderer alone could keep the source on time while delivery still stalled. In a paired diagnostic the longest interval between sends was 73 ms at the endpoint with temporary worker overrides and 190 ms at the other endpoint. The latter direction had one stretched tone.

With both endpoints using the revised fixture, all 17 calls met the original limits and the additional elapsed-time check. All 3,400 receiver labels were present in order. Receiver spans were 6.959–7.038 seconds. The maximum measured first or last delay was 92.417 ms. Final counts agreed in all 34 directions, with 14,177 sends and 14,177 receives. Ordinary cold and warm startup also passed with restart scheduling disabled.

These measurements apply to this simulator run. Immediate restart timing on physical phones remains a separate check. The earlier failed calls retain their original results.

### Original Phase 1B baseline

The 26 December 2026 UTC run used distribution `ee1723b94363`. The five groups passed all **972 two-party scenarios** with both caller roles and both approval orders. The two endpoints ran on one isolated simulator. The direct, SDK callback and independently observed groups recovered all **3,200 receiver labels**. Relative to their input timestamps, the first labels arrived after 32.8–72.8 ms and the last after 31.1–59.5 ms. The largest recorded callback gap was 20.4 ms. These tests do not measure a physical microphone or speaker.

### Controlled endings

The independent verifier compares authenticated plaintext with the original compressed audio in memory. It runs only in the observed build. The packaged client uses its public API. The external server checks packet structure and counts without a media key. These two groups exercise separate calls.

| Measurement | Independent verifier | Packaged client and keyless server |
| --- | ---: | ---: |
| Two-party scenarios | 24 | 20 |
| Sender and generation combinations | 56 | 48 |
| Encoded frames | 12,320 | 2,441 |
| Dropped before pacing | 1,004 | 605 |
| Submitted for pacing | 11,316 | 1,836 |
| Protected sends | 11,316 | 1,836 |
| Successful server writes of those frames | 11,316 | 1,836 |
| Corresponding receiver observations | 11,316 | 1,836 |
| Decoder insertions | 10,664 | 1,265 |
| Missing protected observations at close | 0 | 0 |
| Server silence indicators written | 130 | 141 |
| Failed writes of server silence indicators | 0 | 0 |

The observed build accounted for all 1,004 pre-pacing drops. The synthetic source held 296 callbacks, the gate refused 706, and the queue dropped two. Every sealed frame had a completed send. The receiver withheld 652 protected frames, including probes and early arrivals. Every decoder insertion in this group was traced to a successful authenticated open.

The packaged client saw 571 more receive events than decoder insertions. Its external observer cannot classify every local decision. No further sends occurred after the final matched checkpoints. Server silence indicators are separate from peer SFrames.

For the 56 observed sender and generation combinations, the range of per-frame medians was 8–24 µs for sealing and 7–16 µs for opening. The corresponding ranges for the 99th percentiles were 21–110 µs and 13–52 µs. The measurements include simulator instrumentation and exclude the handshake. They do not predict iPhone battery use or end-to-end call latency.

### Immediate hangup

The other three groups stop without waiting for delivery. They read final counters when local shutdown returns. The table includes only successful duplex cases and only the final generation of each. A protected frame can still be waiting to be sent, and a sent frame can still be in transit when the receiver stops. The last three columns sum positive differences separately for each sender. A receive surplus can include duplicate arrivals. No opposing differences cancel.

| Group | Duplex cases | Seals | Sends | Receive events | Seals over sends | Sends over receives | Receives over sends |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Direct | 92 | 11,776 | 11,774 | 11,772 | 2 | 2 | 0 |
| SDK callbacks | 4 | 3,330 | 3,330 | 3,330 | 0 | 0 | 0 |
| Packaged | 88 | 5,293 | 5,290 | 5,288 | 3 | 2 | 0 |

Across 184 such endings, five encrypted frames had no counted successful send. Four sends had no matching receiver count at close. No direction showed a surplus of receives. These snapshots cannot locate individual frames. Revocation does not wait for delivery. The historical run with 552 unmatched observations also lacks retained per-packet identifiers. Later calls cannot establish the fate of those packets.
