# From enrollment to hangup

> This page describes the v0.4 audio lifecycle. The [v0.5 development app](approval-service.md) verifies peer acceptance and keeps audio off. See [the current simulator procedure](simulator-setup.md#make-a-call).

[SecureCom](../README.md) · [Simulator setup](simulator-setup.md) · [Verification](testing.md)

## Call decisions

1. **Enroll once.** Each installation sends its setup code, ML-DSA-65 public key and, when available, P-256 public key to the backend. Private keys stay on the device. Before sending the request the app saves a pending session bound to the installation, participant and approval origin. [Phone provisioning and recovery](diagnostics-hardware.md#provision-the-phone-build-and-mac) use a dedicated deployment. Once enrolled, you can choose **Allow Microphone Access** before a call. This asks for permission without starting audio. You can also wait until your first approved call.
2. **Approve the call.** Either participant can start the call. Tapping **Approve** requests a single-use challenge tied to the participant and call. On a physical iPhone, each new approval requires Face ID, even if the phone is already unlocked. The app checks the exact v2 message, algorithm declaration, current call and participant, challenge ID, expiration and nonce format before prompting. It repeats those checks after the existing foreground state refresh, immediately before signing the original bytes. The phone allows five seconds of clock difference for the maximum lifetime and rejects expired challenges. The simulator skips Face ID.
3. **Meet both deadlines.** Each challenge expires 60 seconds after issue. The first verified ML-DSA-65 approval starts a separate 60-second window for the other participant, whose approval must arrive before both deadlines. After the first approval, both Release builds count down the remaining time reported by the server. The countdown is an estimate. The server enforces both deadlines. If the window expires, start a new call. Both screens show the required ML-DSA-65 result and the optional P-256 ECDSA result. ECDSA alone can never unlock the room.
4. **Join audio.** Approving in this session lets audio start when both approvals pass. If you quit and reopen the app during an approved call, tap **Join Audio** to return. Until then the app requests no room token and leaves the microphone off. **End Call** on the rejoin screen ends the call for both people. Before starting presence or handing the token to LiveKit, the app checks the returned media origin. An ordinary reconnect in the same session retains your choice.
5. **End the call.** Either participant can end it. **Hang Up** saves the local stop request and starts microphone shutdown even during an outage. The device will not rejoin that call after relaunch. Once the backend processes the end request, it revokes both approvals, blocks new tokens and starts [media cleanup](#media-cleanup).

### Reading the call screen

**Live** requires a published local microphone and recent packet progress on the same incoming microphone stream. The first count establishes a baseline. The app allows four seconds for initial progress, then requests a microphone pause after two seconds without fresh progress. A reported peer departure or lost peer connection can pause it sooner. A quiet or stalled stream can show a waiting state while the microphone is still on.

If you see **Waiting for John** or **Waiting for Mark** with the mic off, the mic can restart automatically when the other phone’s audio returns. On recovery it checks for two new advances on the same stream and rechecks call access in the foreground before resuming. If you reopen the app while access is still valid, choose **Join Audio**. Packet counts cannot confirm what the other person hears.

**Mic on · Confirming recovery** means the microphone is on but the two phones have yet to confirm recovery together. The returning phone rechecks access before publishing. Each phone checks in as soon as its audio is monitored again. Both must confirm the current recovery with the backend before **Live** can appear. Both apps and the approval server must support the v0.4 audio protocol. Update all three together. Enrollment stays the same.

### Audio authorization during interruptions

When both required approvals pass, the backend gives each phone a 35-second window. Only an authenticated check-in for that phone’s current audio session and recovery can renew its window. The app includes this check-in in ordinary state requests while the microphone is published and monitored in the foreground. A status read alone, presence notifications, incoming packets, reopening the app and requesting a room token cannot renew audio.

The server reports how much time remains until the earlier deadline. Each phone counts from the start of its request using a continuous clock, so network delays consume part of that time. Brief approval-service interruptions can leave established audio running within the remaining window. At local expiry the app starts microphone shutdown independently of polling and media activity. It also rechecks the deadline on return from suspension. **Stopping microphone…** and **Retry microphone stop** still take precedence while shutdown is unconfirmed.

If a fresh check confirms the same call is still authorized, tap **Join Audio** to resume. The mic cannot restart automatically after local expiry. If either phone’s deadline expires on the backend, the call ends. Start a new call and approve again.

**Stopping microphone…** means local shutdown is in progress. SecureCom checks the LiveKit audio engine and local publication before reporting the microphone off. If that check fails, **Retry microphone stop** repeats local cleanup. A new audio session waits for cleanup.

The iPhone app stays in portrait. In the Release call screen, **Hang Up** normally stays visible while you scroll through verification details. At accessibility text sizes or in a short window, scroll to reach the action buttons. If you denied microphone access, choose **Open Settings** and turn on **Apps → SecureCom → Microphone**. Return to the call and choose **Join Audio** or **Retry Audio** when offered.

If the approval service becomes unreachable, the app marks previous results as out of date and checks status automatically. Before the first successful check, call status is unknown. If the server has yet to confirm a hang-up, tap **Retry Ending Call** to send another end request. When the service confirms the end, the screen shows the room as locked and identifies any approvals that were revoked. A call declined before either participant approved has no approvals to revoke.

All windows share one call session. While active, the app waits for an authenticated change notification and fetches fresh state on a change or after seven seconds. The app requires room access, both verified ML-DSA-65 approvals and an unexpired audio window before joining. Failed waits use a one-second polling fallback. The app pauses these checks while inactive and refreshes on return. A system permission prompt can interrupt the app without ending the call. Backgrounding cancels an unfinished approval before submission and clears a pending microphone join. Submitted requests can still complete on the server. Established audio can continue within the last confirmed window if iOS permits. A confirmed remote end stops it.

## Security design

| Area | Implementation |
| --- | --- |
| Call approval | ML-DSA-65 is required. P-256 ECDSA with SHA-256 is checked separately when available. Each signature binds the same approval policy, participant, call, expiration, and random challenge. [Server verification](../Backend/server.mjs) |
| Device keys | Simulator uses software keys stored in Keychain. The physical-device implementation uses Face ID to authorize Secure Enclave signing. [Device identity](../SecureCom/DeviceIdentity.swift) |
| Hashing | The backend state stores SHA-256 hashes of unused setup codes and enrollment session tokens. A separate private file retains the original setup codes. Debug Trace displays the first eight bytes of the raw ML-DSA-65 public key’s SHA-256 hash. |
| Room access | The backend issues a 60-second LiveKit JWT authenticated with HMAC-SHA-256 (`HS256`). It permits joining the specified room, subscribing to tracks and publishing microphone audio only. Data publishing is disabled. [Token grants](../Backend/media.mjs) |
| Transport | The simulator approval API and LiveKit signaling use loopback HTTP and WebSocket. WebRTC uses DTLS-SRTP for media transport between each client and LiveKit. [WebRTC security architecture](https://www.rfc-editor.org/rfc/rfc8827.html) |

WebRTC encrypts each device’s connection to LiveKit. The server can access the audio, so calls are not end-to-end encrypted.

**Why I use both signatures.** I made ML-DSA-65 mandatory to test post-quantum call approval. I kept P-256 ECDSA as an optional check so I could compare results and verification times. NIST’s transition guidance and the November 30 to December 2, 2026 research discussion informed that choice. [NIST guidance](https://csrc.nist.gov/pubs/ir/8547/final) · [November 30 assessment](https://cirg.org/statements/1/) · [December 2 statement](https://www.anthropic.com/news/joint-statement-post-quantum-cryptography)

## Media cleanup

The backend ends the call before waiting for LiveKit. If audio access was requested, it waits up to 1.5 seconds for cleanup. A slow response leaves cleanup pending. If LiveKit fails to confirm deletion, the server can return HTTP 502 even though the call has ended. The apps refresh call state and report unconfirmed room closure and participant removal separately. A participant removal can remain pending after room deletion succeeds.

The separate phone profile uses HTTPS on port 8788 and an external LiveKit service over WSS. It attempts both participant removals and asks the provider to revoke prior tokens. It still requests room deletion if a removal fails. A provider response of `not_found` records an absent participant or room. Absence alone does not prove that a token was invalidated. Verify the deployment’s [token revocation behavior](https://docs.livekit.io/frontends/reference/tokens-grants/) before relying on the phone profile. The local simulator service deletes the room with automatic room creation disabled.

Failed cleanup retries stay attached to the original call. The delay starts at one second and doubles up to 30 seconds. The launcher reports outcomes by a process-local sequence number, with counts and retry timing. It omits room names, participant identifiers, credentials and provider error details.

On SIGINT or SIGTERM the launcher stops new requests and allows up to 12 seconds for cleanup, including earlier calls. An incomplete shutdown reports the pending count and exits with a failure status. A crash or forced exit loses in-memory retries. Check the provider for remaining rooms and participants after an interrupted shutdown.

## Reading the Debug trace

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

The Mac [Diagnostics report](diagnostics.md#reading-a-saved-test) has its own event log. Clearing the on-screen trace leaves saved reports intact.
