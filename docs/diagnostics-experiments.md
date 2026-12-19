# Controller experiments

## Decisions specified before measurement

Use fresh simulator processes for paired scenarios and preserve the existing call assertions. A reachable stop must deliver the exact sealed bytes once, reproduce the same receipt after reconnect, leave its service up, and keep each local copy. No receipt, incomplete launch or missing epoch may count as complete. Reject any change that hides a decision, grants new authority, delays a safety action by waiting on recording, leaks a canary, or silently loses nominal events. Compare the long request with a socket only if healthy commands exceed two seconds or show retries. Use a separate observer for room and microphone counts.

Use a balanced four-arm fixture with two warmup blocks and twenty measured observations per arm. Run the same fake lost approval, polling recovery and input suspension on each. Record approval, input block, scheduling, process CPU, peak RSS, local drain, control and upload independently. The deadline for a real call stays unchanged. Investigate a median shift larger than the larger of one millisecond and twice the off-arm interquartile range in either fake foreground operation. A shift below this threshold is inconclusive on device. Compare against a repeated run before changing implementation. Keep the current writer capacity if it is the smallest tested option to retain a burst of 100 before first drain. Keep every media sample if thinning misses a track replacement, reset or plateau. Use isolated probes by default only if they narrow median useful bounds by at least one nearby recorded frame without changing call state.

Compare matched ten-second main-thread sampling windows during idle polling after an ended call, with and without capture, on one fresh simulator build with matching symbols. Exclude profile setup and report conversion. Treat small sample counts as inconclusive. Use sparse markers unless independent intermediate anchors miss two nearby frame durations in continuous footage. Do not infer hardware timing from a simulator.

## What ran on 18 December 2026

The starting point was local main at 50f3868 with 14 tracked edits and additional local work including Debug diagnostics, regression tests and documentation. The previous [verification record](diagnostic-verification.md) is historical. The old review directory, skill link, original simulator installations and existing services were reserved. No setup state was imported. A separate private library, ports 18787/17880/17882 and collector 18444, separate build products, new enrollment and two disposable simulators were used. The installed LiveKit executable was launched separately. No private service subtree was packaged.

The host reported macOS 27.3 arm64, Xcode 27.3 (27C47), Swift 6.4.4, iOS 27.2 runtimes on iPhone 17e and iPhone 18 Pro Max, and Node 25.9.0 from Homebrew. Default shell Node 22 was too old for the backend. Pins were LiveKit Swift 2.20.1, FFI 0.13.4, WebRTC 150.7871.8 and LiveKit server SDK 2.20.1. iOS retains Swift 5 language mode and the project's main-actor defaults. The Mac package uses Swift tools 6.2. The build identity in each epoch supersedes a Git revision when comparing dirty binaries.

| Check | Observation |
|---|---|
| Baseline | Debug build, run and UI inspection with XcodeBuildMCP. 45 Swift and 13 backend tests passed. The original three-source export opened unchanged. |
| Final unit and integration | 47 Swift tests passed, none skipped with the live benchmark enabled. 22 Node tests passed. Two native Mac tests passed, including NSHostingView layout, the unchanged historical reader and the UI model's actual Start and Stop operations on two simulators. |
| Paired Debug | Pre-enrollment run 8e890987 returned 5,976, 5,966 and 5,816 bytes. Ordinary call 2624dadd retained 1,022 events, 82 exchanges and both packet directions. Its backend attached late, so coverage stayed partial. The grant reached A in 849–853 ms and revocation reached B in 552–556 ms. |
| Repeated calls | Run 83d2e23f had 1,880 events, 535,314 bytes, 135 usable exchanges, 16 bounded state observations, two distinct grants and two confirmed room deletions. A ended the first call at N/2019bcdb6f/348 and B ended the second at N/2019bcdb6f/624. Both UI packet checks and the final provider check passed. Zero reported drops. |
| Native workflow | Test 0012, prefix 808994f5, started all three from idle using the Mac action and stopped once. Both simulators reported build 708749009079 and N fe4487efb65d. Three clean verified files, complete inventory, service still ready. The controller test took 3.528 seconds including setup, polling and validation. |
| History | The old export still has 945 events. Regeneration produces 67 linked samples and six warnings, including initially uncalibrated intervals. B/e7b6cc2a85/242 observed a confirmed local stop 525.118 ms before B/e7b6cc2a85/247 applied the ended state. No claim about the last audible sample follows. |
| Accessibility | Both sizes passed the call-screen clipping, contrast and hit-region audits and largest-type control and trace checks in portrait and landscape. Managed UI tests located the actions and marker through accessibility identifiers. Manual VoiceOver focus order, physical display conditions and all assistive settings remain open. |
| Release | Paired Release passed twice with no capture controls and zero rooms, participants and active microphones after hang-up. No managed launch, transfer, correlation, calibration or marker strings were found in either Release executable. Generic device and simulator SHA-256 prefixes were 4bfa2414bca2 and 64e3ff554342. The pre-existing local-network configuration is unchanged. Signed-device network behavior is unverified. |
| Device path | Generic iOS Debug and Release builds compiled without signing or selecting a phone. The devicectl fixture checks discovery, development pairing, app lookup, running-process handling, secret-free arguments, app-scoped copy and launch. Options precede the argument separator. No physical discovery, installation, signing, call or deployment was performed. |

### Independent reconstruction

Three isolated paired calls used fresh processes. A disposable server copy withheld the first successful approval response for a random interval in the slow and interrupted cases. The interrupted case destroyed the response socket after acceptance. The separate model tests also cover errors at the client adapter. These are distinct failure mechanisms. The app, controller, pinned HTTPS client, receipt validation, provider and UI assertions were real simulator paths. The managed smoke path never copies phone evidence. Launch order was N/A/B, B/A/N, N/A/B. The early B in the second test had fewer matching calibration samples.

A separate permission-limited Node reader received the static definitions and sanitized event streams over stdin, with no analyzer, report, truth log, provider observations or scenario script. It wrote a structured reconstruction with references. All nine outputs were frozen as exclusive read-only files before comparing them with private injection durations, the independent UI assertions, provider counts and generated analysis. The final analyzer rerun still passed the independent checks. The separate reader reproduced its frozen outputs byte for byte. This is automated independent scoring of the declared facts on single-call cases. It does not measure the judgment of a human reviewer.

| Prefix | Held-out added wait in ms | Receipt to reply or abort in ms | A client elapsed in ms | Independent peer widths in ms | Analyzer widths in ms | Samples with two active mics |
|---|---:|---:|---:|---|---|---:|
| 091332c7 ordinary | 1.252 | 3.853 | 4.90 | 6, 6 | 4, 4 | 11 |
| ae3a36af delayed | 427.003 | 431.020 | 432.43 | 6, 6 | 4, 4 | 10 |
| 295bdea0 interrupted | 255.248 | 256.697 | 264.43 | 6, 49 | 4, 4 | 11 |

All six approvals were accepted, the first of each pair left the room locked and each second approval granted access. Five direct responses were applied. The interrupted first request had no direct application. All six peer ranges overlapped the independently computed intervals. The 49 ms width is a loss of precision. All injected waits fit within handler elapsed plus the prespecified 1 ms tolerance, with less than 50 ms extra work. There is no independent hardware clock truth for the peer bounds. Both endpoints in all three calls had publication, same-track progress in both directions, local stop and ended-state observations. Each call was revoked and deleted and the provider returned to zero rooms. Removing N produced six unknown decisions and unknown revocation. Removing A's receipt produced three unknown first-request attributions. No invalid references, missed scored facts or unsupported scored decisions. This sample cannot estimate a population failure rate.

### Outages, data quality and failure boundaries

* In a9205ea7 B started before A, with no N. A withheld locally and B was terminated. The first revision was unusable. Explicit recovery of A returned a clean 126,636-byte file. B returned 151,679 bytes with an unclean ending. Recovery did not restart recording. Earlier outputs remained intact. A controller update now distinguishes withholding from the later authorization and avoids creating an equivalent empty report for that authorization.
* In ed5a4d3e the app started normally, explicitly accepted an attach invitation, and stayed open during termination of the test collector. After four seconds offline the helper restarted and replayed stop. A and N were received with clean endings. B was intentionally absent and the result was partial. Waiting for reconnection is excluded from healthy latency measurements.
* HTTPS tests abort a body, drop a receipt after a durable write, restart on the same library, replay, change bytes, and try expired, stale, mixed-source and wrong-epoch requests. They check wrong credentials, privacy stop, recovery-only authorization and a malformed credential canary. Other checks cover duplicate fields, inconsistent receipt labels, contradictory snapshot state, unauthorized sharing, altered revisions, links and selected deletion. Private description canaries were absent across the review files. A synthetic backend exit retains a truncated original separately from its replacement epoch. A synthetic matching crash and ambiguous memory report exercise the importer. An unrelated PosterBoard alert was excluded from SecureCom evidence.
* Exact capacity tests admit 32,000,000 bytes in 16,000 valid lines, reject 32,000,001 declared bytes, reject a second file reaching 64,000,000 total and reject launch 65. A forced burst against the actual phone queue exposed losses below 128 and none at 128 or 256. The reference model loses 84 and 36 of 100 at 16 and 64. Keeping every second sample hid two replacements and one reset. Every third still hid the reset. Retain the 128-entry typed queue, background JSON and full sample sequence. A pressure fixture is not a measured slow flash device. Actual full-disk, file-protection and four-hour device behavior remain open.
* Regression doubles cover registration retry and damaged or locked storage, stale generation fencing, repeated activation, remote end during authentication and permission, offline intent and hang-up, delayed publication, unconfirmed stop and retry, reconnect, cold relaunch and same-track progress. Backend cases cover independent approval deadlines, optional signature outcomes, withdrawal, token gates, old cleanup, retries and shutdown. The clock route rejects credentials and never enters call handling. In the controlled expiry test only the next authenticated call advanced expiry.

### Packaged app and transfer

The 12 MB local app passed strict code-signature verification and opened with a disposable library. Its packaged helper started run 77f2772b with one start request for both apps and the isolated service. Closing the Mac window process left the helper available. The paired UI workflow then executed a call and issued one stop request. Revision 1 reported complete evidence, no open call, 1,066 events, 76 returned exchanges, zero probes and zero reported drops. The first uncalibrated intervals remained visible. A transferred 96,928 bytes, B 92,428 bytes and N contributed 110,317 locally. Both approval results were applied. Provider counts returned to zero. These totals and the SHA-256 receipts refer to the exact sealed inputs. Normalization can change the serialized byte representation.

For the three scored calls, the recording run and the two-call run, ten phone acknowledgements reached the Mac 23–71 ms after Stop. The ten receipts arrived 94–168 ms after Stop. Control request bodies totaled 822–1,423 bytes per phone, excluding responses, headers and TLS. Publication completed 658–1,857 ms after Stop, including scheduling. No overlap was flagged. Whole-file retry avoids chunk assembly and retained the original digest in the receipt-loss test. The two-second healthy-control criterion did not justify a persistent socket. A high-latency network or a large retry could change that choice. The existing copy workflow remains an exceptional recovery method. Ordinary collection now requires one Mac Stop instead of two local stops, separate copying, service shutdown and manual assembly.

The final package was rerun after adding a launch cancellation check and making authenticated slots explicit in the report. Test 0014 (6c3c4d60) collected 350 A events, 334 B events and 387 Node events, totaling 300,354 bytes with three clean endings and zero reported drops. Of 684 phone observations 28 had no supported aligned interval. There were 76 bounded exchanges and eight matched effects. A/d0601b4af6/133 attempted approval and A/d0601b4af6/136 applied the response. B/f260af1706/104 applied A's approval through a poll 348–352 ms after acceptance. The second approval granted access at N/ba1b317449/212. A applied the grant after 98–102 ms. A's hang-up revoked access at N/ba1b317449/316. B applied the end 647–652 ms later. Both UI roles passed and independent provider counts returned to zero. The Mac app remained usable without a model or external account.

The final file audit covered 32 preserved simulator revisions from 14 tests plus the synthetic example. It checked manifest file sets and hashes, source ownership, unique references, complete timeline coverage, links, selected sensitive-value patterns and local permissions. All 86,639 references resolved across 22,917 observation rows counting repeated revisions. These are verification totals, not distinct events across the campaign. The audit does not grant sharing approval. Rerun with `node scripts/diagnostic-audit.mjs "$archive"/*/review-* docs/diagnostic-report-example` on owner-only copies. A separately trusted manifest digest remains necessary to detect a replaced package. A packaged UI launch and programmatic invocation of the same actions were tested. Complete manual keyboard and VoiceOver traversal of every Mac screen remains unverified.

### Timing, frames and uncertainty

Removing calibration rows from the same five runs retained 48 bounded effects with a median width of 4 ms in each run. The median phone-row width changed by 0.007–0.027 ms. Each run had 27 unaligned phone events with and without the probes. Keep probes opt-in. The synthetic clock offset of 500 ms was inside all three tested bounds for 5/5, 1/99 and 99/1 ms paths. Midpoint error reached 49 ms in the asymmetric cases. The 1 ms allowance and 200 ppm drift term are provisional. Suspension, a wall jump, a long gap or separate service epochs can remove an estimate.

Both real simulator screens were recorded separately, without audio tracks. The AVAssetReader check inspected decoded frame PTS and toolbar crops. In idle run 4f8302bd each clip had just five recorded frames. Fitting marks 1 and 4 gave interior signed errors of 12.693 and 7.559 ms on A, 14.185 and 7.511 ms on B. During the paired call 5ba25bed the first and last marks overlapped transitions. Use the legible marks 2 and 6 as endpoints. Withheld marks 3–5 yielded −2.392, −7.269, −15.762 ms on A and 1.050, −14.994, −30.474 ms on B. The nearby preceding frame intervals spanned 6.667–3,143.333 ms. All four segments stayed **unconfirmed**. A multi-second gap would otherwise make a two-frame tolerance meaningless. Require a measured adjacent interval no greater than 100 ms at each mark and at least one independent intermediate check. No extrapolation. The simulator clips cannot establish a two-frame accuracy claim on continuous device footage. A continuous overlay was deferred pending such a comparison. No video or audio was included in a report.

### Balanced cost experiment

The 3c0Q run used 22 blocks in rotating order 0/1/3/2 and 2/3/1/0. Discard the first two blocks. The fixture exercises lost-response reconciliation and a blocked input with doubles. Arms 2 and 3 each establish a fresh real authenticated connection and perform three actual isolated clock requests before the timed operations. All 132 probe receipts including warmups were present. Arm 3 also checks the second control request, stop acknowledgement, validation, digest, HTTPS upload and verified receipt. All 80 retained trials had zero drops.

Values are milliseconds. Cells show median [25th–75th percentile] and maximum. CPU includes app work through writer drain, with setup and post-stop upload measured separately.

| Measurement | Off | Local | Control and probes | Full |
|---|---|---|---|---|
| Approval | 0.176 [0.158–0.192] 0.290 | 0.634 [0.587–0.670] 1.224 | 0.593 [0.572–0.616] 0.994 | 0.586 [0.566–0.610] 0.961 |
| End to blocked input | 0.803 [0.770–0.955] 5.929 | 1.195 [1.102–2.277] 8.509 | 1.066 [1.046–1.121] 1.572 | 1.113 [1.033–1.337] 2.896 |
| Process CPU through drain | 1.284 [0.786–2.622] 6.113 | 5.049 [4.594–7.784] 11.585 | 6.335 [5.785–6.893] 13.795 | 5.231 [4.639–6.953] 19.001 |
| Seal and drain | disabled | 1.366 [1.241–1.480] 4.205 | 2.997 [2.370–3.095] 10.537 | 1.450 [1.361–3.182] 22.972 |
| Initial control | disabled | disabled | 15.153 [14.613–17.569] 34.392 | 16.178 [15.002–17.978] 36.181 |
| Three probes | disabled | disabled | 3.017 [2.802–3.253] 11.401 | 3.407 [3.170–4.324] 10.856 |
| Stop through receipt | disabled | disabled | disabled | 65.861 [62.677–76.674] 94.876 |

Median local sizes were 15,284.5, 16,637.5 and 16,636 bytes in the three capture arms. Median main-actor yield was 0.020, 0.022, 0.018 and 0.017 ms. That is a scheduling proxy. Cumulative process peak RSS ranged from 357.5 to 361.6 MB, unsuitable for attributing per-arm memory. No median foreground shift reached the prespecified 1 ms threshold. The upper tail, extra CPU and drain outliers justify further hardware measurement. Twenty trials cannot establish a rare-event percentile.

The original harness accidentally overlapped a Mac journal sync with the phone fixture and produced full-arm median input delays of 3.883 and 3.854 ms in two runs. Moving the synthetic stop request after local shutdown yielded 0.998 and 1.029 ms in two repeats, before adding the probe burst. The overlap can be reproduced with SC_OVERLAP=1. Competing explanations include shared simulator storage and scheduling. There was no dependency on the logger in the input suspension path. No change to polling, microphone policy or cryptography followed. An earlier ticket-index failure was in the benchmark fixture. The bounded 44-ticket selection now completes.

Across the three scored calls elapsed Node capture onset to first grant ranged from 20.951 to 24.551 s including UI automation. Permission to first incoming packet was 1.760–2.802 s and cancel to confirmed local stop was 3.63–83.54 ms. The screen-recorded call reached first grant at 26.010 s with local stops at 66.03 and 14.07 ms. In the final packaged run one local cleanup took 204.85 ms. This is through disconnect, not a timestamp for microphone silence. One recorded call cannot isolate a causal screen-recording cost.

### Comparative profiling

Temporary ETTrace 1.1.0 instrumentation at e4ff4a8 used matching symbols for the executable 2EAD3336-5CFD-3374-91F0-676D2E3FFAB9 and supporting loaded binaries. The sample viewer and external server were disabled. A fresh 17e process waited four seconds before each matched idle polling window on the ended-call screen. The off window lasted 10.006258 s with 19.722 ms sampled active time. The on window lasted 10.005075 s with 20.558 ms sampled active. Off samples were led by SwiftUI and SwiftUICore, including 9.940 ms inclusive in ContentView.body. On samples were led by libswiftCore and AttributeGraph. Approximately four active samples per condition and partial system/framework symbols cannot identify an actionable hotspot. Setup, trace conversion and instrumentation overhead are outside the ordinary trial figures. Observer cost is unresolved. Normal builds were restored. No profiling dependency, trace or device metadata is bundled.

### Reproduction

Use a fresh, owner-only temporary directory on the Mac. Keep all results and the disposable service state private. Select the Homebrew Node runtime first. A and B below denote disposable, booted simulator UUIDs. Do not use the operator's enrolled pair.

```sh
export PATH="/opt/homebrew/bin:$PATH"
umask 077
W=$(mktemp -d /private/tmp/sc-check.XXXXXXXX)
export SC_LIBRARY="$W/lab"
mkdir -m 700 "$SC_LIBRARY"
node --test Backend/test.mjs DiagnosticsCollector/test.mjs
node scripts/diagnostic-experiments.mjs
export TEST_RUNNER_SC_BENCH="$W/benchmark"
mkdir -m 700 "$TEST_RUNNER_SC_BENCH"
node DiagnosticsCollector/benchmark.mjs "$TEST_RUNNER_SC_BENCH" &
xcodebuild -project SecureCom.xcodeproj -scheme SecureComChecks -configuration Debug \
  -destination "id=$A" -derivedDataPath "$W/dd" -parallel-testing-enabled NO \
  test -only-testing:SecureComTests
node scripts/diagnostic-costs.mjs "$W/benchmark/results.json"
```

Build and install Debug on both disposable devices. Use the native controller with the same private SC_LIBRARY environment for the enrollment rehearsal. For the opt-in UI enrollment test set TEST_RUNNER_SC_FIXTURE to the disposable simulator service directory and TEST_RUNNER_SC_ROLE to John or Mark only in the corresponding UI test invocation. Keep result bundles private. For an armed managed pair use the run ID from the new run. SC_REPEAT=1 exercises both hang-ups. Use SC_RELEASE=1 without SC_MANAGED or SC_RUN for a separate Release call.

```sh
SC_MANAGED="$run" SC_REPEAT=1 SECURECOM_TEST_DERIVED_DATA="$W/dd" \
  bash scripts/simulator-smoke.sh "$A" "$B"
node scripts/diagnostic-comparison.mjs "$SC_LIBRARY/$run/review-001"
SC_STATUS_DIR="$SC_LIBRARY/simulator" SC_RELEASE=1 SECURECOM_TEST_DERIVED_DATA="$W/rel" \
  bash scripts/simulator-smoke.sh "$A" "$B"
```

The native test suite uses the historical fixture and an existing single-call revision in the isolated library. For the Start test, close only the disposable idle apps and isolated service, and reinstall Debug after any Release checks.

```sh
SC_OLD_REVIEW="$(cd ../Diagnostics-20261218-de0759fb/review && pwd)" \
  SC_TEST_A="$A" SC_TEST_B="$B" swift test --package-path DiagnosticsMac
```

To repeat the blind check start `node scripts/diagnostic-lab.mjs ordinary slow interrupted` with the isolated service stopped. The fixture creates a separate temporary server copy. Use staged backend attach, fresh app launches and one managed call per new run. Collect independent `SC_STATUS_DIR="$SC_LIBRARY/simulator" node Backend/demo-status.mjs` counts in `$W/$run.provider` throughout each call, ending at zero rooms. Supply the three IDs in execution order to `node scripts/diagnostic-score.mjs "$W" "$SC_LIBRARY"/fixture-*/truth.ndjson "$run1" "$run2" "$run3"`. Use a new lab for a new experiment. The reader refuses to replace previous frozen responses. For portrait marker checks build `scripts/diagnostic-frames.swift` with `xcrun swiftc -parse-as-library`, provide a private movie and an empty output folder, and inspect every chosen frame. Detection is specific to the tested toolbar position. Confirm first legibility independently.

The [signed-device ledger](diagnostics-hardware.md) lists remaining physical checks. Simulator-only numbers should not be used to predict hardware performance, background delivery, audible behavior or external token enforcement.
