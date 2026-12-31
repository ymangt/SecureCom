# Device comparison and call approval

Both app layouts use the same [verification screen](../SecureCom/PeerVerificationView.swift), read-only identity lookup and [call controller](../SecureCom/CallModel.swift). All three builds use the [v3 approval service](approval-service.md) and public SecureMedia package. The [isolated consumer](../ProtectedMediaHarness/ApprovalConsumer.swift) checks the same contract independently. The public controls and isolated approval consumer stop after authenticating the peer, with audio off. Only the [opt-in hosted check](testing.md#initial-protected-audio) requests an audio session on that same accepted attempt.

## Before approval

1. Select the [deployment](../SecureCom/CallDeployment.swift) locally. The two installed simulator profiles share `http://127.0.0.1:8787` and `ws://127.0.0.1:7880`. They use [different stores and installations](simulator-setup.md#pick-the-enrollment-profile). Disposable pairs take explicit ports from 1024 through 65535. Only the simulator accepts `localhost` as the spelling of the same loopback host with the same scheme and port. Compare using the numeric origins. Leave saved enrollment untouched. Phones require the provisioned HTTPS and WSS origins.
2. Read [the existing installation](../SecureCom/DeviceIdentity.swift) without prompting, generating keys or repairing markers. An unfinished registration stays bound to the original role, session and address. Locked storage, missing keys and inconsistent enrollment have separate outcomes. Check the directory's own slot against the full local public key. A valid self-only directory can wait for the other enrollment.
3. In the [verification screen](../SecureCom/PeerVerificationView.swift), compare **all 16 groups** with the other person in person or over an already trusted channel. Both people check every group and confirm locally. The groups cover the whole 256-bit comparison of the ordered device keys and both origins. A directory response alone cannot verify anyone. VoiceOver can speak each group. Anyone nearby can hear it.
4. [Recheck both devices](../SecureCom/PeerVerification.swift) while still idle. A cancellation, interruption or intervening mismatch invalidates the pending comparison. The [peer store](../SecureCom/VerifiedPeerStore.swift) blocks the previous receipt, writes a new versioned pin, reads it back, commits its receipt and checks both before reporting success. The pin and receipt use a separate, nonsynchronizing Keychain service with [When Unlocked, This Device Only](https://developer.apple.com/documentation/security/ksecattraccessiblewhenunlockedthisdeviceonly). A defaults value can only block use when the Keychain is unavailable. It cannot establish trust.
5. Keep the verified revision with the attempt. A changed directory invalidates local authority and requires a new comparison even if the old keys come back. A new comparison of identical keys has a new local revision. Replacing a pin by itself cannot restore a prior decision. Restoring every piece of local state together is outside this protection.

## What gets signed

The [typed requests](../SecureCom/ServiceCodec.swift) use `sc3` and suite `0002`. The [parser](../SecureCom/ServiceJSON.swift) enforces a 16,384-byte limit and a restricted ASCII JSON grammar. It rejects duplicate decoded names before a dictionary can merge them. General-purpose parsers can disagree about duplicates. [RFC 8259 §4](https://www.rfc-editor.org/rfc/rfc8259.html#section-4) describes the interoperability issue. The [HTTP client](../SecureCom/ServiceTransport.swift) rejects redirects, unexpected compression, missing no-store policy and excess bytes as the reply arrives. A relay chunk carries at most 8,192 raw bytes.

- Construct one [protected owner](../SecureMedia/Session/ProtectedAudioCall.swift) for the attempt. Send its public key for the challenge. Give the [descriptor](../SecureMedia/Session/CallConsent.swift) the locally frozen origins separately from the directory's values.
- `approval(for:…)` binds the call, pair, role, challenge, expiry and one-call public key. [ApprovalAuthorization](../SecureCom/ApprovalAuthorization.swift) compares all 224 UTF-8 bytes, the call ID and the owner's public key before prompting, after refreshing authority at signing time and before submission. The enrollment key stays with the signer. The mandatory signature covers those exact bytes. JSON layout and optional ECDSA do not enter the signed envelope.
- A challenge has one signing attempt. Keep its exact submission in memory for an uncertain reply. A [view](../SecureCom/ServiceView.swift) describes server state. Only the two [accepted records](../SecureCom/ServiceRecords.swift) in slot order, independently checked by `CallConsent` against the local submission, let the protected owner start the peer handshake. Relay chunks in order. For Phase 2, stop at both peers' ACCEPT with both audio gates closed.

## Run the checks

[Prepare SecureMedia](approval-service.md#prepare-the-app) first. For an automatic check on a new pair, use [the paired runner](testing.md#two-simulator-smoke-test). To run the focused checks below, use an isolated booted iOS 27 simulator and a private build directory. Set `FIXTURE_SIMULATOR_ID` to its UUID. Run the first command **before enrollment**. It must reach the secure setup field and fails on an already enrolled simulator.

```bash
TEST_RUNNER_SC_EXPECT_FRESH_SETUP=1 xcodebuild -project SecureCom.xcodeproj \
  -scheme SecureComChecks -destination "id=$FIXTURE_SIMULATOR_ID" -parallel-testing-enabled NO \
  -only-testing:SecureComSmokeTests/TwoSimulatorCallTests/testSetupControlsOnFreshSimulator test

xcodebuild -project SecureCom.xcodeproj -scheme SecureComChecks -configuration Debug \
  -destination "id=$FIXTURE_SIMULATOR_ID" -parallel-testing-enabled NO \
  -only-testing:SecureComTests/PairingTests \
  -only-testing:SecureComTests/PeerVerificationTests \
  -only-testing:SecureComTests/ApprovalAuthorizationTests \
  -only-testing:SecureComTests/ServiceCodecTests \
  -only-testing:SecureComTests/ServiceTransportTests test
```

The unit tests use temporary Keychain namespaces, simulated interruptions and real loopback HTTP responses. For the two Release builds, add `ENABLE_TESTABILITY=YES ONLY_ACTIVE_ARCH=YES` to the test command, change the configuration to `Release` and run once per `SC_VARIANT` of `standard` and `instrumented`. Verify the ordinary app builds separately without testability overrides.

After [building the package and archive](protected-audio.md#reproduce-a-candidate), use the same private root and archive directory.

```bash
bash scripts/test-pairing-ui.sh "$w" "$FIXTURE_SIMULATOR_ID"
bash scripts/test-protected-consent.sh "$w" "$FIXTURE_SIMULATOR_ID" "$destination/"*.zip
```

The [UI runner](../scripts/test-pairing-ui.sh) builds a separate bundle with synthetic numbers. Repeat it on a compact screen and in dark mode. In Debug and Release, [the tests](../scripts/peer-verification-ui.swift) check the 16 spoken labels against a fixed example, correct a selection, confirm a match, reject a mismatch and discard an interrupted comparison. At maximum text size they check that the last four groups fit between the navigation bar and Cancel. Run the contrast and tap-target checks there before the clipping check, which can change the text size and scroll position. An accessibility label check cannot establish what a person hears or understands. Keep test results private.

The [independent Node encoder](../scripts/test-protected-approval.mjs) compares the public consumer's actual requests, signed bytes, signatures and complete envelopes, then relays the peer handshake over pipes. This checks both initiators and both approval orders on three profiles. The same command also runs the [HTTP fixture](../scripts/service-approval-fixture.mjs) against the actual service and opaque relay. It tests both approval orders with either initiator, with and without recording. Every run checks both stored records, keeps audio off and ends the original call. Separate HTTP checks cover framing, throttling, missing versions and concurrent control requests.

## Package recheck

The 26 December 2026 local run used Xcode 27.3 (27C47) and iOS 27.2 simulators. Two protected SDK builds used separate build directories and dependency caches. Each reused the corresponding verified native inputs from a previous independent build. The WebRTC source check covered both copies. This run did not fetch and rebuild the native dependency tree from scratch.

The Phase 2.1 manifest pinned 40 inputs, 136 exports and the six framework slices. Use the [current manifest](../Vendor/ProtectedMedia.json) for new builds. All 268 files and the independently produced ZIPs matched. The distribution manifest starts with `7f92c1cb3d7c` and the archive SHA-256 starts with `e9b48f14314b`. All 24 package and archive negative checks rejected the intended changes. The extracted package passed 288 checks for suite `0002` and 16 historical controls. All 12 public consumer scenarios reached bilateral ACCEPT with capture and playback closed.

The [five synthetic groups](protected-audio.md#exercise-the-boundaries) passed 996 scenarios. The direct, SDK and observed groups recovered all 3,200 expected receiver markers.

| Group | Scenarios | Observation at shutdown |
| --- | ---: | --- |
| Direct | 424 | 3 more seals than sends and 6 more sends than receives at immediate close |
| Public package | 404 | 2 more seals than sends and 3 more sends than receives at immediate close |
| SDK callbacks | 124 | Equal final counts in successful duplex cases |
| Independent verifier | 24 | 11,347 protected sends, server writes and receives matched. 10,686 decoder insertions |
| Packaged client with keyless server | 20 | 1,841 sends, server writes and receives matched. 1,264 decoder insertions |

The first three rows use final-generation snapshots for the 184 successful duplex endings. Those stops do not wait for delivery. Five sealed frames lacked a completed send and nine sends lacked a receiver count at shutdown. Their individual outcomes are unknown. The last two groups use separate controlled endings with complete accounting of sent frames. In the verifier group, 295 source holds, 702 gate refusals and four queue drops accounted for all 1,001 frames dropped before pacing.

The report reader rejected 104 altered reports. The targeted repeats refused 64 altered inputs and recovered 1,200 markers across three fresh ten-call runs. All 11,482 protected sends in those runs matched server writes and receiver observations. These synthetic results do not establish real microphone, speaker or physical-device behavior. See the [original Phase 1B measurements](protected-audio.md#original-phase-1b-baseline) for the earlier build.

### Phase 2.2 recheck

Extracting the SDK dependency check from the Mac release checker changed one pinned input. Two new builds reused their respective verified native trees and reproduced all 268 files and the same archive. All 24 negative checks passed. In addition to the 12 isolated approval cases, eight calls through the [real approval service](approval-service.md#reproduce-the-checks) reached bilateral ACCEPT without a token request or an audio start.

The 996 synthetic scenarios recovered all 3,200 receiver markers. At immediate shutdown the 184 duplex snapshots had seven more seals than sends and nine more sends than receives. These snapshots cannot determine the fate of individual frames. In the separate controlled runs, all 11,340 observer sends and 1,840 external sends matched writes and receives. Three further ten-call runs matched all 11,484 sends and recovered 1,200 markers. The reader rejected 104 altered reports. The installed app still uses stock LiveKit.
