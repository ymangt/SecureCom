# SecureCom

SecureCom is a SwiftUI prototype for two-person audio calls. The Node.js backend keeps the LiveKit room locked until both enrolled devices approve the same call with ML-DSA-65 signatures. Each screen shows whose approval is still needed and whether the local microphone is on.

[Performance](#performance-engineering) · [Diagnostics](#diagnostics-for-two-device-calls) · [Run locally](#run-locally) · [Verification](#verification) · [Changelog](CHANGELOG.md) · [Versioning](CHANGELOG.md#versioning)

## Motivation

A familiar voice can be cloned and a phone number can change hands. Before opening the room, SecureCom checks whether both enrolled installations approved this specific call.

The prototype supports two test identities, John and Mark. The operator assigns a one-time setup code to each participant. That pairing is the basis for trusting the enrolled signing key. The signatures cover the call approval. They cannot establish who is speaking or authorize instructions given during the conversation.

## Project status

- **Development baseline** — [`v0.3.0-pre-observability`](https://github.com/ymangt/SecureCom/tree/v0.3.0-pre-observability) marks the last tested app and backend before work on cross-device diagnostics. See the [changelog](CHANGELOG.md) for changes since that checkpoint.
- **Requirements** — iOS or iPadOS 27 or later. Physical devices need a passcode, enrolled Face ID and Secure Enclave. The app checks eligibility before showing setup and again before registration.
- **Testing** — Debug and Release calls passed on iOS 27.2 simulators using software keys. The unsigned device build compiled. Signed installation, Face ID, Secure Enclave signing, iPad behavior and two-way audio on physical iPhones still need verification.

## Performance engineering

The first three simulator calls showed a delay of **827–937 ms** between the backend granting access and the other phone applying that decision. After nine changes guided by SecureCom Diagnostics, the same three scenarios measured **0–7 ms**.

That’s **over 99% less delay** in each pair, with **63% fewer synchronization requests per second** overall. This measures how quickly the other phone learns of approval. Human response time and audio startup are separate intervals.

![Paired simulator results for Tests 0004 through 0009. Each rerun reduced approval delay, revocation delay and time to confirm remote microphone shutdown.](docs/images/call-performance.svg)

| Measurement | Before · Tests 0004–0006 | After · Tests 0007–0009 |
| --- | ---: | ---: |
| Final approval to peer state update | 827–937 ms | 0–7 ms |
| Revocation to peer state update | 620–784 ms | 2–9 ms |
| Revocation to confirmed peer microphone stop | 271–585 ms | 96–184 ms |
| Routine state reads per second | 1.92 | 0.32 |
| Synchronization requests per second, including change waits | 1.92 | 0.72 |
| Normal hangups flagged as audio failures | 3 of 3 | 0 of 3 |

The ranges include clock uncertainty. A lower bound of zero reflects the limits of clock alignment. Request rates cover both phones and account for different test lengths.

**Local shutdown was less consistent.** In Test 0008, the phone that initiated the hangup took 189 ms to confirm its microphone stopped, up from 71 ms. About 185 ms elapsed during input suspension. Physical iPhone validation is still pending.

[Read the investigation, all nine changes and the limits of the experiment](docs/diagnostics-performance-followup.md)

### How phones learn about a change

A grant could arrive just after a phone checked the server, leaving it waiting almost a second for the next poll. Now the phone keeps an authenticated `POST /changes` request open with the last version it saw. If the version has already changed, the server responds immediately. The phone fetches `/state` to learn what happened.

![Sequence diagram comparing one-second polling with an authenticated change wait followed by a fresh state read. A seven-second heartbeat and one-second polling fallback keep the phone synchronized.](docs/images/state-sync.svg)

## Diagnostics for two-device calls

**SecureCom Diagnostics** is a native SwiftUI app for macOS. It collects events from both iPhones and the Node.js backend. The report lets you follow a tap through server verification, microphone publication and shutdown.

[The original Test 0006 report](docs/images/diagnostics-0006.png) flagged a disconnect on iPhone B just after a normal hangup. The phone then confirmed that audio had stopped. In Test 0009, the same pair repeated the call with the same person hanging up. The warning disappeared.

![SecureCom Diagnostics showing Test 0009, all three logs and the sequence from starting the call to hanging up](docs/images/diagnostics-0009.png)

<details>
<summary>Compare Tests 0006 and 0009 side by side</summary>

![The native Compare view shows one warning in Test 0006 and none in Test 0009. Both calls ended by hangup.](docs/images/diagnostics-compare.png)

**Wait for access** includes the participants’ time to approve. The performance chart measures the much shorter interval after the backend grants access.

</details>

[Run a test](#cross-device-diagnostics) · [Explore a synthetic report](docs/diagnostic-report-example/Report.md) · [Read the evidence guide](docs/reviewer.md)

## How it works

The backend verifies each approval as it arrives. It issues room tokens only after both approvals pass. Each device controls when it joins audio.

```mermaid
flowchart TD
    John["John signs his challenge"] --> Verify["Backend verifies both ML-DSA-65 signatures"]
    Mark["Mark signs his challenge"] --> Verify
    Verify -->|Missing or invalid| Locked["Room stays locked"]
    Verify -->|Both valid| Access["Room access granted"]
    Access -->|Approved this session| Mic["Check microphone permission"]
    Access -->|After relaunch| Join["Tap Join Audio"]
    Join --> Mic
    Mic -->|Denied| Off["Microphone stays off"]
    Mic -->|Allowed| Token["Backend rechecks access and issues a room token"]
    Token --> Audio["Join LiveKit and publish microphone audio"]
```

1. **Enroll once.** Each installation sends its setup code, ML-DSA-65 public key and, when available, P-256 public key to the backend. Private keys stay on the device. Once enrolled, you can choose **Enable Microphone** before a call. This asks for permission without starting audio. You can also wait until your first approved call.
2. **Approve the call.** Either participant can start the call. Tapping **Approve** requests a single-use challenge tied to the participant and call. On a physical iPhone, each new approval requires Face ID, even if the phone is already unlocked. The app rechecks the call after authentication and before signing. The simulator skips Face ID.
3. **Meet both deadlines.** Each challenge expires 60 seconds after issue. The first verified ML-DSA-65 approval starts a separate 60-second window for the other participant, whose approval must arrive before both deadlines. If that window expires, start a new call. Both screens show the required ML-DSA-65 result and the optional P-256 ECDSA result. ECDSA alone can never unlock the room.
4. **Join audio.** Approving in this session lets audio start when both approvals pass. If you quit and reopen the app during an approved call, tap **Join Audio** to return. Until then the app requests no room token and leaves the microphone off. An ordinary reconnect in the same session retains your choice.
5. **End the call.** Either participant can end it. **Hang Up** saves the local stop request and starts microphone shutdown even during an outage. The device will not rejoin that call after relaunch. Once the backend processes the end request, it revokes both approvals, blocks new tokens and starts [media cleanup](#media-cleanup).

### Reading the call screen

**Live** means the local microphone is published and two distinct SDK readings showed packet progress on the current peer track within the last four seconds. The first packet count establishes a baseline. A quiet or stalled stream can show a waiting state while the microphone is still on. Packet counts cannot confirm what the other person hears.

**Stopping microphone…** means local shutdown is in progress. SecureCom checks the LiveKit audio engine and local publication before reporting the microphone off. If that check fails, **Retry microphone stop** repeats local cleanup. A new audio session waits for cleanup.

If the approval service becomes unreachable, the app marks previous results as out of date and retries automatically. Before the first successful check, call status is unknown. If the server has yet to confirm a hang-up, retry ending the call. Both clients show **Call approvals revoked** and **Room access · Locked** once they learn that the call ended.

All windows share one call session. While active, the app waits for an authenticated change notification and fetches fresh state on a change or after seven seconds. Only the state response can authorize a join. Older servers and failed waits use a one-second polling fallback. The app pauses these checks while inactive and refreshes on return. A system permission prompt can interrupt the app without ending the call. Backgrounding cancels an unfinished approval before submission and clears a pending microphone join. Submitted requests can still complete on the server. Established audio can continue if iOS permits. A confirmed remote end stops it.

## Security design

| Area | Implementation |
| --- | --- |
| Call approval | ML-DSA-65 is required. P-256 ECDSA with SHA-256 is checked separately when available. Each signature binds the same approval policy, participant, call, expiration, and random challenge. [Server verification](Backend/server.mjs) |
| Device keys | Simulator uses software keys stored in Keychain. The physical-device implementation uses Face ID to authorize Secure Enclave signing. [Device identity](SecureCom/DeviceIdentity.swift) |
| Hashing | The backend state stores SHA-256 hashes of unused setup codes and enrollment session tokens. A separate private file retains the original setup codes. Debug Trace displays the first eight bytes of the raw ML-DSA-65 public key’s SHA-256 hash. |
| Room access | The backend issues a 60-second LiveKit JWT authenticated with HMAC-SHA-256 (`HS256`). It permits joining the specified room, subscribing to tracks and publishing microphone audio only. Data publishing is disabled. [Token grants](Backend/media.mjs) |
| Transport | The simulator approval API and LiveKit signaling use loopback HTTP and WebSocket. WebRTC uses DTLS-SRTP for media transport between each client and LiveKit. [WebRTC security architecture](https://www.rfc-editor.org/rfc/rfc8827.html) |

LiveKit is a trusted media server. WebRTC encrypts each device’s connection to LiveKit. End-to-end media encryption between participants remains on the [roadmap](#roadmap).

If secure storage is unavailable, unlock the device and return to SecureCom or tap **Retry**. Setup stays hidden while the app cannot verify the installation. If the registration response was lost, retry with the original participant, server and setup code on the same installation. The app reuses its key and session. If the saved binding is damaged, the installation identifier is missing, or a biometric change invalidated the required key, preserve the existing records and ask the test operator to restore the original test environment or provision a fresh disposable enrollment. The app does not reset keys automatically.

**Why I use both signatures.** I made ML-DSA-65 mandatory to test post-quantum call approval. I kept P-256 ECDSA as an optional check so I could compare results and verification times. NIST’s transition guidance and the November 30 to December 2, 2026 research discussion informed that choice. [NIST guidance](https://csrc.nist.gov/pubs/ir/8547/final) · [November 30 assessment](https://cirg.org/statements/1/) · [December 2 statement](https://www.anthropic.com/news/joint-statement-post-quantum-cryptography)

## Run locally

Use a Mac with Xcode 27.2 or later and two iPhone simulators running iOS 27.0 or later. The latest checks used Xcode 27.3 and Node.js 25.9.0. Run `node --version` in the Terminal tab that will start the backend. The backend requires Node.js 24.6.0 or later.

Install LiveKit with `brew install livekit` or set `SECURECOM_LIVEKIT_BIN` to the server executable. The [local launcher](Backend/start.mjs) uses that override first, then `Backend/private/bin/livekit-server` if present, then `livekit-server` on your path. Keep TCP ports 8787 and 7880 and UDP port 7882 free.

Start both services from the repository root in a dedicated Terminal tab. Leave that tab open during the call.

```sh
npm --prefix Backend ci
npm --prefix Backend start
```

1. Open `SecureCom.xcodeproj` in Xcode. Run the **SecureCom** scheme in Debug on the first iPhone simulator. Open **Xcode → Open Developer Tool → Device Hub**, then open a second window using **File → New Window** in Device Hub. Select the second simulator in that window.
2. Install and launch SecureCom on the second simulator. If Xcode asks to replace the first instance, cancel and use the steps below. Keep both SecureCom windows open.
3. On first use, register John on one simulator and Mark on the other. Leave the approval server at `http://127.0.0.1:8787` and enter the corresponding code from `Backend/private/approval-v2/setup-codes.json`. The service creates this file on first start. Redemption prevents fresh enrollment with the same code. The original file remains on disk. Installations from the original v0.1 prototype need to enroll once under the current approval protocol. Earlier enrollment files are kept separately.
4. Start a call, approve on both simulators, and allow microphone access. **Recent Activity** on each screen shows signing, verification, and audio events. Open **Full Trace** for more detail and use **Clear Trace** to reset that simulator’s trace between runs.

After pulling changes, rebuild and install the app on **both** simulators. Restarting the backend leaves the installed apps unchanged. Open **SecureCom** on each Home Screen for manual testing. If you see **SecureComSmokeTests-Runner**, Xcode installed a helper for the [automated smoke test](#two-simulator-smoke-test). Start that test from Terminal.

<details>
<summary>Install on the second simulator without replacing the first run</summary>

From the repository root, use `xcrun simctl list devices booted` to find both simulator IDs. Substitute them below.

```sh
FIRST_SIMULATOR_ID='first-simulator-id'
SECOND_SIMULATOR_ID='second-simulator-id'
xcodebuild -project SecureCom.xcodeproj -scheme SecureCom -configuration Debug \
  -destination "id=$FIRST_SIMULATOR_ID" -derivedDataPath /tmp/SecureComBuild build
xcrun simctl install "$SECOND_SIMULATOR_ID" \
  /tmp/SecureComBuild/Build/Products/Debug-iphonesimulator/SecureCom.app
xcrun simctl launch "$SECOND_SIMULATOR_ID" com.ymangt.SecureCom
```

</details>

## Media cleanup

The backend ends the call before waiting for LiveKit. If audio access was requested, it waits up to 1.5 seconds for cleanup. A slow response leaves cleanup pending. If LiveKit fails to confirm deletion, the server can return HTTP 502 even though the call has ended. The apps refresh call state and report unconfirmed room closure and participant removal separately. A participant removal can remain pending after room deletion succeeds.

The separate phone profile uses HTTPS on port 8788 and an external LiveKit service over WSS. It attempts both participant removals and asks the provider to revoke prior tokens. It still requests room deletion if a removal fails. A provider response of `not_found` records an absent participant or room. Absence alone does not prove that a token was invalidated. Verify the deployment’s [token revocation behavior](https://docs.livekit.io/frontends/reference/tokens-grants/) before relying on the phone profile. The local simulator service deletes the room with automatic room creation disabled.

Failed cleanup retries stay attached to the original call. The delay starts at one second and doubles up to 30 seconds. The launcher reports outcomes by a process-local sequence number, with counts and retry timing. It omits room names, participant identifiers, credentials and provider error details.

On SIGINT or SIGTERM the launcher stops new requests and allows up to 12 seconds for cleanup, including earlier calls. An incomplete shutdown reports the pending count and exits with a failure status. A crash or forced exit loses in-memory retries. Check the provider for remaining rooms and participants after an interrupted shutdown.

## Verification

### Last tested baseline

At [`86c43c3`](https://github.com/ymangt/SecureCom/commit/86c43c33727f0a279c983583651f2636e97e3af3), the simulator pair was an iPhone 18 Pro and an iPhone SE (3rd generation) on iOS 27.2. Earlier checks also used the iPhone 18 Pro Max.

| Check | Observed result |
| --- | --- |
| Swift and backend tests | 42 Swift tests passed on each of three runs. All 10 backend tests passed. |
| Accessibility | Both UI tests passed on the SE. They covered contrast, clipping, tap targets and maximum text size in portrait and landscape. |
| Debug call | Incoming packet counts advanced on both simulators. Both screens showed revocation after hang-up. |
| Release call | Both devices reported receiving audio. LiveKit counted two active microphone tracks during the call and zero rooms, participants and active microphones after hang-up. Debug controls were absent. |

### Backend and Swift tests

```sh
npm --prefix Backend test
npm --prefix Backend run demo:status
```

The HTTP integration tests cover enrollment, signature verification, replay, challenge and approval expiry, microphone-only token claims, hang-up, and retrying room cleanup after a new call starts. Run the status command in a second Terminal tab with the local services running. It reports LiveKit’s room, participant, and active microphone track counts. During a call, the incoming counters on the two Debug simulator screens report received WebRTC packets.

Run the Swift call lifecycle tests on one booted simulator. Get its ID from `xcrun simctl list devices booted`.

```sh
JOHN_SIMULATOR_ID='john-simulator-id'
xcodebuild -project SecureCom.xcodeproj -scheme SecureCom -destination "id=$JOHN_SIMULATOR_ID" \
  -parallel-testing-enabled NO -only-testing:SecureComTests test
```

### Accessibility checks

Run the following on an enrolled, idle simulator with its local approval service running. The first check audits contrast, clipped text and hit regions at the simulator’s current text size. The second opens the trace at maximum Dynamic Type in portrait and landscape and checks the call and trace buttons. Separately verify VoiceOver reading order, reduced transparency and the controls during a call on hardware.

```sh
xcodebuild -project SecureCom.xcodeproj -scheme SecureComChecks -destination "id=$JOHN_SIMULATOR_ID" \
  -parallel-testing-enabled NO \
  -only-testing:SecureComSmokeTests/TwoSimulatorCallTests/testCallScreenAccessibility \
  -only-testing:SecureComSmokeTests/TwoSimulatorCallTests/testLargeTextCallControlsAndTrace test
```

### Two-simulator smoke test

The test opens SecureCom on both simulators and drives the call as John and Mark. It checks that one approval leaves the room locked and that incoming packet counts advance on both simulators before John hangs up. Both screens must show revocation, and the local LiveKit service must report zero rooms, participants and active microphones afterward.

Follow [Run locally](#run-locally) once to start the services, enroll both simulators, and grant microphone access. Leave the services running. End any active call, then open a second Terminal tab at the repository root. List the booted simulators and replace the two placeholders with their IDs, John first and Mark second.

```sh
xcrun simctl list devices booted
JOHN_SIMULATOR_ID='john-simulator-id'
MARK_SIMULATOR_ID='mark-simulator-id'
bash scripts/simulator-smoke.sh "$JOHN_SIMULATOR_ID" "$MARK_SIMULATOR_ID"
```

Run the same command each time you want to rerun the test. A successful run prints `Both simulator roles passed` and the path to the results folder. Open `John.xcresult` or `Mark.xcresult` from that folder in Xcode. If a test fails, look in the same folder for `John.log` and `Mark.log`.

**What the runner icon does.** `SecureComSmokeTests-Runner` lets XCTest control the regular SecureCom app. Xcode installs and launches the helper each run. Tapping its Home Screen icon directly can show a launch error because it needs an active XCTest session. The script removes the helper when it finishes and keeps the SecureCom app and both enrollments in place.

## Cross-device diagnostics

Build the Mac controller locally with `bash scripts/build-diagnostics-mac.sh`. Open `build/Current/SecureCom Diagnostics.app` and follow the [operator runbook](docs/diagnostics.md). **Start Backend** and **Stop Backend** control the call service independently. In Simulators, [Enrollment profile](docs/diagnostics.md#simulator-enrollment-profiles) selects both devices and their enrollment records while keeping the same project entry point and ports. The default pair uses `npm --prefix Backend start`. The second pair uses `SC_SIMULATOR_PROFILE=iphone17 npm --prefix Backend start`. Stop any Terminal instance first. Keep the project checkout available to the app. **Start Test** arms only this run and can launch the service automatically. **Stop Test** collects the sealed Debug files over pinned HTTPS and the backend file locally. It leaves the call and service running. Debug Trace retains the latest 40 entries separately. Diagnostics captures app events locally. It does not record call audio or send reports to an AI service.

For a later local Codex analysis by test number, see [Reading a saved test](docs/diagnostics.md#reading-a-saved-test). Reports remain in `~/Library/Application Support/SecureCom Diagnostics/` on this Mac. Use the requested test’s saved report folder for analysis.

Use [the synthetic example](docs/diagnostic-report-example/Report.md) and [reviewer guide](docs/reviewer.md) to read a revision offline. The recovery command remains `node scripts/diagnostics.mjs "$work/review" "$work"/input/*.ndjson`. See [experiments and simulator verification](docs/diagnostics-experiments.md) and [signed-device checks still outstanding](docs/diagnostics-hardware.md) before planning a hardware session.

## Provisioning and diagnostic data

The test operator controls `approval-v2/setup-codes.json` under `Backend/private/` for simulators and `Backend/private/phones/` for phones. The service writes this file with owner-only permissions. Keep it out of source control, logs and screenshots. Share each code only with its intended tester. Keep the file private until both enrollments and any registration retries are confirmed, then retire it under the test environment’s retention policy. Enrollment replaces that user’s code hash with the public keys and session hash in `state.json`. Preserve that state for existing installations.

**Recent Activity** shows milestones for the current call. Retry Audio clears earlier audio milestones and revocation clears the previous call steps. **Full Trace** keeps the newest 40 events in memory across calls. **Clear Trace** clears both lists and leaves the installation fingerprint intact. These controls are available only in Debug builds. The trace excludes credentials, setup codes, private keys, signature contents and raw service errors. Treat the fingerprint as a linkable identifier when sharing test evidence.

| Debug measurement | Interval or unit |
|---|---|
| Face ID wait | Device authentication request through completion, including the user’s response. |
| Key construction + sign | Each algorithm’s key construction from previously read data and signing attempt, including DER output for ECDSA. Keychain reads and the separate Face ID prompt are outside the interval. |
| Decode + verify | Backend Base64 signature decoding, canonical encoding check and verification attempt. Public key construction is outside the interval. |
| Approval attempt | From requesting the challenge through completion or failure of the approval attempt, including waits for authentication, foreground checks and network requests. |
| HTTP round trip | Elapsed request time through receipt of the response. Byte counts cover JSON bodies including Base64. Headers and TLS framing are excluded. Signature sizes are measured before Base64 encoding. |
| Audio startup | From checking microphone permission to the first observed incoming packets, including permission wait and sampling delay. |

Use the verification result to distinguish successful and failed attempts. Compare like operations on the same hardware and build. These are elapsed times and include scheduling delays.

## Roadmap

- Validate diagnostic collection, presentation timing and overhead on two signed test devices.
- Test signed builds on two physical iPhones. Verify Face ID cancellation, key continuity, microphone shutdown, audible speech in both directions and provider cleanup.
- Use those measurements to decide where performance work will help.
- Add end-to-end media encryption and define how participants establish and verify their media keys.
- Explore approval policies for calls with more than two participants.
