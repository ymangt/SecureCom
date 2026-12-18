# SecureCom

SecureCom is a SwiftUI prototype for two-party call approval. Each participant signs a short-lived challenge with an enrolled ML-DSA-65 key. The backend verifies both participants’ ML-DSA-65 signatures before granting audio room access. Both screens also show the result of the optional P-256 ECDSA check for each participant.

## Motivation

SecureCom starts with **authentication before room access**. Voice cloning can make an impersonator sound familiar, and a SIM swap can transfer control of a phone number. SecureCom requires proof that both enrolled installations approved this specific call. A convincing voice or control of a phone number cannot provide that proof on its own.

The physical-iPhone implementation asks for Face ID for each new approval, even if the phone is already unlocked. The proof shows that the enrolled key signed the challenge for that call. The backend relies on the one-time setup code to associate that key with a person.

**Device requirements.** The minimum is iOS or iPadOS 27. Physical devices need Secure Enclave, a passcode and enrolled Face ID. SecureCom checks eligibility before showing setup and again before registration. ML-DSA-65 is required. Optional P-256 signing cannot replace it.

**Test status.** Verified on iPhone 18 Pro and Pro Max simulators running iOS 27.2 with software signing keys. The physical-device Release target was built without signing. Hardware Face ID, Secure Enclave signing, iPad behavior and two-way audio on physical iPhones remain unverified.

This version supports two test identities, John and Mark. WebRTC protects audio in transit between each device and LiveKit. Larger groups and end-to-end media encryption are future milestones.

## Simulator demo

**v0.2 · ML-DSA-65 call approval.** John approves first and the room stays locked. After Mark approves, both simulators receive audio packets. Hang-up revokes both approvals and closes the room. The footer shows room and microphone counts measured by LiveKit during the recording.

https://github.com/user-attachments/assets/e4cc67f3-bf54-4c50-a8ac-9db5cdbedbc2

[Download the 32-second MP4](docs/demo/securecom-v0.2.mp4) · [View screenshot](docs/demo/securecom-v0.2.png)

## How it works

```mermaid
flowchart TD
    John["John signs his challenge"] --> API["Node.js verifies each approval"]
    Mark["Mark signs his challenge"] --> API
    API --> Gate{"Both ML-DSA-65 proofs valid?"}
    Gate -->|No| Locked["Room stays locked"]
    Gate -->|Yes| Tokens["Issue microphone-only room tokens"]
    Tokens --> Audio["John and Mark join LiveKit audio"]
```

1. John and Mark enroll with separate one-time codes. Each app sends its ML-DSA-65 public key and its P-256 ECDSA public key when available. The private keys stay on the device.
2. Either participant starts the call. When each taps **Approve**, the backend issues a separate random challenge tied to that participant and call. Each challenge expires 60 seconds after the backend issues it.
3. The backend verifies the signatures against each participant’s enrolled keys and consumes the challenge on submission. The first verified ML-DSA-65 approval starts a separate 60-second window for the other participant, who must meet both deadlines. If the approval window expires, start a new call and approve again on both devices. Each screen shows both participants’ required and optional verification results.
4. The clients join LiveKit with room-scoped tokens and publish their microphones. Tapping **Hang Up** saves the local stop request and prevents rejoining that call, even if the server cannot confirm the request. When the backend ends the call, it revokes both approvals and blocks further room tokens. Both screens show **Call approvals revoked** and **Room access · Locked**.

Approving a call in this app session allows audio to start when both approvals are verified. If you quit and reopen SecureCom, existing approvals remain visible. Tap **Join Audio** to return to that call. Until then, SecureCom does not request a room token or start the microphone. Ordinary reconnects during the same session retain your choice.

All windows share one call session. SecureCom pauses approval polling while inactive and refreshes when you return. A system permission prompt can interrupt the app without ending the call. After Face ID, SecureCom checks that the call is still active before signing. Moving the app to the background cancels an unfinished approval before submission and clears a pending microphone join. Already submitted requests can still complete on the server. An established call keeps its audio session if iOS permits, and a confirmed remote end stops it. Local hang-up and cleanup continue independently of the screen.

**Stopping microphone…** remains visible while local audio shuts down. SecureCom checks the LiveKit audio engine and local publication before reporting the microphone off. If that check fails, **Retry microphone stop** repeats local cleanup. A new audio session waits for cleanup. Confirm the physical microphone indicator separately on a device.

When the approval service is unavailable, SecureCom marks previous results as out of date and retries automatically. Before the first successful check, call status is unknown. You can still end a call during an outage. Revoking approval blocks new room credentials immediately. If the media service has not confirmed room closure, SecureCom reports that separately.

**Live** means the local microphone is published and incoming packets have advanced on the current peer track within four seconds. A quiet or stalled stream can show a waiting state without ending the call. The app cannot confirm what the other person hears.

## Security design

| Area | Implementation |
| --- | --- |
| Call approval | ML-DSA-65 is required. P-256 ECDSA with SHA-256 is checked separately when available. Each signature binds the same approval policy, participant, call, expiration, and random challenge. [Server verification](Backend/server.mjs) |
| Device keys | Simulator uses software keys stored in Keychain. The physical-device implementation uses Face ID to authorize Secure Enclave signing. [Device identity](SecureCom/DeviceIdentity.swift) |
| Hashing | The backend state stores SHA-256 hashes of unused setup codes and enrollment session tokens. A separate private file retains the original setup codes. Debug Trace displays the first eight bytes of the raw ML-DSA-65 public key’s SHA-256 hash. |
| Room access | The backend issues a 60-second LiveKit JWT authenticated with HMAC-SHA-256 (`HS256`). It permits joining the specified room and publishing microphone audio. [Token grants](Backend/media.mjs) |
| Transport | The simulator approval API and LiveKit signaling use loopback HTTP and WebSocket. WebRTC uses DTLS-SRTP for media transport between each client and LiveKit. [WebRTC security architecture](https://www.rfc-editor.org/rfc/rfc8827.html) |

The backend trusts the pairing established by a one-time setup code. This demo verifies control of an enrolled signing key. LiveKit is a trusted media server in this version.

If secure storage is unavailable, unlock the device and return to SecureCom or tap **Retry**. Setup stays hidden while the app cannot verify the installation. A lost registration response can be retried with the original setup code, installation key and session. If the saved binding is damaged, the installation identifier is missing, or a biometric change invalidated the required key, preserve the existing records and ask the test operator to restore the original test environment or provision a fresh disposable enrollment. The app does not reset keys automatically.

- **Why I use both signatures.** I made ML-DSA-65 mandatory to test post-quantum call approval. I kept P-256 ECDSA as an optional check so I could compare results and verification times. NIST’s transition guidance and the November 30 to December 2, 2026 research discussion informed that choice. [NIST guidance](https://csrc.nist.gov/pubs/ir/8547/final) · [November 30 assessment](https://cirg.org/statements/1/) · [December 2 statement](https://www.anthropic.com/news/joint-statement-post-quantum-cryptography)

## Run locally

Use a Mac with Xcode 27.2, two iPhone simulators running iOS 27.0 or later, Node.js 24.6 or later, and the `livekit-server` executable on your path. Install the server with `brew install livekit` on a fresh Mac. Check `node --version` in the Terminal tab you use to start the backend.

Start both services from the repository root in a dedicated Terminal tab. Leave that tab open during the call.

```sh
npm --prefix Backend ci
npm --prefix Backend start
```

1. Open `SecureCom.xcodeproj` in Xcode. Run the **SecureCom** Debug scheme on the first iPhone simulator. Open **Xcode → Open Developer Tool → Device Hub**, then open a second window using **File → New Window** in Device Hub. Select the second simulator in that window.
2. Install and launch SecureCom on the second simulator. If Xcode asks to replace the first instance, cancel and use the steps below. Keep both SecureCom windows open.
3. Register John on one simulator and Mark on the other. Leave the approval server at `http://127.0.0.1:8787` and enter the corresponding code from `Backend/private/approval-v2/setup-codes.json`. The service creates this file on first start. Redemption prevents fresh enrollment with the same code. The original file remains on disk. Installations enrolled under v0.1 need to register once using these new codes. The earlier enrollment files are kept separately.
4. Start a call, approve on both simulators, and allow microphone access. **Recent Activity** on each screen shows signing, verification, and audio events. Open **Full Trace** for more detail and use **Clear Trace** to reset that simulator’s trace between runs.

For manual testing, open **SecureCom** on each Home Screen. If you see **SecureComSmokeTests-Runner**, Xcode installed a helper for the [automated smoke test](#two-simulator-smoke-test). Start that test from Terminal.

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

Hang Up immediately blocks new room tokens at the approval service. The backend waits up to 1.5 seconds for cleanup before returning an ended call with pending status. Both clients keep checking for the result. A failed participant removal can remain pending even after room deletion succeeds.

The phone profile attempts both participant removals and asks the provider to revoke prior tokens. It still requests room deletion if a removal fails. A provider response of `not_found` records an absent participant or room. Absence alone does not prove that a token was invalidated. Verify the deployment’s [token revocation behavior](https://docs.livekit.io/frontends/reference/tokens-grants/) before relying on the phone profile. The local simulator service deletes the room with automatic room creation disabled.

Failed cleanup retries stay attached to the original call. The delay starts at one second and doubles up to 30 seconds. The launcher reports outcomes by a process-local sequence number, with counts and retry timing. It omits room names, participant identifiers, credentials and provider error details.

On SIGINT or SIGTERM the launcher stops new requests and allows up to 12 seconds for cleanup, including earlier calls. An incomplete shutdown reports the pending count and exits with a failure status. A crash or forced exit loses in-memory retries. Check the provider for remaining rooms and participants after an interrupted shutdown.

## Verification

```sh
npm --prefix Backend test
npm --prefix Backend run demo:status
```

The HTTP integration tests cover enrollment, signature verification, replay, challenge and approval expiry, microphone-only token claims, hang-up, and retrying room cleanup after a new call starts. Run the status command in a second Terminal tab with the local services running. It reports LiveKit’s room, participant, and active microphone track counts. During a call, the incoming counters on the two Debug screens report received WebRTC packets.

Run the Swift call lifecycle tests on one booted simulator. Get its ID from `xcrun simctl list devices booted`.

```sh
JOHN_SIMULATOR_ID='john-simulator-id'
xcodebuild -project SecureCom.xcodeproj -scheme SecureCom -destination "id=$JOHN_SIMULATOR_ID" \
  -parallel-testing-enabled NO -only-testing:SecureComTests test
```

### Provisioning and diagnostic data

The test operator controls `approval-v2/setup-codes.json` under `Backend/private/` for simulators and `Backend/private/phones/` for phones. The service writes this file with owner-only permissions. Keep it out of source control, logs and screenshots. Share each code only with its intended tester. Keep the file private until both enrollments and any registration retries are confirmed, then retire it under the test environment’s retention policy. Enrollment replaces that user’s code hash with the public keys and session hash in `state.json`. Preserve that state for existing installations.

**Recent Activity** shows milestones for the current call. A retry clears earlier audio milestones and revocation clears the previous call steps. **Full Trace** keeps the newest 40 events in memory across calls. **Clear Trace** clears both lists and leaves the installation fingerprint intact. These controls are available only in Debug builds. The trace excludes credentials, setup codes, private keys, signature contents and raw service errors. Treat the fingerprint as a linkable identifier when sharing test evidence.

| Debug measurement | Interval or unit |
|---|---|
| Face ID wait | Device authentication request through completion, including the user’s response. |
| Key construction + sign | Each algorithm’s key construction from previously read data and signing attempt, including DER output for ECDSA. Keychain reads and the separate Face ID prompt are outside the interval. |
| Decode + verify | Backend Base64 signature decoding, canonical encoding check and verification attempt. Public key construction is outside the interval. |
| Approval attempt | From requesting the challenge through completion or failure of the approval attempt, including waits for authentication, foreground checks and network requests. |
| HTTP round trip | Elapsed request time through receipt of the response. Byte counts cover JSON bodies including Base64. Headers and TLS framing are excluded. Signature sizes are measured before Base64 encoding. |
| Audio startup | From checking microphone permission to the first observed incoming packets, including permission wait and sampling delay. |

Use the verification result to distinguish successful and failed attempts. Compare like operations on the same hardware and build. These are elapsed times and include scheduling delays.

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

## Roadmap

- Add end-to-end media encryption and define how participants establish and verify their media keys.
- Explore approval policies for calls with more than two participants.
