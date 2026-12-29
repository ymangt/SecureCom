# v0.5 audio acceptance plan

**Phase 1A is complete.** The [isolated peer tests](testing.md#isolated-swift-fixtures) verified mutual authentication, encrypted control messages and directional key exports with disposable identities. OpenSSL and BoringSSL interoperated in both caller roles. Those early tests ran outside the app.

**Phase 1B uses signed suite `0002`.** The [integrated library](protected-audio.md) binds SFrame keys to the Phase 1A channel and checks activation, protected audio and retirement on a local simulator pair. See the [format comparison](frame-comparison.md) and [earlier prototype](sframe-prototype.md) for the selection evidence. Keep the app, backend and real audio acceptance work below separate from this synthetic qualification. The [installed app](approval-service.md) completes peer authentication with the same package. Public controls stop before opening media. The [Phase 3.1 hosted check](testing.md#initial-protected-audio) can continue the accepted attempt through system input and local teardown. The [Phase 3.2 checks](testing.md#sustained-protected-audio) exercise sustained progress, check-ins, outages and termination using the same media package with manual input on two simulators. User-facing Live, explicit mute, automatic recovery and physical-device acceptance remain outside that evidence.

Independent human review is optional. The Phase 1A evidence includes AI review, primary sources, interoperability tests and failure cases. No professional security audit has been performed. The integration and release checks below still apply.

## Security follow-up

Repeat the hosted [Swift and mobile checks](testing.md#swift-security-checks) on the development branch after the app changes are pushed. Test enrollment on a fresh simulator, including secure entry and rejection of keyboard extensions. Confirm that observation IDs still correlate requests without affecting authorization.

Before deployment, record decisions on the following items and the tests that support them.

| Decision | Evidence to collect |
| --- | --- |
| Server identity | Review the approval service and LiveKit signaling separately. If the operator controls key rotation and needs pinning, keep normal TLS trust and add current and backup public keys. Exercise valid rotation, a wrong key, an expired certificate, a wrong hostname and recovery. Peer TLS and collector pins serve different purposes. |
| Compromised phones | On signed test phones, check system keyboard selection with a third-party keyboard installed. Evaluate server-verified App Attest for enrollment, including unsupported devices, unavailable service and replayed assertions. Document the policy for suspected jailbreaks and the limits of endpoint trust. |
| App inspection and tampering | Retain server-side approval checks and verify that release builds exclude developer tooling and secrets. Decide whether a specific tampering risk warrants additional runtime checks. Test false positives and recovery before enforcing a block. |

## Available before v0.5

Run `bash scripts/test-fast.sh`. The [fixture tests](../scripts/synthetic-audio.test.mjs) exercise both directions, reduced gain, swapped sources, silence, truncated and extra samples, and losses at the beginning, middle and end. They also check that the shared [diagnostics schema](../Backend/evidence.mjs) rejects synthetic sensitive fields. Test the command-line path entirely in memory with

```sh
set -o pipefail
bash scripts/node.sh scripts/synthetic-audio.mjs emit A | bash scripts/node.sh scripts/synthetic-audio.mjs check A
```

Switch both letters to B for the other direction. Changing only the receiver to B must fail. The [generator](../scripts/synthetic-audio.mjs) emits one second of mono 48 kHz signed 16-bit little-endian PCM in 50 distinct 20 ms tone blocks. A and B use separate frequency bands. The checker expects an exact length, independent sample alignment, at least 10% of reference RMS level and normalized correlation of at least 0.95 in **every** block. It reports only zero-based mismatch positions or a length error. Keep PCM in the isolated test process and use synthetic inputs exclusively.

These are fixture thresholds. Before using a codec, characterize delay, padding, gain and losses with a controlled reference loop. Fix the alignment from timestamps and test markers. Do not trim missing edges to make the comparison pass. PCM blocks and the SDK’s encoded frames may have different boundaries. Track the latter independently.

The [reader 3 assertions](../scripts/assertions-v3.mjs) include an offline milestone check. Its synthetic ledger scopes both endpoints to one call, generation and pair of launch epochs. Missing, delayed or inapplicable required milestones cannot pass. A definite ordering violation fails. This is separate from optional latency measurements and delayed screen observations. Existing reports have no protected-media ledger and cannot establish an E2EE verdict. See the [isolated Swift fixtures](testing.md#isolated-swift-fixtures).

## Required when v0.5 is implemented

Use disposable test identities, a local service and a separate test target with the pinned SDK. Leave production audio capture and Standard Release free of test hooks. Give each row a pass, fail or inconclusive verdict. Require evidence from both directions and block release on missing proof.

| Exercise | Evidence required |
| --- | --- |
| Compare LiveKit frame encryption with [RFC 9605 SFrame](https://www.rfc-editor.org/rfc/rfc9605.html) before selecting a format | Match the synthetic inputs, codec, packet duration, network and native boundaries. Require first-frame protection, independent decoding, replay rejection, recovery and closed playback on each candidate. Record counter transitions, bytes, delay distribution, CPU, loss and maintenance cost. Disqualify any format without the safety evidence. Keep the selection versioned and prohibit runtime fallback. |
| Peer verification and confirmation with the microphone disabled | Both endpoints verify the expected peer, roles, call, protocol version and fresh approvals. Both confirm matching session secrets. One approval, a changed peer, an expired or stale call, an incompatible client, wrong or missing key material, or absent confirmation keeps microphone input and publication off. |
| Slow setup, cancellation and revocation | Delay each prerequisite independently. While waiting, no microphone start, publication, Live or protected indicator. Hang up or cancel, then deliver late success. Neither client restarts and the next call starts cleanly. |
| Initial publish, republish and full reconnect | Record the order of protection readiness, input start and every encoded frame at the sending boundary. Require protected output on every sent frame, including the first and last across each transition. Check the independently verified receiver recovers the expected direction. A controlled receiver with a missing or incorrect key must recover no signal. A failed decode alone cannot prove protection. |
| Lost protection, force quit and rejoin | Stop input and publication when protection or authorization is lost. Require fresh confirmation and readiness before deliberate rejoin. If the design requires new consent after relaunch, test that outcome separately. End while absent and confirm a cold launch stays idle. |
| End, replacement call and privacy | Confirm engine stop, provider cleanup, clearance of call-scoped state and isolation of the next call. Use synthetic canaries to check app, backend, export and error paths. Reject keys, verification codes, tokens and media in logs and reports. Retain only timing, counts, direction and verdicts. |

Compare time from approval to confirmed protection, first protected frame and first usable received signal separately. Keep grant-to-Live, seven-second CPU, memory, recovery and teardown measurements comparable with v0.4. Review any budget change explicitly. Repeat the [signed hardware checks](diagnostics-hardware.md) for audible output, actual microphone behavior, key continuity, interruptions and real network changes.
