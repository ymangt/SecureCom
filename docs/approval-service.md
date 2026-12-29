# Approval service on the v0.5 branch

**The user controls still end at peer acceptance.** All three iOS variants use the [same call model](../SecureCom/CallModel.swift), the public SecureMedia package and the [service](../Backend/server.mjs) with `sc3`, suite `0002`. **Both approved** means that the service accepted two signatures. **Peer acceptance verified** means the local phone has also checked the peer’s ACCEPT. Verify this on both phones for the same call. No room, microphone or speaker starts from that screen.

The [attempt driver](../SecureCom/CallAttemptDriver.swift) keeps one owner from approval through shutdown. A lost approval reply triggers a lookup of that exact signed submission. The driver never signs or posts it again. Local End revokes immediately, even during an approval prompt or relay wait. **Retry Call Shutdown** retries local cleanup. **Retry Ending Call** asks the service to finish the original call. A relaunched app can reconcile a pending End. It cannot recover the previous call’s keys or start audio.

An incompatible service blocks calling and shows “Calls unavailable. Update both apps and the approval server.” Keep existing keys and enrollments. Upgrade the whole set together. The [standalone SDK consumer](../ProtectedMediaHarness/ApprovalConsumer.swift) remains available for independent checks.

## Identity and addresses

Start both simulators from the same selected profile. The [Terminal and Diagnostics launchers](simulator-setup.md#pick-the-enrollment-profile) use the same project store for a normal simulator profile. Run one pair at a time.

| Selection | Approval and relay | LiveKit | Enrollment |
| --- | --- | --- | --- |
| `default` | `http://127.0.0.1:8787` | `ws://127.0.0.1:7880` | `Backend/private/approval-v2` |
| `iphone17` | Same | Same | `Backend/private/profiles/iphone17/approval-v2` |
| Disposable app test | `http://127.0.0.1:18787` | `ws://127.0.0.1:17880` | Temporary private store |
| Phone configuration | Exact provisioned HTTPS origin and port | Exact WSS origin | Separate private phone store |

The store name refers to the enrollment format. Keep it unchanged. Only the simulator accepts `localhost` as an alias for `127.0.0.1`. Both addresses are frozen locally. The directory must agree with them. A matching directory cannot replace [device comparison](pairing.md).

## Service contract

Use POST, UTF-8 JSON, an Authorization bearer header and no redirects. The [request validator](../Backend/approval-v3.mjs) accepts a closed set of fields. Versioned JSON carries `protocol` and `suite` on requests and replies, including idle state. Bind each call-specific read or mutation to the exact `callID`. Both sides cap encoded messages at 16,384 bytes. Reject duplicate decoded field names, unexpected compression and noncanonical numbers or binary encodings. The service sets `Cache-Control: no-store`.

| Operation | Result |
| --- | --- |
| `/register` | Retain the existing one-time setup and exact retry. One signing key or bearer cannot represent both slots. |
| `/directory` | Return only the expected origins, slot numbers and public keys. A single entry means the peer has yet to enroll. |
| `/call`, `/state` | Create or read the active descriptor, initiator, two participant identities and accepted slots. A change cursor is a wake-up hint. |
| `/challenge`, `/approve` | Bind the signed bytes to the selected pair, call, slot, origins and one-call public key. Reissuing replaces the pending challenge. Consume a matching submission once before verification. Require ML-DSA-65. P-256 is an optional comparison. |
| `/approvalRecord` | Return one immutable accepted record. The first can be checked before the other person approves. Neither a record nor a grant proves that a peer completed TLS. |
| `/relayPush`, `/relayPull` | Forward opaque chunks only while both approvals and leases remain valid. The service never terminates the peer TLS connection. |
| `/token` | Reserve a unique request ID per call and serialize issuance per slot. Recheck after opening the room and issuing the credential. The client must end an attempt after an ambiguous response. Only an explicit Join can request a token in the app. The current UI offers no Join. |
| `/changes`, `/presence` | Bodyless waits. Neither renews authority. Renewal through `/state` requires the current session, both active presence requests, nobody missing, a matching call and the current recovery ID when present. |
| `/hangup` | Authenticated End for the exact call remains available to older installations. Revoke access, retire waits and clear relay queues synchronously before provider cleanup. A provider error leaves termination in force. |

An unanswered invitation expires 120 seconds after call creation. Without a first approval the service ends the call with `invitationExpired`, wakes waiting clients and frees the slot even if nobody polls. Asking for another challenge cannot extend the invitation. Start a fresh call after expiry.

Each signing challenge lasts 60 seconds. The first accepted signature replaces the invitation deadline with a separate 60-second window for the second approval. The service checks the challenge and the applicable call deadline before and after verification. Equality is late. The second acceptance starts two 35-second leases. Either expiry closes the call. Room tokens are valid for 60 seconds, identify one participant and one two-person room, and permit microphone publication and subscription with data publication disabled. Issuance does not extend either lease.

### Interrupted relay reads

Each [relay direction](../Backend/call-relay.mjs) holds up to eight unacknowledged chunks of at most 8,192 bytes. Only the last identical push is retryable. A pull repeats the next chunk until acknowledged and can wait up to six seconds when empty. Relay traffic has its own per-slot quota and Swift connection pool.

After a lost connection, the original reader may still be waiting. A second authenticated pull for the same live call, participant and `after` position gets HTTP 409 with `Retry-After: 1` and a closed JSON response containing `protocol`, `suite`, `callID`, `after` and `code` set to `RELAY_PULL_PENDING`. The service sends a fixed `Content-Length`. A missing or mismatched length or a chunked conflict response makes the conflict terminal. The first reader keeps its original deadline. The retry cannot displace it, advance the cursor or renew a lease.

The [client](../SecureCom/OrderedRelay.swift) checks the exact response and waits at least a second plus jitter. It schedules at most six such retries per read and stops starting retries eight seconds after the first pending response or at the earlier lease deadline. Ordinary connection failures and eligible 429 or 503 replies share a separate four-retry limit. Neither budget resets the other. All other 409 responses remain terminal for that exchange. End and expiry take precedence over a waiting retry.

## Initial audio authorization

The [hosted checks](testing.md#initial-protected-audio) can continue past acceptance in Phase 3.2. An explicit local Join with microphone permission requests a single token for the verified participant, room and expected media origin. The two phones hold their own authenticated presence requests. Issuing a token alone cannot establish presence.

A session-scoped `/state` read for an approved active call returns `audioSessionCurrent`, `audioLeaseRenewed` and `audioPresenceReady`. Readiness requires the requesting session to be current and both requests to be held for this call, with nobody missing. It is false during a lost socket’s grace period. The second listener wakes the existing change waiters. Ordinary reads omit these fields. Update both clients and the service together. The app rejects a missing or contradictory field.

The [driver](../SecureCom/CallAttemptDriver.swift) obtains a new scoped decision before setup, activation and microphone release. No setup step renews a lease or retries a token. A premature presence completion during setup stops the attempt.

### Established audio

The media server may issue [provider refresh notifications](protected-audio.md#provider-refresh-during-a-call) during setup and at five-minute intervals. A matching update leaves the original room and audio deadline in place. A changed grant, malformed update or attempted room move ends the attempt. Only the approval service can authorize a lease extension, subject to fresh media proof at each endpoint.

An established call monitors local sends and authenticated progress on the same incoming stream. The service normally completes each held presence request after 24 seconds. Only a monitored call may open another wait on the same session. Both listeners must be present again for a scoped read to confirm readiness. The token alone and the grace period after a socket closes confer no renewal rights.

The [scheduler](../SecureCom/AudioMonitoring.swift) normally checks in every ten seconds, sooner near the earlier expiry. It takes the remaining time from the start of the request. A read may shorten that deadline. Extending it requires an explicit, current renewal response and fresh progress confirmed by the protected actor before the old limit. The service cannot inspect the local media proof. Each phone checks its own proof independently.

Lost responses, temporary connection errors and HTTP 429, 500, 502, 503 and 504 make service status stale. The app suppresses Live eligibility, keeps checking audio and retains the original expiry. It respects canonical `Retry-After` seconds and bounds retries. A successful socket open or general poll cannot restore status. A fresh session read must confirm both listeners, followed by new media progress before another renewal. Denial, invalid authority, a missing participant, session replacement, permission loss and expiry stop the call. No automatic rejoin or replacement token is available through the app.

## Prepare the app

Use the archive from the [reproducible SDK build](protected-audio.md#reproduce-a-candidate) that matches [the archive pin](../Vendor/ProtectedApp/archive.sha256). The archive, extracted distribution and test credentials stay out of Git. From the repository root, set `archive` to the file’s actual path.

```bash
/usr/bin/python3 -B scripts/protected-app.py prepare "$archive"
/usr/bin/python3 -B scripts/protected-app.py check
```

The [installer](../scripts/protected-app.py) checks the archive hash and full distribution before publishing the local package. On subsequent runs it rechecks the installed files. A missing or changed distribution blocks the build. For an intentional SDK update, verify and move the previous private distribution aside first. The app links SecureMedia and embeds its two companion frameworks. The [separate SDK build host](../Vendor/ProtectedSDK/ProtectedSDK.xcodeproj) still owns Swift package resolution.

## Reproduce the checks

Run from the repository root with the [pinned prerequisites](simulator-setup.md#prerequisites). The first command includes the backend checks, schema tests and Mac inventory mutations. The second runs the complete collector group with a local LiveKit executable.

```bash
bash scripts/test-fast.sh
SC_BACKEND_TEST=1 SECURECOM_LIVEKIT_BIN="$PWD/Backend/private/bin/livekit-server" \
  bash scripts/node.sh --test DiagnosticsCollector/test.mjs DiagnosticsCollector/runtime.test.mjs
```

For the real bundle check, leave ports 8787, 7880 and 7882 available. This creates a separate signed staging directory. The test copies it again, checks every required resource, and points the copy at a temporary checkout. It starts each profile from Terminal and the packaged controller in turn.

```bash
set -o pipefail
staged_app=$(bash scripts/build-diagnostics-mac.sh --stage-only | tail -n 1)
test -d "$staged_app/Contents/Resources" &&
  SC_STAGED_DIAGNOSTICS="$staged_app" bash scripts/node.sh --test DiagnosticsCollector/staged.test.mjs
```

Use the [protected build instructions](protected-audio.md) for the private build root and the matching archive. The public consumer requires an isolated, booted simulator. It uses generated credentials in memory and never takes a real setup code on the command line.

```bash
bash scripts/test-protected-consent.sh "$w" "$FIXTURE_SIMULATOR_ID" "$archive"
```

The consumer compares the exact signed bytes with an independent encoder, runs both initiators and approval orders through HTTP with recording off and on, and checks reply framing and concurrent control requests. The [reader guide](reviewer.md) explains the v2 events. Keep setup, directory lookups, credentials, signatures, relay contents and raw call identifiers out of recordings. A synthetic media qualification and a simulator build cannot establish live speech or physical device behavior.
