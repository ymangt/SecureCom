# SecureCom

SecureCom is a SwiftUI prototype for two-person audio calls. **Both participants must approve the same call before audio starts.** A Node.js service verifies a digital signature from each enrolled device before it unlocks the LiveKit room.

[How it works](#how-it-works) · [Diagnostics](#diagnostics-for-two-device-calls) · [Performance](#performance-engineering) · [Run locally](#run-locally) · [Verification](#verification) · [Changelog](CHANGELOG.md)

<p align="center">
  <img src="docs/images/iphone-incoming.png" width="248" alt="Mark has approved. John’s microphone is off and the room is locked.">
  <img src="docs/images/iphone-live.png" width="248" alt="Both approvals verified. John’s microphone is on and he is receiving audio.">
  <img src="docs/images/iphone-ended.png" width="248" alt="Mark ended the call. Both approvals are revoked and the room is locked again.">
</p>

John receives a call from Mark, approves it and sees access revoked when Mark hangs up. These screenshots show the Release build on an iPhone 17 Pro Max simulator running iOS 27.2.

## Motivation

A familiar voice can be cloned and a phone number can change hands. Before opening the room, SecureCom checks whether both enrolled installations approved this specific call.

The prototype supports two test identities, John and Mark. The operator assigns a one-time setup code to each participant. That pairing is the basis for trusting the enrolled signing key. The signatures cover the call approval. They cannot establish who is speaking or authorize instructions given during the conversation.

## Project status

SecureCom runs locally with two enrolled simulators. The [pre-diagnostics checkpoint](https://github.com/ymangt/SecureCom/tree/v0.3.0-pre-observability) established the approval and audio flow. Since then, the project has added a native Mac app to trace calls across devices and used its reports to improve synchronization and microphone shutdown.

The app targets iOS and iPadOS 27 or later. Simulators use software keys. The unsigned device build compiled. **Signed installation, Face ID, Secure Enclave signing, iPad behavior and two-way speech on physical devices still need verification.** See the [changelog](CHANGELOG.md) for the scope of each checkpoint.

## How it works

Once enrolled, either participant can start a call. Each taps **Approve** to sign a single-use challenge for that call. The first verified approval starts a 60-second window for the second. Each challenge also has its own 60-second expiry.

<p align="center">
  <img src="docs/images/call-flow.svg" alt="Both signatures must verify to unlock the room. After a relaunch, tap Join Audio. Without microphone permission the mic stays off. With permission the backend rechecks access before issuing a LiveKit token.">
</p>

If you approve and stay in the app, audio can start as soon as the other person approves. Reopening an approved call requires a deliberate **Join Audio** tap. **Live** means the local microphone is published and the app has seen recent incoming packet progress. Only a listening test can confirm what someone actually hears.

Either person can hang up. Tapping **Hang Up** immediately begins microphone shutdown on that phone, even during an outage. When the backend receives the request, it revokes both approvals, blocks new tokens and tells LiveKit to close the room.

[Call states, deadlines and recovery](docs/call-lifecycle.md) · [Media cleanup](docs/call-lifecycle.md#media-cleanup)

## Security design

| What is checked | How it works |
| --- | --- |
| [Device identity](SecureCom/DeviceIdentity.swift) | Each installation keeps its private keys on the device. Physical iPhones require a passcode, enrolled Face ID and Secure Enclave support. The app requests Face ID for each new approval on those devices. |
| [Call approval](Backend/server.mjs) | Both ML-DSA-65 signatures must verify. Each binds the policy, participant, call, expiration and challenge. The backend also checks P-256 ECDSA when available. ECDSA alone cannot unlock the room. |
| [Room access](Backend/media.mjs) | The backend rechecks access before issuing a 60-second token for one room. The token permits subscribing to tracks and publishing microphone audio. Data publishing is disabled. |

LiveKit is a trusted media server. WebRTC encrypts each device’s connection to LiveKit. End-to-end media encryption between participants remains on the [roadmap](#roadmap).

[Key storage, signature choices and transport](docs/call-lifecycle.md#security-design)

## Diagnostics for two-device calls

**SecureCom Diagnostics** is a native SwiftUI app for macOS. It collects events from both iPhones and the Node.js backend. The report lets you follow a tap through server verification, microphone publication and shutdown.

When you click **Stop Test**, the Mac collects the phones’ logs over pinned HTTPS, reads the local backend log and builds a report. You can reopen it by test number to inspect the timeline, coverage and warnings. Diagnostics records no call audio and sends no reports to AI services.

![SecureCom Diagnostics showing Test 0009, all three logs and the sequence from starting the call to hanging up](docs/images/diagnostics-0009.png)

### Comparing two runs

[The original Test 0006 report](docs/images/diagnostics-0006.png) flagged a disconnect on iPhone B just after a normal hangup. The phone then confirmed that audio had stopped. In Test 0009, the same pair repeated the call with the same person hanging up. The warning disappeared.

![The native Compare view shows one warning in Test 0006 and none in Test 0009. Both calls ended by hangup.](docs/images/diagnostics-compare.png)

**Wait for access** includes the participants’ time to approve. The performance chart below measures the much shorter interval after the backend grants access.

[Run a test](docs/diagnostics.md#managed-workflow) · [Read a saved test](docs/diagnostics.md#reading-a-saved-test) · [Explore a synthetic report](docs/diagnostic-report-example/Report.md)

## Performance engineering

In Tests 0004–0006, the backend had already granted access, yet the other phone took **827–937 ms** to apply the decision. After the changes, the same interval measured **0–7 ms**.

Originally, each phone checked for updates once a second. An approval arriving just after a check had to wait for the next poll. Now the phone keeps an authenticated `POST /changes` request open with the last version it saw. If the version has already changed, the server responds immediately. The phone fetches `/state` to learn what happened.

<p align="center">
  <picture>
    <source media="(max-width: 1011px)" srcset="docs/images/state-sync-mobile.svg">
    <img src="docs/images/state-sync.svg" alt="Sequence diagram comparing one-second polling with an authenticated change wait followed by a fresh state read. A seven-second heartbeat and one-second polling fallback keep the phone synchronized.">
  </picture>
</p>

Diagnostics guided nine changes across synchronization, audio startup, shutdown and event collection. The comparison pairs Tests 0004–0006 (before) with Tests 0007–0009 (after). Each rerun kept the same simulators, caller, approval order and person hanging up.

<p align="center">
  <picture>
    <source media="(max-width: 1011px)" srcset="docs/images/call-performance-mobile.svg">
    <img src="docs/images/call-performance.svg" alt="Paired simulator results for Tests 0004 through 0009. Each rerun reduced approval delay, revocation delay and time to confirm remote microphone shutdown.">
  </picture>
</p>

| Metric | Before → After |
| --- | --- |
| Final approval to peer state update | 827–937 ms → 0–7 ms |
| Revocation to peer state update | 620–784 ms → 2–9 ms |
| Revocation to confirmed peer microphone stop | 271–585 ms → 96–184 ms |
| Routine state reads per second | 1.92 → 0.32 |
| State reads and change waits per second | 1.92 → 0.72 |
| Normal hangups flagged as audio failures | 3 of 3 → 0 of 3 |

The delay from server approval to the other phone updating its state fell by **more than 99%** in each pair. Together, the phones made **63% fewer synchronization requests per second**, including change waits. Human response time, screen rendering and audio startup fall outside that approval measurement.

The ranges include clock uncertainty. A lower bound of zero reflects the limits of clock alignment. Request rates cover both phones and account for different test lengths.

**Local shutdown was less consistent.** In Test 0008, the phone that initiated the hangup took 189 ms to confirm its microphone stopped, up from 71 ms. About 185 ms elapsed during input suspension. Physical iPhone validation is still pending.

[Read the investigation, all nine changes and the limits of the experiment](docs/diagnostics-performance-followup.md)

## Run locally

Use a Mac with Xcode 27.2 or later, two iPhone simulators running iOS 27 or later, Node.js 24.6.0 or later and LiveKit. Run commands from the repository root.

Install LiveKit with `brew install livekit`, then install the backend dependencies with `npm --prefix Backend ci`.

### With the Mac controller

Run `bash scripts/build-diagnostics-mac.sh`, then open `build/Current/SecureCom Diagnostics.app`. See [Mac setup](docs/simulator-setup.md#securecom-diagnostics) for prerequisites and both Terminal commands.

1. Open **New Test → Simulators** and select the enrollment profile. For a fresh pair, use **Start Backend** and follow the [installation and enrollment steps](docs/simulator-setup.md#install-securecom-and-make-a-call). Keep existing enrollments and update both Debug apps in place.
2. Select the two simulators and click **Start Test** with **Launch together** enabled. Diagnostics starts or reuses its backend and presents the phones in separate Device Hub windows. Join the invitation on any already-open app. Check **Participants** for all three logs.
3. Make and approve the call on the phones. Hang up and wait for cleanup. **Stop Test** opens the report and leaves the backend running. **Stop Backend** shuts down the services separately.

### With Terminal

For a manual call, run the command for your pair from the repository root and leave that Terminal tab open. The [Terminal setup guide](docs/simulator-setup.md#terminal) also has copyable command blocks.

**Default pair**

`npm --prefix Backend start`

**Second pair** (`iphone17` profile)

`SC_SIMULATOR_PROFILE=iphone17 npm --prefix Backend start`

Both profiles share the same ports and keep separate enrollment records. Stop the running service before switching profiles or launchers. [Set up both simulators, find the correct codes and troubleshoot enrollment](docs/simulator-setup.md).

## Verification

The [verification record](docs/testing.md#verification-record) separates checks after the performance changes from earlier Release and accessibility results. The latest recorded suites passed 31 Node, 50 iOS and 12 Mac tests, with five opt-in cases skipped.

- [Two-simulator smoke test](docs/testing.md#two-simulator-smoke-test) drives both apps automatically, checks that one approval leaves the room locked, verifies packet progress on both devices and confirms cleanup after hangup.
- [Backend and Swift tests](docs/testing.md#backend-and-swift-tests) exercise enrollment, approval, call state, audio and report handling.
- [Accessibility checks](docs/testing.md#accessibility-checks) cover contrast, clipping, tap targets and larger text in portrait and landscape.

## Roadmap

- Test signed builds on two physical iPhones. Verify Face ID cancellation, key continuity, microphone shutdown, audible speech in both directions and provider cleanup.
- Validate diagnostic collection on hardware and measure screen update timing and recording overhead before choosing further optimizations.
- Add end-to-end media encryption and define how participants establish and verify their media keys.
- Explore approval policies for calls with more than two participants.

## Documentation

| Topic | Guides |
| --- | --- |
| Running calls | [Simulator setup](docs/simulator-setup.md) · [Call lifecycle and Debug trace](docs/call-lifecycle.md) · [Testing](docs/testing.md) |
| Collecting evidence | [Mac operator guide](docs/diagnostics.md) · [Offline recovery](docs/diagnostics.md#one-command-offline) · [Signed-device checklist](docs/diagnostics-hardware.md) |
| Reviewing results | [Evidence guide](docs/reviewer.md) · [Diagnostics experiments](docs/diagnostics-experiments.md) · [Performance investigation](docs/diagnostics-performance-followup.md) |
| Project history | [Changelog](CHANGELOG.md) · [Versioning](CHANGELOG.md#versioning) |
