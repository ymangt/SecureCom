# From enrollment to hangup

[SecureCom](../README.md) · [Simulator setup](simulator-setup.md) · [Verification](testing.md)

## Call decisions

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
| Call approval | ML-DSA-65 is required. P-256 ECDSA with SHA-256 is checked separately when available. Each signature binds the same approval policy, participant, call, expiration, and random challenge. [Server verification](../Backend/server.mjs) |
| Device keys | Simulator uses software keys stored in Keychain. The physical-device implementation uses Face ID to authorize Secure Enclave signing. [Device identity](../SecureCom/DeviceIdentity.swift) |
| Hashing | The backend state stores SHA-256 hashes of unused setup codes and enrollment session tokens. A separate private file retains the original setup codes. Debug Trace displays the first eight bytes of the raw ML-DSA-65 public key’s SHA-256 hash. |
| Room access | The backend issues a 60-second LiveKit JWT authenticated with HMAC-SHA-256 (`HS256`). It permits joining the specified room, subscribing to tracks and publishing microphone audio only. Data publishing is disabled. [Token grants](../Backend/media.mjs) |
| Transport | The simulator approval API and LiveKit signaling use loopback HTTP and WebSocket. WebRTC uses DTLS-SRTP for media transport between each client and LiveKit. [WebRTC security architecture](https://www.rfc-editor.org/rfc/rfc8827.html) |

LiveKit is a trusted media server. WebRTC encrypts each device’s connection to LiveKit. End-to-end media encryption between participants remains on the [roadmap](../README.md#roadmap).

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
