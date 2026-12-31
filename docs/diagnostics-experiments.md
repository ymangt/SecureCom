# Diagnostics controller experiments

**Historical simulator results · 18 December 2026.** These checks informed the [Mac collection workflow](diagnostics.md). For current app results see [v0.5 verification](release-v0.5.md).

## Decisions specified before measurement

A reachable Stop must collect the exact sealed bytes once, reproduce the same receipt after a retry, leave the service running and retain the phone copies. A missing launch, receipt or log makes the result incomplete. Recording must never grant call authority, delay shutdown or expose a sensitive test value.

Use local files for recovery. Consider a persistent socket if healthy commands exceed two seconds or need retries. Keep all media samples if thinning hides a replacement or reset. Enable extra clock probes by default only if they improve useful bounds by at least one nearby recorded frame. For the cost experiment, investigate any median foreground shift above the larger of 1 ms and twice the off-arm interquartile range.

## What ran on 18 December 2026

Testing started from the [diagnostics baseline](diagnostic-verification.md) at `50f3868` with local changes. The tests used disposable iPhone 17e and iPhone 18 Pro Max simulators on iOS 27.2, Xcode 27.3, macOS 27.3 arm64, Node 25.9.0, a local LiveKit service and a private Diagnostics library. No personal enrollment or physical deployment was involved.

| Check | Observation |
| --- | --- |
| Automated tests | 47 Swift, 22 Node and two Mac tests passed with the private benchmark enabled. The controller tests exercised the actual Start and Stop operations. |
| Coverage | A late backend attachment stayed partial. A two-call recording preserved distinct grants and room deletions, 1,880 events and 135 usable exchanges with zero reported drops. |
| Historical reports | The [945-event export](diagnostic-verification.md#what-happened-in-the-final-debug-pair) reopened unchanged. The later reader showed 67 linked samples and six warnings, including uncalibrated intervals. |
| Interface | Both screen sizes passed clipping, contrast, hit-region and large-type checks. Manual VoiceOver traversal remains open. |
| Release | Two paired calls ended with zero provider activity. Neither Release executable contained capture controls. Unsigned device builds compiled. |

### Independent reconstruction

Three isolated calls tested ordinary approval, a delayed response and a response socket closed after acceptance. A separate reader received only event definitions and sanitized streams. The nine reconstructions were frozen before comparison with private injection times, UI checks and provider counts. Repeating the reader produced identical output. This was automated scoring of specific observations.

| Scenario | Added wait (ms) | Receipt to reply or abort (ms) | Client elapsed (ms) | Independent peer interval widths (ms) | Analyzer widths (ms) | Samples with two active mics |
|---|---:|---:|---:|---|---|---:|
| Ordinary | 1.252 | 3.853 | 4.90 | 6, 6 | 4, 4 | 11 |
| Delayed | 427.003 | 431.020 | 432.43 | 6, 6 | 4, 4 | 10 |
| Interrupted | 255.248 | 256.697 | 264.43 | 6, 49 | 4, 4 | 11 |

The service accepted all six approvals. Clients applied five direct replies. The interrupted request had no direct application. All six peer ranges overlapped the independent estimates. Withholding the service stream left all decisions and revocation unknown. Removing the first phone’s receipt prevented attribution of the three first requests. Each call ended with local stops and zero provider rooms. Three calls cannot establish a population failure rate.

### Outages, data quality and failure boundaries

- Explicit recovery restored a clean phone log and an interrupted log with an unknown tail. It did not restart recording or replace earlier reports.
- After four seconds offline, the restarted helper replayed Stop. One expected phone was absent, so coverage stayed partial. Reconnection time was excluded from healthy latency measurements.
- Transfer checks covered interrupted bodies, lost receipts, changed bytes, expired credentials, mixed sources, duplicate fields, altered revisions, withholding, recovery-only authorization and missing epochs. Private description canaries stayed out of review files.
- Capacity checks admitted 32,000,000 bytes, rejected one extra byte, rejected a combined 64,000,000 bytes and rejected launch 65. A 128-entry phone queue retained a 100-event burst. Thinning hid replacements and resets. Storage pressure and locked-device behavior still require hardware.

### Packaged app and transfer

Ten phone acknowledgments arrived 23–71 ms after Stop. Receipts arrived in 94–168 ms and report publication took 658–1,857 ms. After a lost receipt, whole-file retry preserved the original digest. These healthy local trials stayed under the two-second criterion.

The final paired run had three clean endings and zero reported drops. Of 684 phone observations, 28 had no supported aligned interval. Both UI roles passed and the provider returned to zero activity. A local audit resolved 86,639 references across 22,917 rows in 32 revisions from 14 tests plus the synthetic example. Revisions overlap. Verify against a separately trusted manifest digest and review every file before sharing.

### Timing, frames and uncertainty

Removing calibration probes from five runs retained 48 bounded effects with a median width of 4 ms per run. Median phone-row width changed by just 0.007–0.027 ms. Keep probes optional. Asymmetric paths produced midpoint errors up to 49 ms in the synthetic clock test.

All four video segments remained **unconfirmed**. In a paired call, intermediate anchors missed by up to 30.474 ms. Nearby frame gaps ranged from 6.667 to 3,143.333 ms. Require adjacent frames no more than 100 ms apart at each mark and at least one independent intermediate check. Do not extrapolate over gaps. The recordings contained no audio tracks.

### Balanced cost experiment

A lost-response fixture ran 22 balanced blocks in rotating order, alternating 0/1/3/2 with 2/3/1/0. The first two blocks were warmups. Each arm contributed 20 measured trials. The last two arms opened an authenticated connection and made three calibration requests. Full collection included the stop acknowledgment, upload and verified receipt. All 80 retained trials reported zero drops.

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

Across the three scored calls, permission to first incoming packet took 1.760–2.802 seconds. Cancel to confirmed local stop took 3.63–83.54 ms. One cleanup in the final package took 204.85 ms through disconnect. These measurements cannot establish microphone silence or isolate the cost of screen recording.

### Comparative profiling

Matched ten-second idle samples on an iPhone 17e simulator showed 19.722 ms active without recording and 20.558 ms with it. Roughly four active samples per condition and incomplete symbols left the overhead unresolved. Temporary instrumentation was excluded from normal builds.

### Reproduction

**Use the [historical test host](https://github.com/ymangt/SecureCom/tree/4f35fa2ce25390c080380588075a906e36253f0f) for the commands below.** Its `SC_BENCH` fixture and Live controls predate the current call model. For a public check on the current branch, [read the synthetic example offline](diagnostics.md#one-command-offline).

Use a fresh owner-only directory, disposable booted simulators `A` and `B` and private service state. Keep results local. Do not use an enrolled personal pair.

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

The historical report test requires a single-call revision in the isolated library and the private [945-event export](diagnostic-verification.md#what-happened-in-the-final-debug-pair). Set `SC_OLD_REVIEW` to that export’s review directory. Leave it unset to skip the test if the export is unavailable.

For the Start test, close only the disposable idle apps and isolated service, and reinstall Debug after any Release checks.

```sh
SC_TEST_A="$A" SC_TEST_B="$B" swift test --package-path DiagnosticsMac
```

To repeat the blind check start `bash scripts/node.sh scripts/diagnostic-lab.mjs ordinary slow interrupted` with the isolated service stopped. The fixture creates a separate temporary server copy. Use staged backend attach, fresh app launches and one managed call per new run. Collect independent `SC_STATUS_DIR="$SC_LIBRARY/simulator" node Backend/demo-status.mjs` counts in `$W/$run.provider` throughout each call, ending at zero rooms. Supply the three IDs in execution order to `node scripts/diagnostic-score.mjs "$W" "$SC_LIBRARY"/fixture-*/truth.ndjson "$run1" "$run2" "$run3"`. Use a new lab for a new experiment. The reader refuses to replace previous frozen responses. For portrait marker checks build `scripts/diagnostic-frames.swift` with `xcrun swiftc -parse-as-library`, provide a private movie and an empty output folder, and inspect every chosen frame. Detection is specific to the tested toolbar position. Confirm first legibility independently.

The [signed-device ledger](diagnostics-hardware.md) lists remaining physical checks. Simulator-only numbers should not be used to predict hardware performance, background delivery, audible behavior or external token enforcement.
