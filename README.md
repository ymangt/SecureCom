# SecureCom

SecureCom is a SwiftUI prototype for two-party call approval. Each participant signs a short-lived challenge with an enrolled ML-DSA-65 key. The backend verifies both participants’ ML-DSA-65 signatures before granting audio room access. Both screens also show the result of the optional P-256 ECDSA check for each participant.

## Motivation

SecureCom starts with **authentication before room access**. Voice cloning can make an impersonator sound familiar, and a SIM swap can transfer control of a phone number. SecureCom requires proof that both enrolled installations approved this specific call. A convincing voice or control of a phone number cannot provide that proof on its own.

The physical-iPhone implementation asks for Face ID for each new approval, even if the phone is already unlocked. The proof establishes which enrolled key approved the call at that moment. The backend relies on the one-time setup code to associate that key with a person.

**Test status.** Verified in Simulator. Face ID approval and two-way audio on physical iPhones are pending verification.

This version supports two test identities, John and Mark. WebRTC protects audio in transit between each device and LiveKit. Larger groups and end-to-end media encryption are future milestones.

## How it works

```mermaid
flowchart LR
    John["John’s SwiftUI app"]
    Mark["Mark’s SwiftUI app"]
    API["Node.js approval service"]
    LK["LiveKit audio room"]

    John -->|"Signed challenge"| API
    Mark -->|"Signed challenge"| API
    API -->|"Token after both approvals"| John
    API -->|"Token after both approvals"| Mark
    John <-->|"WebRTC audio"| LK
    Mark <-->|"WebRTC audio"| LK
```

1. John and Mark enroll with separate one-time codes. Each app sends its ML-DSA-65 public key and its P-256 ECDSA public key when available. The private keys stay on the device.
2. Either participant starts the call. When each taps **Approve**, the backend issues a separate random challenge tied to that participant and call. Each challenge expires after 60 seconds.
3. The backend verifies the signatures against each participant’s enrolled keys and consumes the challenge on submission. Both participants must pass ML-DSA-65. Each screen shows the backend’s required and optional verification results for both participants.
4. The clients join LiveKit with room-scoped tokens and publish their microphones. Ending the call revokes its approvals and blocks further room-token requests. Both screens show **Call approvals revoked** and **Room access · Locked**. Full Trace retains the earlier signature results for debugging.

## Security design

| Area | Implementation |
| --- | --- |
| Call approval | ML-DSA-65 is required. P-256 ECDSA with SHA-256 is checked separately when available. Each signature binds the same approval policy, participant, call, expiration, and random challenge. [Server verification](Backend/server.mjs) |
| Device keys | Simulator uses software keys stored in Keychain. The physical-device implementation uses Face ID to authorize Secure Enclave signing. [Device identity](SecureCom/DeviceIdentity.swift) |
| Hashing | The backend persists SHA-256 hashes of one-time setup codes and enrollment session tokens. Debug Trace displays the first eight bytes of the raw ML-DSA-65 public key’s SHA-256 hash. |
| Room access | The backend issues a 60-second LiveKit JWT authenticated with HMAC-SHA-256 (`HS256`). It permits joining the specified room and publishing microphone audio. [Token grants](Backend/media.mjs) |
| Transport | The simulator approval API and LiveKit signaling use loopback HTTP and WebSocket. WebRTC uses DTLS-SRTP for media transport between each client and LiveKit. [WebRTC security architecture](https://www.rfc-editor.org/rfc/rfc8827.html) |

The backend trusts the pairing established by a one-time setup code. This demo verifies control of an enrolled signing key. LiveKit is a trusted media server in this version.

- **Why both signatures.** NIST’s October 27, 2026 transition guidance and the November 30 to December 2 research and migration updates informed the move to required ML-DSA-65. The independent review found that Anthropic’s theoretical result falls far short of breaking the standardized parameters. SecureCom reports optional ECDSA for comparison during the transition. Only ML-DSA-65 can satisfy the signature requirement. [NIST guidance](https://csrc.nist.gov/pubs/ir/8547/final) · [November 30 assessment](https://cirg.org/statements/1/) · [December 2 statement](https://www.anthropic.com/news/joint-statement-post-quantum-cryptography)

## Run locally

Use a Mac with Xcode 27.2, two iPhone simulators running iOS 26 or later, Node.js 24.6 or later, and the `livekit-server` executable on your path. Install the server with `brew install livekit` on a fresh Mac. Check `node --version` in the Terminal tab you use to start the backend.

Start both services from the repository root in a dedicated Terminal tab. Leave that tab open during the call.

```sh
npm --prefix Backend ci
npm --prefix Backend start
```

1. Open `SecureCom.xcodeproj` in Xcode. Run the **SecureCom** Debug scheme on the first iPhone simulator. Open **Xcode → Open Developer Tool → Device Hub**, then open a second window using **File → New Window** in Device Hub. Select the second simulator in that window.
2. Install and launch SecureCom on the second simulator. If Xcode asks to replace the first instance, cancel and use the steps below. Keep both SecureCom windows open.
3. Register John on one simulator and Mark on the other. Leave the approval server at `http://127.0.0.1:8787` and enter the corresponding code from `Backend/private/approval-v2/setup-codes.json`. The service generates this private file on first start and consumes each code on enrollment. Installations enrolled under v0.1 need to register once using these new codes. The earlier enrollment files are kept separately.
4. Start a call, approve on both simulators, and allow microphone access. **Recent Activity** on each screen shows signing, verification, and audio events. Open **Full Trace** for more detail and use **Clear Trace** to reset that simulator’s trace between runs.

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

## Verification

```sh
npm --prefix Backend test
npm --prefix Backend run demo:status
```

The HTTP integration tests cover token rejection before both required signatures pass, missing and invalid ML-DSA-65 signatures, acceptance with missing or invalid optional ECDSA, expiry, replay, microphone-only token claims, and hang-up. Run the status command in a second Terminal tab with the local services running. It reports LiveKit’s room, participant, and active microphone track counts. During a call, the incoming counters on the two Debug screens report received WebRTC packets.

**Full Trace** in Debug records Face ID wait on hardware, elapsed signing calls, backend verification, approval HTTP body sizes and round trips, and audio startup to the first observed incoming packets. Signature sizes are raw bytes. HTTP body sizes include JSON and Base64 and exclude headers and TLS framing. Signing times are measured by the app and include key access. The trace records counts and timings and excludes signature bytes, private keys, setup codes, and tokens.

The v0.1 demo was verified on two iPhone simulators. Two signed approvals unlock the room, both simulators receive audio packets, and hang-up closes the room.

<details>
<summary>Earlier demo · v0.1</summary>

This 23-second simulator recording shows the earlier ECDSA-only approval flow, with no soundtrack.

https://github.com/user-attachments/assets/2e6a5a5c-c0a2-4afa-919b-6852eff0ebd3

[Download the MP4](docs/demo/securecom-v0.1.mp4)

![John and Mark in two iPhone simulators with both approvals verified, microphone audio live, and incoming packet counts on both screens.](docs/demo/securecom-v0.1.png)

</details>

## Roadmap

- Add end-to-end media encryption and define how participants establish and verify their media keys.
- Explore approval policies for calls with more than two participants.
