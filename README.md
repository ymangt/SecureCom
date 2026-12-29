# SecureCom

**v0.5 development · Phase 3.2** · SecureCom is a two-person SwiftUI calling prototype. Both phones compare their installation keys, sign the same call context and verify each other’s acceptance over a private peer connection. The app displays **Peer acceptance verified** and **Microphone off · Audio unavailable**. Both people must see the first message for a successful two-sided check.

[Run the current app](#run-locally) · [Compare phones](docs/pairing.md) · [Approval and relay](docs/approval-service.md) · [Test the integration](docs/testing.md)

The ordinary controls stop at peer acceptance. A separate [opt-in simulator check](docs/testing.md#initial-protected-audio) can continue the same accepted call into a brief microphone session. [Longer calls](docs/testing.md#sustained-protected-audio) use synthetic audio with microphone access denied. Both paths use the same protected media package. The app monitors two-way progress and stops if it loses authority. The two call interfaces and recovery are still pending.

## Earlier release · v0.4.0

The following screenshots, call flow, security design and performance results describe the last audio-capable release on local simulators. In v0.4.0, post-quantum signatures authorized calls and WebRTC encrypted each connection to LiveKit. The server could access the audio.

[How it works](#how-it-works) · [Security design](#security-design) · [Performance](#performance-engineering) · [Run locally](#run-locally) · [Verification](#verification)

<p align="center">
  <a href="docs/images/iphone-incoming.png"><img src="docs/images/iphone-incoming.png" width="31%" alt="John’s phone has approved. Mark’s approval is pending, the room is locked and his microphone is off."></a>
  <a href="docs/images/iphone-live.png"><img src="docs/images/iphone-live.png" width="31%" alt="Mark is live with John. Both approvals are verified, Mark’s microphone is on and audio packets are arriving."></a>
  <a href="docs/images/iphone-ended.png"><img src="docs/images/iphone-ended.png" width="31%" alt="Mark has hung up. Both approvals have ended, the room is locked and his microphone is off."></a>
</p>

<p align="center"><em>Mark’s view of one call, from approval to hangup. Standard Release 40001 · iPhone 17 Pro Max simulator · iOS 27.2</em></p>

## Motivation

A familiar voice can be cloned. SecureCom lets Mark check whether John’s enrolled phone approved this particular call before he answers. A signature cannot identify the speaker or verify a spoken request.

## How it works

When John taps **Approve**, his phone signs a fresh challenge. Mark sees John’s verified approval and a 60-second countdown. The room stays locked until the server verifies Mark’s signature on a separate challenge for the same call.

<picture>
  <source media="(max-width: 760px)" srcset="docs/images/call-flow-mobile.svg">
  <img src="docs/images/call-flow.svg" width="100%" alt="Each phone signs a separate challenge. The service verifies both ML-DSA-65 signatures, then issues individual room tokens. Both encrypted audio connections terminate at LiveKit.">
</picture>

- **Going live.** Each phone checks microphone permission and the media server’s address before joining. **Live** means the microphone is published and packets are arriving on the same incoming audio stream.
- **Recovering.** If Mark quits, John’s phone pauses its microphone when it detects the interruption. Mark must tap **Join Audio** after relaunch. John’s phone waits for two new packet count increases on the same stream and rechecks access before resuming. Both phones must confirm recovery before **Live** returns.
- **Hanging up.** Tapping **Hang Up** saves the request and starts local microphone shutdown even offline. Once the server receives the request, it revokes both approvals and blocks new tokens. [Room cleanup](docs/call-lifecycle.md#media-cleanup) can finish later.

[Full call lifecycle and microphone states](docs/call-lifecycle.md) · [Call diagram](docs/images/call-flow.svg)

## Security design

Both participants trust the operator to issue setup codes to the right people and the approval service to enforce access. Each phone also enforces its own audio deadline during an outage.

| Control | Implementation |
| --- | --- |
| [Enrollment](docs/simulator-setup.md#keep-setup-codes-and-enrollments-private) | A one-time code binds a participant to the installation’s public keys. Server state holds **SHA-256** hashes of unused codes and session tokens. A separate private file holds the original codes. |
| [Key custody](SecureCom/DeviceIdentity.swift) | Simulators store software keys in Keychain. The iPhone implementation requires **Face ID** for each approval and binds **Secure Enclave** keys to the current biometric enrollment. Hardware tests are pending. |
| [Call signatures](Backend/server.mjs) | Both **[ML-DSA-65](https://csrc.nist.gov/pubs/fips/204/final)** signatures must verify. The service checks **P-256 ECDSA with SHA-256** separately when available. ECDSA alone cannot authorize a call. |
| [Replay protection](SecureCom/CallModel.swift) | Each challenge includes a 256-bit random nonce and expires after **60 seconds**. The server marks it used before verifying the signature. The first approval starts a separate **60-second** window for the other phone. |
| [Room access](Backend/media.mjs) | A **60-second JWT** authenticated with **HMAC-SHA-256** (HS256) grants access to one room. Each phone can subscribe to tracks and publish only microphone audio. Data publishing is disabled. |
| [Audio lease](docs/call-lifecycle.md#audio-authorization-during-interruptions) | Only an authenticated check-in for the current session and recovery renews that phone’s **35-second** lease. If either lease expires on the server, the call ends. |
| [Transport](docs/call-lifecycle.md#security-design) | **DTLS-SRTP** protects WebRTC media on each connection to LiveKit. Simulator approval and signaling use HTTP and WebSocket on loopback. |

<details>
<summary><strong>Inspect the signed message and access checks</strong></summary>

The [server](Backend/server.mjs) constructs this UTF-8 message, with one field per line. Angle brackets indicate substituted values.

```text
SecureCom approval v2
ML-DSA-65 required, P-256 ECDSA optional
<call ID>
<participant>
<challenge ID>
<expiration in Unix milliseconds>
<32-byte nonce, unpadded base64url>
```

The [client](SecureCom/CallModel.swift) checks the policy, identifiers, expiry and nonce format before authentication and again before signing the original bytes. The server verifies the signature against its stored challenge and the enrolled public key.

The [room token](https://docs.livekit.io/frontends/reference/tokens-grants/) handles admission. A new token cannot renew an audio lease. Each phone measures the remaining lease from the start of its request, so the network round trip counts against it.

</details>

## Performance engineering

### v0.3 → v0.4 · Call synchronization

In [v0.3](https://github.com/ymangt/SecureCom/tree/v0.3.0-pre-observability), an approval that arrived just after a poll could go unnoticed for nearly a second. In v0.4, the server wakes the waiting phone as soon as the call changes. The phone then fetches fresh state.

<details>
<summary><strong>See the synchronization protocol</strong></summary>

<picture>
  <source media="(max-width: 760px)" srcset="docs/images/state-sync-mobile.svg">
  <img src="docs/images/state-sync.svg" width="100%" alt="With polling, the peer waits for its next timer. A versioned change request wakes on approval so the phone can immediately fetch the current state.">
</picture>

The phone sends its last `X-SC-Version` with an authenticated `POST /changes`. If the version has already changed, the server responds immediately. An HTTP 204 response carries no room permission. The phone reads the decision from `/state`. A seven-second heartbeat and a one-second polling fallback cover missed or failed waits.

</details>

[Three matched pairs of simulator calls](docs/diagnostics-performance-followup.md#measurements) measured the change during v0.4 development. The v0.3 tag predates Diagnostics, so the baseline used the same polling strategy with measurement enabled.

- **Approval propagation fell from 827–937 ms to 0–7 ms.** This measures when the other phone applied the decision. A zero lower bound reflects clock uncertainty.
- **The phones made 63% fewer synchronization requests per second**, down from 1.92 to 0.72 combined, including change waits.

<picture>
  <source media="(max-width: 760px)" srcset="docs/images/call-performance-mobile.svg">
  <img src="docs/images/call-performance.svg" width="100%" alt="Three matched pairs. Approval propagation fell from 827–937 to 0–7 ms, revocation propagation from 620–784 to 2–9 ms, and confirmed peer microphone stop from 271–585 to 96–184 ms.">
</picture>

### Audio startup and recovery

In a [later v0.4 study](docs/release-renewal-benchmark.md#evidence-from-the-phones), the updated apps reported **Live** sooner in all 20 matched pairs of instrumented calls. Median time from approval to **Live** fell **29.8%**, from 1,107.6 to 777.8 ms. Most of the difference appeared during microphone publication.

<picture>
  <source media="(max-width: 760px)" srcset="docs/images/audio-startup-mobile.svg">
  <img src="docs/images/audio-startup.svg" width="100%" alt="Median times from approval in 20 matched pairs. Both mics published in 740.8 versus 409.2 ms, incoming progress in 1,092.7 versus 759.0 ms and both Live updates in 1,107.6 versus 777.8 ms.">
</picture>

Each bar starts at final approval. The chart uses internal app events. The Mac sometimes detected the corresponding screen change several seconds later.

<details>
<summary><strong>Recovery, shutdown and measurement limits</strong></summary>

- **Recovery.** Across all recorded process exits in that study, authorization expired in 8 of 28 earlier attempts and 0 of 21 later attempts. One later recovery lacked a final screen reading. Phones began checking in as soon as audio monitoring resumed. The deadline stayed at 35 seconds.
- **Shutdown.** Across ten matched pairs of normal calls, the median time to mute the peer’s outgoing audio rose from 39.3 to 69.1 ms. Full peer microphone shutdown improved from 152.6 to 133.1 ms.
- **Screen observations.** In Standard Release normal calls the Mac observed both phones ready for another call after a median 1,262 ms, up from 448 ms. Sampling delays make the actual screen transition uncertain.

</details>

[Matched trial data](docs/release-renewal-trials.csv) · [Force-quit recovery](docs/release-renewal-benchmark.md) · [Synchronization and audio changes](docs/diagnostics-performance-followup.md)

## Run locally

Use the [simulator setup guide](docs/simulator-setup.md) to install the pinned tools and [prepare the reviewed SecureMedia archive](docs/approval-service.md#prepare-the-app). The archive is private. A source checkout alone cannot build the iOS app.

1. Finish any older calls and update both apps, the [service](docs/approval-service.md) and the Mac helper together. Keep both installations and their original enrollment profile.
2. Enroll new devices, then compare all 16 groups through an independent trusted channel. Confirm only if every group matches on both devices.
3. Start a call and approve on each phone. Check **Peer acceptance verified** and **Microphone off** on both. Tap **End Call** on either phone, or let the unrenewed approval expire. Both should show **Approvals revoked** and **Locked**.

To run the same checks with temporary devices, follow [the paired test instructions](docs/testing.md#two-simulator-smoke-test).

## Verification

[SecureCom Diagnostics](docs/diagnostics.md) aligns call events from both phones with backend decisions without recording audio. The [reader guide](docs/reviewer.md#reading-v2) explains how to tell a service approval from verified peer acceptance. For [simulator tests](docs/diagnostics.md#choosing-a-simulator-build), choose **Production** for external observations and backend events or **Production with Diagnostics** (the default) for phone logs as well. **Advanced tools** contains Developer Debug.

[Compare two reports](docs/images/diagnostics-compare.png) · [Explore a synthetic report](docs/diagnostic-report-example/Report.md) · [Review evidence](docs/reviewer.md) · [Test procedures](docs/testing.md)

### v0.4.0 verification history

All seven builds and [four targeted simulator calls](docs/release-v0.4.md#four-targeted-calls) passed, including two recoveries after force quit. All 40 calls in a separate simulator reliability run also passed. [Physical iPhone tests](docs/diagnostics-hardware.md) still need to confirm signing, microphone cutoff and audible speech in both directions.

[Verification results and limitations](docs/release-v0.4.md) · [Changelog](CHANGELOG.md)
