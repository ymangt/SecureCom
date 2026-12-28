# Approval service on the v0.5 branch

**Calls stay off in the installed app during Phase 2.2.** The [service](../Backend/server.mjs) speaks `sc3` with suite `0002`. The stock app still uses the earlier call flow. A version mismatch shows “Audio unavailable. Update both apps and the approval server.” Preserve the installation, its setup state and its keys. Re-enrollment cannot solve a version mismatch.

The [public package consumer](../ProtectedMediaHarness/ApprovalConsumer.swift) can already run a call through the real service to bilateral ACCEPT with microphone and playback closed. Phase 2.3 will connect the shared call model to that path. A service grant alone is insufficient to start audio.

## Identity and addresses

Start both simulators from the same selected profile. The [Terminal and Diagnostics launchers](simulator-setup.md#pick-the-enrollment-profile) use the same project store for a normal simulator profile. Run one pair at a time.

| Selection | Approval and relay | LiveKit | Enrollment |
| --- | --- | --- | --- |
| `default` | `http://127.0.0.1:8787` | `ws://127.0.0.1:7880` | `Backend/private/approval-v2` |
| `iphone17` | Same | Same | `Backend/private/profiles/iphone17/approval-v2` |
| Disposable test | Explicit loopback HTTP port | Separate loopback WS port | Temporary private store |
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
| `/token` | Reserve a unique request ID per call and serialize issuance per slot. Recheck after opening the room and issuing the credential. The client must end an attempt after an ambiguous response. Only provider and service tests request tokens in this phase. |
| `/changes`, `/presence` | Bodyless waits. Neither renews authority. A check-in through `/state` requires a current nonmissing session, matching call and current recovery ID when present. |
| `/hangup` | Authenticated End for the exact call remains available to older installations. Revoke access, retire waits and clear relay queues synchronously before provider cleanup. A provider error leaves termination in force. |

A challenge lasts 60 seconds. The first acceptance starts a separate 60-second window for the second approval. Check both deadlines again after signature verification. A result at either boundary is late. The second acceptance starts two 35-second leases. Either expiry closes the call. Room tokens are valid for 60 seconds, identify one participant and one two-person room, and permit microphone publication and subscription with data publication disabled. Issuance does not extend either lease.

Each [relay direction](../Backend/call-relay.mjs) holds up to eight unacknowledged chunks of at most 8,192 bytes. Only the last identical push is retryable. A pull repeats the next chunk until acknowledged and can wait up to six seconds when empty. Relay traffic has its own per-slot quota and Swift connection pool. The [transport](../SecureCom/ServiceTransport.swift) exposes valid retry delays in seconds for 429 and 503. The app driver must keep any retry within the original lease.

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
